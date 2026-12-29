//
//  AccessibilityWrapper.m
//  Slate
//
//  Created by Jigish Patel on 6/10/11.
//  Copyright 2011 Jigish Patel. All rights reserved.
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

#import "AccessibilityWrapper.h"
#import "Constants.h"
#import "SlateLogger.h"

static AXUIElementRef systemWideElement = NULL;
static NSDictionary *unselectableApps = nil;
// Answers by bundle ID. Each one takes macOS several milliseconds, and hints or layouts need one per app.
static NSMutableDictionary<NSString *, NSNumber *> *trustedApps = nil;
static BOOL focusedWindowWasRefused = NO;
// Seconds. Every AX call blocks the main thread until the app answers, and the default timeout is much longer.
static const float APP_TIMEOUT = 1.0;

static BOOL isTrustedForTarget(CFStringRef target, BOOL prompt) API_AVAILABLE(macos(27.3)) {
  NSDictionary *options = @{
    (__bridge NSString *)kAXTrustedCheckOptionTargetBundleIdentifier : (__bridge NSString *)target,
    (__bridge NSString *)kAXTrustedCheckOptionPrompt : @(prompt)
  };
  return AXIsProcessTrustedWithOptions((__bridge CFDictionaryRef)options);
}

// The system-wide element reports a refusal as kAXErrorCannotComplete, which an unresponsive app causes too.
static BOOL isRefusal(AXError err) {
  return err == kAXErrorAPIDisabled || err == kAXErrorCannotComplete;
}

static CGEventRef passEventThrough(CGEventTapProxy proxy, CGEventType type, CGEventRef event, void *refcon) {
  return event;
}

@implementation AccessibilityWrapper

@synthesize app;
@synthesize window;
@synthesize inited;

// Don't cache the result: the user can change it in System Settings at any time.
+ (AccessibilityAccess)accessWithPrompt:(BOOL)prompt {
  NSDictionary *options = @{(__bridge NSString *)kAXTrustedCheckOptionPrompt : @(prompt)};
  if (!AXIsProcessTrustedWithOptions((__bridge CFDictionaryRef)options)) return AccessibilityAccessNone;
  // The plain check already passes when a single app is allowed.
  if (@available(macOS 27.3, *)) {
    if (!isTrustedForTarget(kAXTrustedCheckTargetAllApplications, NO)) return AccessibilityAccessChosenApps;
  }
  return AccessibilityAccessAllApps;
}

// YES if Slate may not control this app, because it has no access at all or only to other apps.
+ (BOOL)isAppRefused:(NSRunningApplication *)app {
  if (app == nil || [app processIdentifier] == getpid()) return NO;
  AccessibilityAccess access = [AccessibilityWrapper accessWithPrompt:NO];
  if (access != AccessibilityAccessChosenApps) return access == AccessibilityAccessNone;
  if (@available(macOS 27.3, *)) {
    NSString *bundleId = [app bundleIdentifier];
    if (bundleId == nil) return YES;
    NSNumber *trusted = trustedApps[bundleId];
    if (trusted == nil) {
      trusted = @(isTrustedForTarget((__bridge CFStringRef)bundleId, NO));
      if (trustedApps == nil) trustedApps = [NSMutableDictionary dictionary];
      trustedApps[bundleId] = trusted;
    }
    return ![trusted boolValue];
  }
  return NO;
}

// The user can change the answers at any time, so AccessMonitor calls this on every check.
+ (void)forgetTrustedApps {
  [trustedApps removeAllObjects];
}

// Whether a lookup of the focused window failed because of the permission since the last call of forgetRefusedWindow.
+ (BOOL)focusedWindowWasRefused {
  return focusedWindowWasRefused;
}

+ (void)forgetRefusedWindow {
  focusedWindowWasRefused = NO;
}

// macOS shows a dialog if the app is set to "Ask First", and nothing otherwise.
+ (void)askForAccessToApp:(NSRunningApplication *)app {
  if (@available(macOS 27.3, *)) {
    NSString *bundleId = [app bundleIdentifier];
    if (bundleId != nil) isTrustedForTarget((__bridge CFStringRef)bundleId, YES);
  }
}

// AXIsProcessTrusted can stay true after the user removed the permission. Creating an event tap can't.
+ (BOOL)canFilterEvents {
  CFMachPortRef tap = CGEventTapCreate(kCGSessionEventTap, kCGTailAppendEventTap, kCGEventTapOptionDefault, 0, passEventThrough, NULL);
  if (tap == NULL) return NO;
  CFMachPortInvalidate(tap);
  CFRelease(tap);
  return YES;
}

