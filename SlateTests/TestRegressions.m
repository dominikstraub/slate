//
//  TestRegressions.m
//  Slate
//
//  Regression coverage for fixes made during the 2026 review (phases 2-3):
//  AccessibilityWrapper CF-ref ownership, ResizeOperation parsing, and the
//  Operation/ExpressionPoint input guards. These exercise real app classes via
//  the SlateTests BUNDLE_LOADER/TEST_HOST against Slate.app.
//
//  This program is free software: you can redistribute it and/or modify
//  it under the terms of the GNU General Public License as published by
//  the Free Software Foundation, either version 3 of the License, or
//  (at your option) any later version.
//
//  This program is distributed in the hope that it will be useful,
//  but WITHOUT ANY WARRANTY; without even the implied warranty of
//  MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
//  GNU General Public License for more details.
//
//  You should have received a copy of the GNU General Public License
//  along with this program.  If not, see http://www.gnu.org/licenses

#import <XCTest/XCTest.h>
#import <ApplicationServices/ApplicationServices.h>
#import <dlfcn.h>
#import "AccessibilityWrapper.h"
#import "ResizeOperation.h"
#import "Operation.h"
#import "MoveOperation.h"
#import "CornerOperation.h"
#import "ExpressionPoint.h"
#import "SnapshotList.h"
#import "Snapshot.h"
#import "WindowSnapshot.h"
#import "Constants.h"
#import "JSController.h"
#import "Binding.h"
#import "SlateAppDelegate.h"
#import "SlateConfig.h"
#import "HintOperation.h"
#import "JSOperation.h"
#import "RunningApplications.h"
#import "ScreenState.h"
#import "ScreenWrapper.h"
#import "ShellOperation.h"
#import "ShellUtils.h"

static NSString *jsErrorFrom(NSString *script) {
  JSController *jsc = [JSController getInstance];
  return [[jsc
      captureJSErrorAround:^{
        [jsc evaluateRaw:script];
      }
                   context:@"config"] reason];
}

static NSString *exceptionReasonFrom(void (^block)(void)) {
  @try {
    block();
  } @catch (NSException *ex) {
    return [ex reason];
  }
  return nil;
}

@interface RunningApplications (Tested)
- (void)bringAppToFront:(NSRunningApplication *)app;
@end

@interface RunningApplications (Tests)
- (void)applicationLaunched:(id)notification;
@end

@interface FailingOperation : Operation
@end

@implementation FailingOperation
- (BOOL)doOperation {
  return NO;
}
- (BOOL)testOperation {
  return YES;
}
@end

@interface TestRegressions : XCTestCase
@end

@implementation TestRegressions

// Phase 2b: AccessibilityWrapper must OWN its app/window refs — initWithApp:window:
// CFRetains them and -dealloc CFReleases them — so construction + dealloc is
// retain-count balanced (and NULL refs are safe).
- (void)testAccessibilityWrapperOwnership {
  AXUIElementRef sys = AXUIElementCreateSystemWide(); // +1 owned here
  CFIndex base = CFGetRetainCount(sys);
  @autoreleasepool {
    AccessibilityWrapper *aw = [[AccessibilityWrapper alloc] initWithApp:sys window:sys];
    XCTAssertEqual(CFGetRetainCount(sys), base + 2, @"wrapper should retain both app and window");
    (void)aw;
  }
  XCTAssertEqual(CFGetRetainCount(sys), base, @"-dealloc should release both refs back to baseline");
  // NULL refs must not crash construction or dealloc
  @autoreleasepool {
    AccessibilityWrapper *awNull = [[AccessibilityWrapper alloc] initWithApp:NULL window:NULL];
    (void)awNull;
  }
  XCTAssertEqual(CFGetRetainCount(sys), base, @"unrelated ref untouched by the NULL wrapper");
  CFRelease(sys);
}

// Phase 3: resizeStringToInt parsing, including the empty string.
- (void)testResizeStringToInt {
  ResizeOperation *op = [[ResizeOperation alloc] init];
  XCTAssertEqual([op resizeStringToInt:@"+100" withValue:500], (NSInteger)100, @"absolute +");
  XCTAssertEqual([op resizeStringToInt:@"-30" withValue:500], (NSInteger)-30, @"absolute -");
  XCTAssertEqual([op resizeStringToInt:@"+10%" withValue:500], (NSInteger)50, @"percent of value");
  XCTAssertEqual([op resizeStringToInt:@"-10%" withValue:500], (NSInteger)-50, @"negative percent");
  XCTAssertEqual([op resizeStringToInt:@"150" withValue:500], (NSInteger)150, @"an unsigned value grows");
  XCTAssertEqual([op resizeStringToInt:@"10%" withValue:500], (NSInteger)50, @"an unsigned percentage grows");
  XCTAssertEqual([op resizeStringToInt:@"" withValue:500], (NSInteger)0, @"empty string must not crash");
}

