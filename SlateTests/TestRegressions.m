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

// Phase 3: resizeStringToInt parsing, including the empty-string crash guard.
- (void)testResizeStringToInt {
  ResizeOperation *op = [[ResizeOperation alloc] init];
  XCTAssertEqual([op resizeStringToInt:@"+100" withValue:500], (NSInteger)100, @"absolute +");
  XCTAssertEqual([op resizeStringToInt:@"-30" withValue:500], (NSInteger)-30, @"absolute -");
  XCTAssertEqual([op resizeStringToInt:@"+10%" withValue:500], (NSInteger)50, @"percent of value");
  XCTAssertEqual([op resizeStringToInt:@"-10%" withValue:500], (NSInteger)-50, @"negative percent");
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

@end