// This wrapper OWNS its app/window AXUIElementRefs. -init keeps the +1 from the
// Copy/Create calls below; -initWithApp:window: CFRetains the (usually borrowed)
// refs it is handed; -dealloc CFReleases both. A caller that passes an already
// owned (+1) ref into -initWithApp:window: must release its own reference after
// constructing the wrapper (the wrapper holds an independent retained copy).
- (id)init {
  self = [super init];
  if (self) {
    [AccessibilityWrapper createSystemWideElement];
    [self setInited:NO];

    // Even a failing request can make macOS ask for access. Only a hotkey may cause that, see askForAccessToApp:.
    if ([AccessibilityWrapper isAppRefused:[[NSWorkspace sharedWorkspace] frontmostApplication]]) {
      SlateLogger(@"ERROR: Not allowed to control the focused application");
      focusedWindowWasRefused = YES;
      return self;
    }

    // Get App that has focus
    CFTypeRef _app = NULL;
    AXError appErr = AXUIElementCopyAttributeValue(systemWideElement, (CFStringRef)kAXFocusedApplicationAttribute, (CFTypeRef *)&_app);
    if (appErr == kAXErrorSuccess && _app != NULL) {
      [self setApp:(AXUIElementRef)_app]; // keep the Copy +1; released in dealloc

      // Get Window that has focus
      CFTypeRef _window = NULL;
      AXError windowErr = AXUIElementCopyAttributeValue(app, (CFStringRef)NSAccessibilityFocusedWindowAttribute, (CFTypeRef *)&_window);
      if (windowErr == kAXErrorSuccess) {
        [self setWindow:(AXUIElementRef)_window];
        [self setInited:YES];
      } else {
        [self setInited:NO];
        if (isRefusal(windowErr)) focusedWindowWasRefused = YES;
        SlateLogger(@"ERROR: Could not fetch focused window (AXError %d)", windowErr);
      }
    } else {
      [self setInited:NO];
      if (isRefusal(appErr)) focusedWindowWasRefused = YES;
      SlateLogger(@"ERROR: Could not fetch focused application (AXError %d)", appErr);
    }
  }

  return self;
}

- (id)initWithApp:(AXUIElementRef)appRef window:(AXUIElementRef)windowRef {
  self = [super init];
  if (self) {
    [AccessibilityWrapper createSystemWideElement];
    [self setApp:(appRef != NULL ? (AXUIElementRef)CFRetain(appRef) : NULL)];
    [self setWindow:(windowRef != NULL ? (AXUIElementRef)CFRetain(windowRef) : NULL)];
    [self setInited:YES];
  }

  return self;
}

- (void)dealloc {
  if (app != NULL) CFRelease(app);
  if (window != NULL) CFRelease(window);
}

+ (NSPoint)getTopLeftForWindow:(AXUIElementRef)window {
  CFTypeRef _cPosition = NULL;
  NSPoint cTopLeft;

  if (AXUIElementCopyAttributeValue(window, (CFStringRef)NSAccessibilityPositionAttribute, (CFTypeRef *)&_cPosition) == kAXErrorSuccess) {
    if (!AXValueGetValue(_cPosition, kAXValueCGPointType, (void *)&cTopLeft)) {
      SlateLogger(@"ERROR: Could not decode position");
      cTopLeft = NSMakePoint(0, 0);
    }
  } else {
    SlateLogger(@"ERROR: Could not fetch position");
    cTopLeft = NSMakePoint(0, 0);
  }
  if (_cPosition != NULL) CFRelease(_cPosition);

  return cTopLeft;
}

- (NSPoint)getCurrentTopLeft {
  return [AccessibilityWrapper getTopLeftForWindow:window];
}

+ (NSSize)getSizeForWindow:(AXUIElementRef)window {
  CFTypeRef _cSize = NULL;
  NSSize cSize;

  if (AXUIElementCopyAttributeValue(window, (CFStringRef)NSAccessibilitySizeAttribute, (CFTypeRef *)&_cSize) == kAXErrorSuccess) {
    if (!AXValueGetValue(_cSize, kAXValueCGSizeType, (void *)&cSize)) {
      SlateLogger(@"ERROR: Could not decode size");
      cSize = NSMakeSize(0, 0);
    }
  } else {
    SlateLogger(@"ERROR: Could not fetch size");
    cSize = NSMakeSize(0, 0);
  }
  if (_cSize != NULL) CFRelease(_cSize);

  return cSize;
}