// Phase 3: operationFromString returns nil for empty/whitespace, a real op otherwise.
- (void)testOperationFromString {
  XCTAssertNil([Operation operationFromString:@""], @"empty op string -> nil (no objectAtIndex:0 crash)");
  XCTAssertNil([Operation operationFromString:@"   "], @"whitespace-only op string -> nil");
  id moveOp = [Operation operationFromString:@"move screenOriginX;screenOriginY screenSizeX;screenSizeY"];
  XCTAssertTrue([moveOp isKindOfClass:[MoveOperation class]], @"valid move parses to a MoveOperation");
}

// ExpressionPoint: arithmetic evaluates; a nil expression throws rather than misbehaving.
- (void)testExpressionPoint {
  XCTAssertEqual([ExpressionPoint expToFloat:@"2+3" withDict:@{}], (float)5.0, @"arithmetic evaluates");
  XCTAssertThrows([ExpressionPoint expToFloat:nil withDict:@{}], @"nil expression throws");
}

// Phase 1 (H3): the corner DSL path must wrap the resize expression in parens so a
// top-level +/- expression keeps its precedence. Regression: it concatenated the
// expression bare, so resize:screenSizeX-100;... bound as ...-screenSizeX-100,
// mispositioning the window off the opposite screen edge.
- (void)testCornerResizeExpressionParenthesized {
  id op = [CornerOperation cornerOperationFromString:@"corner top-right resize:screenSizeX-100;screenSizeY-50"];
  XCTAssertTrue([op isKindOfClass:[MoveOperation class]], @"corner parses to a MoveOperation");
  NSString *tlx = [[(MoveOperation *)op topLeft] x];
  XCTAssertTrue([tlx containsString:@"-(screenSizeX-100)"], @"top-right X must subtract the parenthesized resize expression, got: %@", tlx);
}

- (void)testCornerResizeSeparators {
  MoveOperation *op = [CornerOperation cornerOperationFromString:@"corner bottom-right resize:screenSizeX/2,screenSizeY/3"];
  XCTAssertEqualObjects([[op dimensions] x], @"screenSizeX/2");
  XCTAssertEqualObjects([[op dimensions] y], @"screenSizeY/3");
  XCTAssertTrue([[[op topLeft] y] containsString:@"-(screenSizeY/3)"], @"got: %@", [[op topLeft] y]);
  XCTAssertThrows([CornerOperation cornerOperationFromString:@"corner top-left resize:screenSizeX/2"], @"a single value must not be ignored");
}

// Phase 8: a malformed/hand-edited snapshots file (wrong inner shapes) must be
// tolerated on load, not crash at launch.
- (void)testMalformedSnapshotDictDoesNotCrash {
  NSDictionary *badSnapshot = @{APPS: @[@"not a dict"]}; // APPS app value is not a dict
  XCTAssertNoThrow([Snapshot snapshotFromDictionary:badSnapshot], @"malformed snapshot must not crash");
  NSDictionary *badList = @{NAME: @"x", SNAPSHOTS: @"not an array", STACK_SIZE: @"nan"};
  XCTAssertNoThrow([SnapshotList snapshotListFromDictionary:badList], @"malformed snapshot list must not crash");
  NSDictionary *badWindow = @{X: @[@1], TITLE: @[@"a"]}; // numeric/string fields supplied as arrays
  XCTAssertNoThrow([WindowSnapshot windowSnapshotFromDictionary:badWindow], @"malformed window must not crash");
}

// Phase 5: a resize op built from a JS-style config with numeric (NSNumber) width/
// height must parse via the shared Operation coercion instead of throwing (move
// already accepted numbers; resize used to throw).
- (void)testResizeAcceptsNumericOptions {
  NSDictionary *opts = @{@"width": @100, @"height": @50}; // commas in the literal would break the macro
  id op = nil;
  XCTAssertNoThrow(op = [Operation operationWithName:@"resize" options:opts], @"numeric resize options should coerce, not throw");
  XCTAssertTrue([op isKindOfClass:[ResizeOperation class]], @"resize builds a ResizeOperation");
  NSSize size = [op getDimensionsWithCurrentWindow:NSMakeRect(0, 0, 500, 400) screenWrapper:[[ScreenWrapper alloc] init]];
  XCTAssertTrue(NSEqualSizes(size, NSMakeSize(600, 450)), @"got: %@", NSStringFromSize(size));
}

// Phase 4: Binding +keyCodeForString: returns a code for a known key and nil for an
// unknown one, so callers can reject bad input instead of coercing nil to keycode 0 ('a').
- (void)testKeyCodeForString {
  XCTAssertNotNil([Binding keyCodeForString:@"a"], @"a known key returns a code");
  XCTAssertNil([Binding keyCodeForString:@"definitelynotakey"], @"an unknown key returns nil");
  XCTAssertNil([Binding keyCodeForString:nil], @"nil input returns nil");
}

// Issue 1: a SnapshotList's stackSize must survive serialization; legacy dicts (no key) fall back to the config default.
- (void)testSnapshotListStackSizeRoundTrip {
  SnapshotList *sl = [[SnapshotList alloc] initWithName:@"t" saveToDisk:YES isStack:YES stackSize:5];
  SnapshotList *loaded = [SnapshotList snapshotListFromDictionary:[sl toDictionary]];
  XCTAssertEqual([loaded stackSize], (NSInteger)5, @"stackSize should survive a serialize/deserialize round trip");
  // legacy dict (no stack-size key) loads via the config default without throwing
  NSDictionary *legacy = @{NAME: @"t", SAVE_TO_DISK: @YES, STACK: @YES, SNAPSHOTS: @[]};
  XCTAssertNoThrow([SnapshotList snapshotListFromDictionary:legacy], @"legacy dict (no stack-size key) loads via config default");
}

// Issue 3: the JS-error capture seam — flat capture/clear and nested no-cross-contamination.
- (void)testJSErrorCaptureSeam {
  JSController *jsc = [JSController getInstance];
  // flat: a throw inside the block is captured and returned; the slot is clear afterward.
  NSException *flat = [jsc captureJSErrorAround:^{ [jsc evaluateRaw:@"throw new Error('errA')"]; } context:@"binding"];
  XCTAssertNotNil(flat, @"a JS throw should be captured");
  XCTAssertTrue([[flat reason] containsString:@"errA"], @"captured error should carry the JS message");
  XCTAssertNil([jsc captureJSErrorAround:^{} context:@"binding"], @"slot should be clear after a take");
  // nested: the outer error survives an inner capture-and-clear (no cross-contamination).
  __block NSException *inner = nil;
  NSException *outer = [jsc captureJSErrorAround:^{
    [jsc evaluateRaw:@"throw new Error('outerA')"];
    inner = [jsc captureJSErrorAround:^{ [jsc evaluateRaw:@"throw new Error('innerB')"]; } context:@"binding"];
  } context:@"binding"];
  XCTAssertTrue([[inner reason] containsString:@"innerB"], @"inner captures its own error");
  XCTAssertTrue([[outer reason] containsString:@"outerA"], @"outer error survives the nested capture");
}

// A limited grant passes AXIsProcessTrusted, so it needs its own warning, and only that one can be silenced.
- (void)testAccessibilityAccessAlerts {
  XCTAssertNil([SlateAppDelegate alertForAccessibilityAccess:AccessibilityAccessAllApps], @"full access must not warn");
  NSAlert *none = [SlateAppDelegate alertForAccessibilityAccess:AccessibilityAccessNone];
  NSAlert *chosen = [SlateAppDelegate alertForAccessibilityAccess:AccessibilityAccessChosenApps];
  NSArray *titles = @[ @"Open System Settings", @"Continue", @"Quit" ];
  XCTAssertEqualObjects([[none buttons] valueForKey:@"title"], titles, @"button order drives the response handling");
  XCTAssertEqualObjects([[chosen buttons] valueForKey:@"title"], titles, @"button order drives the response handling");
  XCTAssertNotEqualObjects([none messageText], [chosen messageText]);
  XCTAssertNotEqualObjects([none informativeText], [chosen informativeText]);
  XCTAssertFalse([none showsSuppressionButton], @"missing access must always warn");
  XCTAssertTrue([chosen showsSuppressionButton], @"a limited grant can be deliberate");
}

- (void)testAccessProblemAlerts {
  NSAlert *refused = [SlateAppDelegate alertForRefusedApp:@"Safari"];
  XCTAssertEqualObjects([[refused buttons] valueForKey:@"title"], (@[ @"Open System Settings", @"Cancel" ]), @"button order drives the response handling");
  XCTAssertTrue([[refused messageText] containsString:@"Safari"]);
  XCTAssertTrue([refused showsSuppressionButton]);
  NSAlert *replaced = [SlateAppDelegate alertForReplacedApp];
  XCTAssertEqualObjects([[replaced buttons] valueForKey:@"title"], (@[ @"Relaunch", @"Later" ]), @"button order drives the response handling");
}