- (NSSize)getCurrentSize {
  return [AccessibilityWrapper getSizeForWindow:window];
}

- (BOOL)moveWindow:(NSPoint)thePoint {
  CFTypeRef _position;
  _position = (CFTypeRef)(AXValueCreate(kAXValueCGPointType, (const void *)&thePoint));
  if (AXUIElementSetAttributeValue(window, (CFStringRef)NSAccessibilityPositionAttribute, (CFTypeRef *)_position) != kAXErrorSuccess) {
    SlateLogger(@"ERROR: Could not change position");
    if (_position != NULL) CFRelease(_position);
    return NO;
  }
  if (_position != NULL) CFRelease(_position);
  return YES;
}

- (BOOL)resizeWindow:(NSSize)theSize {
  CFTypeRef _size;
  _size = (CFTypeRef)(AXValueCreate(kAXValueCGSizeType, (const void *)&theSize));
  if (AXUIElementSetAttributeValue(window, (CFStringRef)NSAccessibilitySizeAttribute, (CFTypeRef *)_size) != kAXErrorSuccess) {
    SlateLogger(@"ERROR: Could not change size");
    if (_size != NULL) CFRelease(_size);
    return NO;
  }
  if (_size != NULL) CFRelease(_size);
  return YES;
}

- (BOOL)focus {
  return [AccessibilityWrapper focusWindow:[self window]];
}

- (BOOL)isMinimizedOrHidden {
  return [AccessibilityWrapper isWindowMinimizedOrHidden:[self window] inApp:[self app]];
}

- (BOOL)isMovable {
  return [self moveWindow:[self getCurrentTopLeft]];
}

- (BOOL)isResizable {
  return [self resizeWindow:[self getCurrentSize]];
}

- (NSString *)getTitle {
  return [AccessibilityWrapper getTitle:[self window]];
}

- (pid_t)processIdentifier {
  return [AccessibilityWrapper processIdentifierOfUIElement:[self app]];
}

+ (BOOL)focusApp:(NSRunningApplication *)app {
  SlateLogger(@"Focusing app: '%@'", [app localizedName]);
  if ([AccessibilityWrapper isAppRefused:app]) return [app activateWithOptions:0];
  AXUIElementRef appRef = AXUIElementCreateApplication([app processIdentifier]);
  AXError err = AXUIElementSetAttributeValue(appRef, (CFStringRef)NSAccessibilityFrontmostAttribute, kCFBooleanTrue);
  if (appRef != NULL) CFRelease(appRef);
  if (err != kAXErrorSuccess) {
    SlateLogger(@"ERROR: Could not change focus to app (AXError %d), activating it instead", err);
    return [app activateWithOptions:0];
  }
  return YES;
}

+ (BOOL)focusMainWindow:(NSRunningApplication *)app {
  if ([AccessibilityWrapper isAppRefused:app]) return [AccessibilityWrapper focusApp:app];
  BOOL couldFocus = YES;
  CFTypeRef _window = NULL;
  pid_t focusPID = [app processIdentifier];
  AXUIElementRef focusAppRef = AXUIElementCreateApplication(focusPID);
  AXError focusErr = AXUIElementCopyAttributeValue(focusAppRef, (CFStringRef)NSAccessibilityFocusedWindowAttribute, (CFTypeRef *)&_window);
  CFRelease(focusAppRef);
  // On AX failure the out-param may be left untouched; _window is initialized to
  // NULL above and the error checked here so we never use an indeterminate ref.
  if (focusErr != kAXErrorSuccess || _window == NULL) return [AccessibilityWrapper focusApp:app];
  if (AXUIElementSetAttributeValue((AXUIElementRef)_window, (CFStringRef)NSAccessibilityMainAttribute, kCFBooleanTrue) != kAXErrorSuccess) {
    SlateLogger(@"ERROR: Could not change focus to window");
    couldFocus = NO;
  }
  NSRunningApplication *focusApp = [NSRunningApplication runningApplicationWithProcessIdentifier:focusPID];
  [focusApp activateWithOptions:0];
  if (_window != NULL) CFRelease(_window);
  return couldFocus;
}