- (void)testAccessItemTitle {
  XCTAssertNil([SlateAppDelegate accessItemTitleForAccess:AccessibilityAccessAllApps refusedApp:nil]);
  NSString *none = [SlateAppDelegate accessItemTitleForAccess:AccessibilityAccessNone refusedApp:nil];
  NSString *chosen = [SlateAppDelegate accessItemTitleForAccess:AccessibilityAccessChosenApps refusedApp:nil];
  NSString *refused = [SlateAppDelegate accessItemTitleForAccess:AccessibilityAccessChosenApps refusedApp:@"Safari"];
  XCTAssertNotNil(none);
  XCTAssertNotNil(chosen);
  XCTAssertNotEqualObjects(none, chosen);
  XCTAssertTrue([refused containsString:@"Safari"], @"got: %@", refused);
}

// Only a refused hotkey may stop a held key from repeating, because `nudge` also fails if just its resize step does.
- (void)testFailedOperationKeepsRepeating {
  Binding *binding = [[Binding alloc] initWithKeystroke:@"1:ctrl" operation:[[FailingOperation alloc] init] repeat:YES];
  BOOL isRefused = [(SlateAppDelegate *)[NSApp delegate] explainFailedHotkey:YES];
  XCTAssertEqual([binding doOperationAsRepeat:YES], !isRefused);
  [binding setOp:[JSOperation jsOperationWithFunction:[[JSController getInstance] evaluateRaw:@"(function() {})"]]];
  XCTAssertTrue([binding doOperationAsRepeat:YES]);
}

// Without this, `snapshot` would replace the saved snapshot with an empty one, and none of them would explain why nothing happened.
- (void)testWindowOperationsFailWithoutAccess {
  XCTSkipIf([AccessibilityWrapper accessWithPrompt:NO] != AccessibilityAccessNone, @"needs a build without the Accessibility permission");
  SlateConfig *config = [SlateConfig getInstance];
  [config addSnapshot:[[Snapshot alloc] init] name:@"testNoAccess" saveToDisk:NO isStack:NO stackSize:1];
  Snapshot *saved = [[[[config snapshots] objectForKey:@"testNoAccess"] snapshots] lastObject];
  XCTAssertNotNil(saved);
  XCTAssertFalse([[Operation operationFromString:@"snapshot testNoAccess"] doOperation]);
  XCTAssertFalse([[Operation operationFromString:@"activate-snapshot testNoAccess delete"] doOperation]);
  XCTAssertEqual([[[[config snapshots] objectForKey:@"testNoAccess"] snapshots] lastObject], saved, @"must be kept");
  [config deleteSnapshot:@"testNoAccess" pop:NO];
  [[JSController getInstance] evaluateRaw:@"slate.layout('testNoAccess', {Finder: {operations: [slate.operation('push', {direction: 'left'})]}})"];
  XCTAssertFalse([[Operation operationFromString:@"layout testNoAccess"] doOperation]);
}

// Only then may a failed hotkey be blamed on the permission.
- (void)testRefusedWindowIsRemembered {
  [AccessibilityWrapper forgetRefusedWindow];
  XCTAssertFalse([AccessibilityWrapper focusedWindowWasRefused]);
  XCTAssertFalse([[Operation operationFromString:@"focus 'No App With This Name'"] doOperation]);
  XCTAssertFalse([AccessibilityWrapper focusedWindowWasRefused], @"the app isn't running, which has nothing to do with the permission");
  NSRunningApplication *frontApp = [[NSWorkspace sharedWorkspace] frontmostApplication];
  if ([AccessibilityWrapper isAppRefused:frontApp]) {
    (void)[[AccessibilityWrapper alloc] init];
    XCTAssertTrue([AccessibilityWrapper focusedWindowWasRefused]);
  }
  [AccessibilityWrapper forgetRefusedWindow];
}

- (void)testSlateMayControlItself {
  XCTAssertFalse([AccessibilityWrapper isAppRefused:[NSRunningApplication currentApplication]]);
}

- (void)testAppUnderPoint {
  NSRect screen = [[[NSScreen screens] firstObject] frame];  // its origin is also the origin of the window list, but at the top
  NSWindow *window = [[NSWindow alloc] initWithContentRect:NSMakeRect(300, 300, 200, 200) styleMask:NSWindowStyleMaskBorderless backing:NSBackingStoreBuffered defer:NO];
  [window setReleasedWhenClosed:NO];
  [window orderFrontRegardless];
  [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.3]];
  NSRunningApplication *app = [AccessibilityWrapper appUnderPoint:NSMakePoint(400, NSMaxY(screen) - 400)];
  [window close];
  XCTAssertEqual([app processIdentifier], getpid());
  XCTAssertNil([AccessibilityWrapper appUnderPoint:NSMakePoint(-100000, -100000)]);
}

// Closing that alert instead of the access alert would lose the relaunch.
- (void)testNewAccessDoesNotCloseAnotherAlert {
  NSWindow *window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 100, 100) styleMask:NSWindowStyleMaskTitled backing:NSBackingStoreBuffered defer:YES];
  [window setReleasedWhenClosed:NO];
  __block BOOL wasUsed = YES;
  NSTimer *timer = [NSTimer timerWithTimeInterval:0.1
                                          repeats:NO
                                            block:^(NSTimer *_) {
                                              wasUsed = [(SlateAppDelegate *)[NSApp delegate] accessWasExtended:AccessibilityAccessAllApps];
                                              [NSApp stopModalWithCode:42];
                                            }];
  [[NSRunLoop mainRunLoop] addTimer:timer forMode:NSModalPanelRunLoopMode];
  XCTAssertEqual([NSApp runModalForWindow:window], 42);
  [window close];
  XCTAssertFalse(wasUsed, @"the next check has to report it again");
}

// A function with the recommended `if (win)` guard ends normally, so nothing else shows that it missed a window.
- (void)testJSOperationFailsWithoutTheWindowItNeeds {
  JSController *jsc = [JSController getInstance];
  BOOL hasWindow = [[[AccessibilityWrapper alloc] init] inited];
  Operation *needsWindow = [JSOperation jsOperationWithFunction:[jsc evaluateRaw:@"(function(win) { if (win) { win.title(); } })"]];
  Operation *needsNone = [JSOperation jsOperationWithFunction:[jsc evaluateRaw:@"(function() {})"]];
  XCTAssertEqual([needsWindow doOperation], hasWindow);
  XCTAssertTrue([needsNone doOperation]);
}

// Without the permission, the app's window events can't be observed, but its launch can.
- (void)testAppOpenedDoesNotNeedAccess {
  JSController *jsc = [JSController getInstance];
  [jsc evaluateRaw:@"var openedApp = null; slate.on('appOpened', function(event, app) { openedApp = app.bundleIdentifier(); });"];
  NSRunningApplication *finder = [[NSRunningApplication runningApplicationsWithBundleIdentifier:@"com.apple.finder"] firstObject];
  XCTAssertNotNil(finder);
  [[RunningApplications getInstance] applicationLaunched:[NSNotification notificationWithName:NSWorkspaceDidLaunchApplicationNotification
                                                                                       object:nil
                                                                                     userInfo:@{NSWorkspaceApplicationKey : finder}]];
  XCTAssertEqualObjects([[jsc evaluateRaw:@"openedApp"] toString], @"com.apple.finder");
}

- (void)testAccessibilityPaneName {
  NSString * (^name)(NSInteger, NSInteger) = ^(NSInteger major, NSInteger minor) {
    return [SlateAppDelegate accessibilityPaneNameForVersion:(NSOperatingSystemVersion){major, minor, 0}];
  };
  XCTAssertEqualObjects(name(26, 5), @"Accessibility");
  XCTAssertEqualObjects(name(27, 0), @"Device Control and Data Access");
  XCTAssertEqualObjects(name(27, 2), @"Device Control and Data Access");
  XCTAssertEqualObjects(name(27, 3), @"System & App Protection Override");
  XCTAssertEqualObjects(name(28, 0), @"System & App Protection Override");
}

// While currentHintOperation is set, every hotkey goes to the hint operation. No characters means no hints.
- (void)testHintWithNothingToShowReleasesHotkeys {
  HintOperation *op = [[HintOperation alloc] initWithCharacters:@""];
  XCTAssertFalse([op doOperation]);
  XCTAssertNil([(SlateAppDelegate *)[NSApp delegate] currentHintOperation]);
}

// JavaScriptCore turns an object or array into an NSDictionary or NSArray when the exported
// parameter is declared `id`, and unmarshall: only understands JSValue.
- (void)testJSObjectArguments {
  JSController *jsc = [JSController getInstance];
  XCTAssertTrue([[jsc evaluateRaw:@"slate.isPointOffScreen({x: -100000, y: -100000})"] toBool]);
  XCTAssertTrue([[jsc evaluateRaw:@"slate.isRectOffScreen({x: -100000, y: -100000, width: 1, height: 1})"] toBool]);
  XCTAssertTrue([[jsc evaluateRaw:@"slate.screenUnderPoint({x: 'screenOriginX+10', y: 'screenOriginY+10'})"] isObject]);
  XCTAssertTrue([[jsc evaluateRaw:@"slate.doOperation('shell', {command: '/usr/bin/true'})"] toBool]);
}

// An Objective-C exception must not reach JavaScriptCore, because it would terminate the app.
- (void)testInvalidExpressionBecomesJSError {
  JSController *jsc = [JSController getInstance];
  NSException *error = [jsc
      captureJSErrorAround:^{
        [jsc evaluateRaw:@"slate.isPointOffScreen({x: 'nonsense+1', y: 0})"];
      }
                   context:@"binding"];
  XCTAssertTrue([[error reason] containsString:@"nonsense"], @"got: %@", [error reason]);
}