+ (BOOL)focusWindow:(AXUIElementRef)window {
  BOOL couldFocus = YES;
  if (AXUIElementSetAttributeValue(window, (CFStringRef)NSAccessibilityMainAttribute, kCFBooleanTrue) != kAXErrorSuccess) {
    SlateLogger(@"ERROR: Could not change focus to window");
    couldFocus = NO;
  }
  pid_t focusPID = [AccessibilityWrapper processIdentifierOfUIElement:window];
  NSRunningApplication *focusApp = [NSRunningApplication runningApplicationWithProcessIdentifier:focusPID];
  [focusApp activateWithOptions:0];
  return couldFocus;
}

+ (pid_t)processIdentifierOfUIElement:(AXUIElementRef)element {
  [AccessibilityWrapper createSystemWideElement];
  pid_t pid = 0;
  if (AXUIElementGetPid (element, &pid) == kAXErrorSuccess) {
    return pid;
  } else {
    return 0;
  }
}

+ (CFArrayRef)windowsInApp:(AXUIElementRef)app {
  pid_t pid = [AccessibilityWrapper processIdentifierOfUIElement:app];
  if ([AccessibilityWrapper isAppRefused:[NSRunningApplication runningApplicationWithProcessIdentifier:pid]]) return nil;
  [AccessibilityWrapper createSystemWideElement];

  AXUIElementSetMessagingTimeout(app, APP_TIMEOUT);

  CFArrayRef _windows;
  if (AXUIElementCopyAttributeValues(app, kAXWindowsAttribute, 0, 100, &_windows) == kAXErrorSuccess) {
    return _windows;
  }
  return nil;
}

+ (CFArrayRef)windowsInRunningApp:(NSRunningApplication *)app {
  AXUIElementRef appRef = AXUIElementCreateApplication([app processIdentifier]);
  CFArrayRef result = [AccessibilityWrapper windowsInApp:appRef];
  CFRelease(appRef);
  return result;
}

+ (AXUIElementRef)focusedWindowInRunningApp:(NSRunningApplication *)app {
  if ([AccessibilityWrapper isAppRefused:app]) return NULL;
  CFTypeRef _window = NULL;
  AXUIElementRef appRef = AXUIElementCreateApplication([app processIdentifier]);
  AXUIElementSetMessagingTimeout(appRef, APP_TIMEOUT);
  AXUIElementCopyAttributeValue(appRef, (CFStringRef)NSAccessibilityFocusedWindowAttribute, (CFTypeRef *)&_window);
  CFRelease(appRef);
  return _window;
}

+ (BOOL)isMainWindow:(AXUIElementRef)window {
  [AccessibilityWrapper createSystemWideElement];
  CFTypeRef _isMain = NULL;
  BOOL isMain = NO;
  if (AXUIElementCopyAttributeValue(window, (CFStringRef)NSAccessibilityMainAttribute, (CFTypeRef *)&_isMain) == kAXErrorSuccess) {
    isMain = [(__bridge NSNumber *) _isMain boolValue];
  }
  if (_isMain != NULL) CFRelease(_isMain); // balance the Copy +1 (was leaked on the success path)
  return isMain;
}

+ (NSString *)getTitle:(AXUIElementRef)window {
  [AccessibilityWrapper createSystemWideElement];
  CFTypeRef _title = NULL;
  if (AXUIElementCopyAttributeValue(window, (CFStringRef)NSAccessibilityTitleAttribute, (CFTypeRef *)&_title) == kAXErrorSuccess) {
    NSString *title = (__bridge NSString *) _title;
    if (_title != NULL) CFRelease(_title);
    return title;
  }
  if (_title != NULL) CFRelease(_title);
  return @"";
}

+ (BOOL)isWindowMinimizedOrHidden:(AXUIElementRef)window inApp:(AXUIElementRef)app {
  [AccessibilityWrapper createSystemWideElement];
  CFTypeRef _isMinimized = NULL;
  CFTypeRef _isHidden = NULL;
  BOOL isMinimized = NO;
  BOOL isHidden = NO;
  if (AXUIElementCopyAttributeValue(app, (CFStringRef)NSAccessibilityHiddenAttribute, (CFTypeRef *)&_isHidden) == kAXErrorSuccess) {
    NSNumber *isHiddenNum = (__bridge NSNumber *) _isHidden;
    isHidden = [isHiddenNum boolValue];
  }
  if (AXUIElementCopyAttributeValue(window, (CFStringRef)NSAccessibilityMinimizedAttribute, (CFTypeRef *)&_isMinimized) == kAXErrorSuccess) {
    NSNumber *isMinimizedNum = (__bridge NSNumber *) _isMinimized;
    isMinimized = [isMinimizedNum boolValue];
  }
  if (_isHidden != NULL) CFRelease(_isHidden);       // balance the Copy +1 (was leaked)
  if (_isMinimized != NULL) CFRelease(_isMinimized);
  return isMinimized || isHidden;
}