- (void)testOperationErrorsBecomeJSErrors {
  JSController *jsc = [JSController getInstance];
  NSException *run = [jsc
      captureJSErrorAround:^{
        [jsc evaluateRaw:@"slate.operation('layout', {name: 'noSuchLayout'}).run()"];
      }
                   context:@"binding"];
  XCTAssertTrue([[run reason] containsString:@"noSuchLayout"], @"got: %@", [run reason]);
}

- (void)testInvalidDupBecomesJSError {
  JSController *jsc = [JSController getInstance];
  NSException *dup = [jsc
      captureJSErrorAround:^{
        [jsc evaluateRaw:@"slate.operation('layout', {name: 'a'}).dup({name: 5})"];
      }
                   context:@"binding"];
  XCTAssertTrue([[dup reason] containsString:@"Invalid name"], @"got: %@", [dup reason]);
}

- (void)testScreenOptionInExpressions {
  JSController *jsc = [JSController getInstance];
  XCTAssertTrue([[jsc evaluateRaw:@"slate.screenUnderPoint({x: 'screenOriginX+10', y: 'screenOriginY+10', screen: 0})"] isObject], @"a number is a valid screen reference");
  NSException *invalid = [jsc
      captureJSErrorAround:^{
        [jsc evaluateRaw:@"slate.screenUnderPoint({x: 'screenOriginX', y: 0, screen: {}})"];
      }
                   context:@"binding"];
  XCTAssertTrue([[invalid reason] containsString:@"Invalid screen"], @"got: %@", [invalid reason]);
}

// Decides whether a hotkey in a refused app beeps or shows the alert, based on JavaScriptCore's wording.
- (void)testMissingWindowError {
  JSController *jsc = [JSController getInstance];
  NSException *missing = [jsc
      captureJSErrorAround:^{
        [jsc evaluateRaw:@"(function(win) { win.title(); })(null)"];
      }
                   context:@"binding"];
  XCTAssertTrue([Binding isMissingWindowError:missing], @"got: %@", [missing reason]);
  NSException *typo = [jsc
      captureJSErrorAround:^{
        [jsc evaluateRaw:@"(function(win) { noSuchFunction(win); })(null)"];
      }
                   context:@"binding"];
  XCTAssertNotNil(typo);
  XCTAssertFalse([Binding isMissingWindowError:typo], @"got: %@", [typo reason]);
}

- (void)testJSDefaultForResolutions {
  NSMutableArray *defaultLayouts = [[SlateConfig getInstance] defaultLayouts];
  NSUInteger count = [defaultLayouts count];
  [[JSController getInstance] evaluateRaw:@"slate.default(['1x1'], slate.operationFromString('relaunch'))"];
  XCTAssertEqual([defaultLayouts count], count + 1, @"an array of resolutions must register a default");
  if ([defaultLayouts count] > count) [defaultLayouts removeLastObject];
}

// JavaScriptCore drops the prototype of an exported class while no instance is alive.
- (void)testScreenIdSurvivesGarbageCollection {
  // Private, but the public JSGarbageCollect may keep unused objects.
  void (*collectGarbage)(JSContextRef) = dlsym(RTLD_DEFAULT, "JSSynchronousGarbageCollectForDebugging");
  XCTAssertTrue(collectGarbage != NULL);
  if (collectGarbage == NULL) return;
  JSController *jsc = [JSController getInstance];
  for (NSInteger i = 0; i < 3; i++) {
    @autoreleasepool {
      JSValue *garbage = [jsc evaluateRaw:@"(function() { for (var i = 0; i < 200000; i++) { var o = {a: [i]}; } return 0; })()"];
      collectGarbage([[garbage context] JSGlobalContextRef]);
    }
  }
  XCTAssertTrue([[jsc evaluateRaw:@"slate.screen().id() === slate.screen().screenId()"] toBool]);
}

- (void)testInvalidShellCommandBecomesJSError {
  NSString *error = jsErrorFrom(@"slate.shell('')");
  XCTAssertTrue([error containsString:@"Invalid Shell Parameter"], @"got: %@", error);
}

- (void)testInvalidLayoutBecomesJSError {
  NSString *error = jsErrorFrom(@"slate.layout('invalidLayout', [])");
  XCTAssertTrue([error containsString:@"Invalid Layout"], @"got: %@", error);
}

- (void)testLayoutRejectsInvalidOperations {
  NSString *error = jsErrorFrom(@"slate.layout('invalidLayout', {iTerm: {operations: ['push left']}})");
  XCTAssertTrue([error containsString:@"push left"], @"got: %@", error);
  error = jsErrorFrom(@"slate.layout('invalidLayout', {iTerm: {operations: [undefined, function() {}]}})");
  XCTAssertTrue([error containsString:@"iTerm"] && [error containsString:@"undefined"], @"got: %@", error);
  error = jsErrorFrom(@"slate.layout('invalidLayout', {iTerm: {operations: undefined}})");
  XCTAssertTrue([error containsString:@"iTerm"] && [error containsString:@"undefined"], @"got: %@", error);
  XCTAssertNil([[[SlateConfig getInstance] layouts] objectForKey:@"invalidLayout"]);
  [[[SlateConfig getInstance] layouts] removeObjectForKey:@"invalidLayout"];
}

- (void)testLayoutFinishesAfterFailedStep {
  NSString *error = jsErrorFrom(@"slate.layout('failingLayout', {"
                                 "  _before_: {operations: slate.operation('shell', {command: '/nonexistent/bogus-command'})},"
                                 "  _after_: {operations: [function() { window.failingLayoutFinished = true; }]}"
                                 "});"
                                 "slate.operation('layout', {name: 'failingLayout'}).run();");
  XCTAssertTrue([error containsString:@"bogus-command"], @"got: %@", error);
  XCTAssertTrue([[[JSController getInstance] evaluateRaw:@"window.failingLayoutFinished === true"] toBool]);
  [[[SlateConfig getInstance] layouts] removeObjectForKey:@"failingLayout"];
}

// Resolutions of another type would throw later, when the screens change.
- (void)testInvalidDefaultBecomesJSError {
  NSMutableArray *defaultLayouts = [[SlateConfig getInstance] defaultLayouts];
  NSUInteger count = [defaultLayouts count];
  for (NSString *config in @[ @"[1, 2]", @"[1, 'a']", @"'abc'" ]) {
    NSString *error = jsErrorFrom([NSString stringWithFormat:@"slate.default(%@, 'someLayout')", config]);
    XCTAssertTrue([error containsString:@"Invalid Screen Configuration"], @"%@ got: %@", config, error);
  }
  XCTAssertEqual([defaultLayouts count], count);
  while ([defaultLayouts count] > count) [defaultLayouts removeLastObject];
}

- (void)testDefaultRejectsInvalidAction {
  NSMutableArray *defaultLayouts = [[SlateConfig getInstance] defaultLayouts];
  NSUInteger count = [defaultLayouts count];
  NSString *error = jsErrorFrom(@"slate.default(2, {})");
  XCTAssertTrue([error containsString:@"Invalid Default"], @"got: %@", error);
  XCTAssertEqual([defaultLayouts count], count);
}

- (void)testJSDefaultForCountString {
  NSMutableArray *defaultLayouts = [[SlateConfig getInstance] defaultLayouts];
  NSUInteger count = [defaultLayouts count];
  XCTAssertNil(jsErrorFrom(@"slate.default('2', 'someLayout')"));
  XCTAssertEqual([defaultLayouts count], count + 1);
  if ([defaultLayouts count] == count) return;
  XCTAssertEqual([(ScreenState *)[defaultLayouts lastObject] type], TYPE_COUNT);
  XCTAssertEqual([(ScreenState *)[defaultLayouts lastObject] count], (NSInteger)2);
  [defaultLayouts removeLastObject];
}

// Events must not run while an operation waits, because they can change the app list it iterates over.
- (void)testShellWaitIgnoresBackgroundChildrenAndEvents {
  __block BOOL timerFired = NO;
  NSTimer *timer = [NSTimer scheduledTimerWithTimeInterval:0.05
                                                   repeats:NO
                                                     block:^(NSTimer *t) {
                                                       timerFired = YES;
                                                     }];
  ShellOperation *op = [[ShellOperation alloc] initWithCommand:@"/bin/sh" args:@[ @"-c", @"sleep 5 & sleep 0.5" ] waitForExit:YES currentPath:nil];
  NSDate *start = [NSDate date];
  XCTAssertTrue([op doOperation]);
  NSTimeInterval elapsed = -[start timeIntervalSinceNow];
  XCTAssertGreaterThan(elapsed, 0.4, @"must wait for the command itself");
  XCTAssertLessThan(elapsed, 2, @"must not wait for its background child");
  XCTAssertFalse(timerFired);
  [timer invalidate];
}

// Without `wait` nobody reads the output, so the command must not block on it.
- (void)testShellWithoutWaitCanWriteMuchOutput {
  NSString *marker = [NSTemporaryDirectory() stringByAppendingPathComponent:[[NSUUID UUID] UUIDString]];
  [ShellUtils run:[NSString stringWithFormat:@"/bin/sh -c 'yes aaaaaaaaaa | head -n 30000 && touch \"%@\"'", marker] wait:NO path:nil];
  NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:5];
  while (![[NSFileManager defaultManager] fileExistsAtPath:marker] && [deadline timeIntervalSinceNow] > 0) [NSThread sleepForTimeInterval:0.05];
  XCTAssertTrue([[NSFileManager defaultManager] fileExistsAtPath:marker]);
  [[NSFileManager defaultManager] removeItemAtPath:marker error:NULL];
}