// The app whose normal window is in front at this point. Unlike an AX query, this doesn't contact the app.
+ (NSRunningApplication *)appUnderPoint:(NSPoint)point {
  NSArray *windows = CFBridgingRelease(CGWindowListCopyWindowInfo(kCGWindowListOptionOnScreenOnly | kCGWindowListExcludeDesktopElements, kCGNullWindowID));
  for (NSDictionary *window in windows) {  // front to back
    if ([window[(__bridge NSString *)kCGWindowLayer] integerValue] != kCGNormalWindowLevel) continue;
    CGRect bounds;
    if (!CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)window[(__bridge NSString *)kCGWindowBounds], &bounds)) continue;
    if (!CGRectContainsPoint(bounds, point)) continue;
    return [NSRunningApplication runningApplicationWithProcessIdentifier:[window[(__bridge NSString *)kCGWindowOwnerPID] intValue]];
  }
  return nil;
}

+ (AXUIElementRef)windowUnderPoint:(NSPoint)point {
  // The query would go to the app under the point.
  if ([AccessibilityWrapper accessWithPrompt:NO] != AccessibilityAccessAllApps && [AccessibilityWrapper isAppRefused:[AccessibilityWrapper appUnderPoint:point]]) return NULL;
  [AccessibilityWrapper createSystemWideElement];
  AXUIElementRef _element;
  if ((AXUIElementCopyElementAtPosition(systemWideElement, point.x, point.y, &_element) == kAXErrorSuccess) && _element) {
    CFTypeRef _role;
    if (AXUIElementCopyAttributeValue(_element, (CFStringRef)NSAccessibilityRoleAttribute, (CFTypeRef *)&_role) == kAXErrorSuccess) {
      if ([(__bridge NSString *)_role isEqualToString:NSAccessibilityWindowRole]) {
        if (_role != NULL) CFRelease(_role);
        return _element;
      }
      if (_role != NULL) CFRelease(_role);
    }
    CFTypeRef _window;
    if (AXUIElementCopyAttributeValue(_element, (CFStringRef)NSAccessibilityWindowAttribute, (CFTypeRef *)&_window) == kAXErrorSuccess) {
      if (_element != NULL) CFRelease(_element);
      return (AXUIElementRef)_window;
    }
    SlateLogger(@"Warning, returning raw accessibility element %@", _element);
    return _element;
  }
  SlateLogger(@"Returning null");
  return NULL;
}

+ (AXUIElementRef)applicationForElement:(AXUIElementRef)element {
  return AXUIElementCreateApplication([AccessibilityWrapper processIdentifierOfUIElement:element]);
}

+ (void)createSystemWideElement {
  if (systemWideElement == NULL) {
    systemWideElement = AXUIElementCreateSystemWide();
    unselectableApps = [NSDictionary dictionaryWithObjectsAndKeys:@"SystemUIServer", @"SystemUIServer",
                                                                  @"Slate", @"Slate",
                                                                  @"Dropbox", @"Dropbox",
                                                                  @"loginwindow", @"loginwindow", nil];
  }
}

+ (BOOL)isWindow:(AXUIElementRef)element {
  CFTypeRef _role = NULL;
  BOOL isWindow = NO;
  if (AXUIElementCopyAttributeValue(element, (CFStringRef)NSAccessibilityRoleAttribute, &_role) == kAXErrorSuccess) {
    isWindow = [NSAccessibilityWindowRole isEqualToString:(__bridge NSString *)_role];
  }
  if (_role != NULL) CFRelease(_role);
  return isWindow;
}

+ (NSString *)getRole:(AXUIElementRef)element {
  if (element == NULL || element == nil) return nil;
  CFTypeRef _role;
  if (AXUIElementCopyAttributeValue(element, (CFStringRef)NSAccessibilityRoleAttribute, &_role) == kAXErrorSuccess) {
    NSString *role =  (__bridge NSString *)_role;
    if (_role != NULL) CFRelease(_role);
    return role;
  }
  return nil;
}

@end