- (void)testShellOperationReportsLaunchFailure {
  ShellOperation *badCommand = [[ShellOperation alloc] initWithCommand:@"/nonexistent/bogus-command" args:@[] waitForExit:NO currentPath:nil];
  NSString *reason = exceptionReasonFrom(^{
    [badCommand doOperation];
  });
  XCTAssertTrue([reason containsString:@"bogus-command"], @"got: %@", reason);
  ShellOperation *badPath = [[ShellOperation alloc] initWithCommand:@"/bin/ls" args:@[] waitForExit:NO currentPath:@"/nonexistent/bogus-folder"];
  reason = exceptionReasonFrom(^{
    [badPath doOperation];
  });
  XCTAssertTrue([reason containsString:@"bogus-folder"], @"got: %@", reason);
}

// `resize +0 +0` returns NO because nothing changes. A chain would never get past such a sequence.
- (void)testSequenceSucceedsWithNoOpStep {
  Operation *sequence = [Operation operationFromString:@"sequence resize +0 +0 > resize +0 +0"];
  AccessibilityWrapper *aw = [[AccessibilityWrapper alloc] initWithApp:NULL window:NULL];
  ScreenWrapper *sw = [[ScreenWrapper alloc] init];
  XCTAssertTrue([sequence doOperationWithAccessibilityWrapper:aw screenWrapper:sw]);
  [aw setInited:NO];
  XCTAssertFalse([sequence doOperationWithAccessibilityWrapper:aw screenWrapper:sw], @"there is no window to act on");
}

// Stand-ins for windows: AX elements of processes that don't exist, so no event can be registered for them.
- (void)testTrackedWindowsKeepTheirHintNumber {
  RunningApplications *running = [RunningApplications getInstance];
  NSUInteger count = [[running trackedWindows] count];
  AXUIElementRef first = AXUIElementCreateApplication(999991);
  AXUIElementRef second = AXUIElementCreateApplication(999992);
  AXUIElementRef third = AXUIElementCreateApplication(999993);
  AXUIElementRef firstAgain = AXUIElementCreateApplication(999991);

  [running trackWindow:first];
  [running trackWindow:firstAgain];
  XCTAssertEqual([[running trackedWindows] count], count + 1, @"equal elements are the same window");

  NSNumber *secondNumber = [running hintNumberForWindow:second limit:100];
  NSNumber *firstNumber = [running hintNumberForWindow:first limit:100];
  NSNumber *thirdNumber = [running hintNumberForWindow:third limit:100];
  XCTAssertEqual([firstNumber compare:secondNumber], NSOrderedDescending, @"numbers are assigned on request, not when tracking starts");
  XCTAssertEqual([thirdNumber compare:firstNumber], NSOrderedDescending);
  XCTAssertEqualObjects([running hintNumberForWindow:firstAgain limit:100], firstNumber);

  [running stopTrackingWindow:first];
  [running stopTrackingWindow:second];
  XCTAssertEqualObjects([running hintNumberForWindow:third limit:100], thirdNumber, @"other windows keep their number");
  XCTAssertEqualObjects([running hintNumberForWindow:first limit:100], secondNumber, @"the lowest free number is reused first");

  AXUIElementRef fourth = AXUIElementCreateApplication(999994);
  NSInteger limit = [thirdNumber integerValue] + 1;
  AXUIElementRef filler = AXUIElementCreateApplication(999995);
  [running hintNumberForWindow:filler limit:limit];
  XCTAssertNil([running hintNumberForWindow:fourth limit:limit], @"there is no character left");
  [running stopTrackingWindow:third];
  XCTAssertEqualObjects([running hintNumberForWindow:fourth limit:limit], thirdNumber, @"a waiting window gets the next free number");

  [running stopTrackingWindow:first];
  [running stopTrackingWindow:fourth];
  [running stopTrackingWindow:filler];
  XCTAssertEqual([[running trackedWindows] count], count);
  CFRelease(first);
  CFRelease(second);
  CFRelease(third);
  CFRelease(firstAgain);
  CFRelease(fourth);
  CFRelease(filler);
}

// `hide`, `show` and `toggle` look up apps by name, including those started after Slate.
- (void)testAppsInTheListCanBeFoundByName {
  RunningApplications *running = [RunningApplications getInstance];
  NSArray *order = [[running apps] copy];
  NSRunningApplication *app = [order lastObject];
  [[running appNameToApp] removeObjectForKey:[app localizedName]];
  [running bringAppToFront:app];
  XCTAssertEqualObjects([[running appNameToApp] objectForKey:[app localizedName]], app);
  [[running appNameToApp] setObject:app forKey:[app localizedName]];
  [[running apps] setArray:order];
}

@end
