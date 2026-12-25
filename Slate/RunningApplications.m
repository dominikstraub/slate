//
//  RunningApplications.m
//  Slate
//
//  Created by Jigish Patel on 3/22/12.
//  Copyright 2012 Jigish Patel. All rights reserved.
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

#import "RunningApplications.h"
#import "SlateLogger.h"
#import "AccessibilityWrapper.h"
#import "Constants.h"
#import "JSController.h"
#import "JSWindowWrapper.h"
#import "JSApplicationWrapper.h"
#import "SlateConfig.h"

// A window is identified by its AX element, because titles change and aren't unique.
@interface TrackedWindow : NSObject
@property(strong) id element;  // AXUIElementRef
@property(strong) NSRunningApplication *app;
@property(assign) AXObserverRef observer;  // NULL if it couldn't be registered
@property(strong) NSNumber *hintNumber;    // nil until the window gets a hint
@end

@implementation TrackedWindow
@end

@interface RunningApplications ()
- (void)trackTitledWindow:(AXUIElementRef)element;
@end

@implementation RunningApplications

@synthesize apps, appNameToApp, trackedWindows, pidToObserver;

static RunningApplications *_instance = nil;

+ (RunningApplications *)getInstance {
  @synchronized([RunningApplications class]) {
    if (!_instance)
      _instance = [[[RunningApplications class] alloc] init];
    return _instance;
  }
}

+ (BOOL)isAppSelectable:(NSRunningApplication *)app {
  return [app activationPolicy] == NSApplicationActivationPolicyRegular;
}

static NSDictionary *eventNameDict = nil;

static NSString *prettyifyEventName(NSString *event) {
  if (eventNameDict == nil) {
    eventNameDict = [NSDictionary dictionaryWithObjectsAndKeys:@"windowClosed", [NSString stringWithFormat:@"%@", kAXUIElementDestroyedNotification],
                                                               @"windowMoved", [NSString stringWithFormat:@"%@", kAXMovedNotification],
                                                               @"windowResized", [NSString stringWithFormat:@"%@", kAXResizedNotification],
                                                               @"windowOpened", [NSString stringWithFormat:@"%@", kAXWindowCreatedNotification],
                                                               @"windowFocused", [NSString stringWithFormat:@"%@", kAXFocusedWindowChangedNotification],
                                                               @"windowTitleChanged", [NSString stringWithFormat:@"%@", kAXTitleChangedNotification],
                                                               @"appClosed", NSWorkspaceDidTerminateApplicationNotification,
                                                               @"appOpened", NSWorkspaceDidLaunchApplicationNotification,
                                                               @"appHidden", NSWorkspaceDidHideApplicationNotification,
                                                               @"appUnhidden", NSWorkspaceDidUnhideApplicationNotification,
                                                               @"appActivated", NSWorkspaceDidActivateApplicationNotification,
                                                               @"appDeactivated", NSWorkspaceDidDeactivateApplicationNotification, nil];
  }
  return [eventNameDict objectForKey:event];
}

static void runWindowJSCallbacks(AXUIElementRef element, CFStringRef notification) {
  // Run any js callbacks
  AXUIElementRef appRef = [AccessibilityWrapper applicationForElement:element]; // +1 owned
  AccessibilityWrapper *openedWindow = [[AccessibilityWrapper alloc] initWithApp:appRef window:element];
  if (appRef != NULL) CFRelease(appRef); // wrapper holds its own copy; `element` is borrowed (do NOT release)
  NSString *eventName = prettyifyEventName([NSString stringWithFormat:@"%@", notification]);
  [[JSController getInstance] runCallbacks:eventName
                                   payload:[[JSWindowWrapper alloc] initWithAccessibilityWrapper:openedWindow screenWrapper:[[ScreenWrapper alloc] init]]];
}

static void windowChanged(AXObserverRef observer, AXUIElementRef element, CFStringRef notification, void *refcon) {
  RunningApplications *ref = (__bridge RunningApplications *)refcon;
  SlateLogger(@">> WINDOW CHANGED, %@ <<", notification);
  NSRunningApplication *app = [NSRunningApplication runningApplicationWithProcessIdentifier:[AccessibilityWrapper processIdentifierOfUIElement:element]];
  if (CFStringCompare(notification, kAXUIElementDestroyedNotification, 0) == kCFCompareEqualTo) {
    SlateLogger(@">> WINDOW DESTROYED <<");
    [ref stopTrackingWindow:element];
  }
  NSString *eventName = prettyifyEventName([NSString stringWithFormat:@"%@", notification]);
  [[JSController getInstance] runCallbacks:eventName
                                   payload:[[JSApplicationWrapper alloc] initWithRunningApplication:app screenWrapper:[[ScreenWrapper alloc] init]]];
}

// Returns NULL if the destroyed event can't be observed. The caller owns the observer.
static AXObserverRef createWindowObserver(AXUIElementRef element, RunningApplications *ref) {
  AXObserverRef observer = NULL;
  if (AXObserverCreate([AccessibilityWrapper processIdentifierOfUIElement:element], windowChanged, &observer) != kAXErrorSuccess) return NULL;
  if (AXObserverAddNotification(observer, element, kAXUIElementDestroyedNotification, (__bridge void *)ref) != kAXErrorSuccess) {
    CFRelease(observer);
    return NULL;
  }
  if ([[SlateConfig getInstance] getBoolConfig:JS_RECEIVE_MOVE_EVENT]) {
    AXObserverAddNotification(observer, element, kAXMovedNotification, (__bridge void *)ref);
  }
  if ([[SlateConfig getInstance] getBoolConfig:JS_RECEIVE_RESIZE_EVENT]) {
    AXObserverAddNotification(observer, element, kAXResizedNotification, (__bridge void *)ref);
  }
  CFRunLoopAddSource([[NSRunLoop currentRunLoop] getCFRunLoop], AXObserverGetRunLoopSource(observer), kCFRunLoopDefaultMode);
  return observer;
}

+ (NSRunningApplication *)focusedApp {
  return [[NSWorkspace sharedWorkspace] frontmostApplication];
}

static void windowCallback(AXObserverRef observer, AXUIElementRef element, CFStringRef notification, void *refcon) {
  SlateLogger(@">>> %@ for %@", notification, [AccessibilityWrapper getRole:element]);
  if (![AccessibilityWrapper isWindow:element]) return;
  // A new title or focus can belong to a window that isn't tracked yet, for example because it was on another Space.
  [(__bridge RunningApplications *)refcon trackTitledWindow:element];
  runWindowJSCallbacks(element, notification);
  SlateLogger(@">>> END %@ for %@", notification, [AccessibilityWrapper getRole:element]);
}

- (id)init {
  self = [super init];
  if (self) {
    apps = [NSMutableArray array];
    appNameToApp = [NSMutableDictionary dictionary];
    trackedWindows = [NSMutableArray array];
    pidToObserver = [NSMutableDictionary dictionary];
    SlateLogger(@"------------------ Checking Running Applications ------------------");
    NSArray *appsArr = [[NSWorkspace sharedWorkspace] runningApplications];
    NSRunningApplication *currentApp = [NSRunningApplication currentApplication];
    for (NSRunningApplication *app in appsArr) {
      if ([RunningApplications isAppSelectable:app]) {
        SlateLogger(@"  Selectable: %@", [app localizedName]);
        [apps addObject:app];
        if ([app localizedName] != nil) [appNameToApp setObject:app forKey:[app localizedName]];
        SlateLogger(@"    I see application '%@'", [app localizedName]);
        [self trackWindowsOfApp:app];
        if ([self isCurrentApplication:app]) {
          currentApp = app;
        }
        AXError err;
        AXUIElementRef sendingApp = AXUIElementCreateApplication([app processIdentifier]);
        AXObserverRef observer;
        err = AXObserverCreate([app processIdentifier], windowCallback, &observer);
        if (err == kAXErrorSuccess) { // observer is uninitialized on failure; don't use it
          AXObserverAddNotification(observer, sendingApp, kAXWindowCreatedNotification, (__bridge void *)self);
          AXObserverAddNotification(observer, sendingApp, kAXFocusedWindowChangedNotification, (__bridge void *)self);
          err = AXObserverAddNotification(observer, sendingApp, kAXTitleChangedNotification, (__bridge void *)self);
          if (err != kAXErrorSuccess) {
            AXObserverRemoveNotification(observer, sendingApp, kAXWindowCreatedNotification);
            AXObserverRemoveNotification(observer, sendingApp, kAXFocusedWindowChangedNotification);
            AXObserverRemoveNotification(observer, sendingApp, kAXTitleChangedNotification);
            CFRelease(observer);
          } else {
            CFRunLoopAddSource ([[NSRunLoop currentRunLoop] getCFRunLoop], AXObserverGetRunLoopSource(observer), kCFRunLoopDefaultMode);
            [pidToObserver setObject:[NSValue valueWithPointer:observer] forKey:[NSNumber numberWithInteger:[app processIdentifier]]];
          }
        }
        CFRelease(sendingApp);
      }
    }
    SlateLogger(@"CURRENT APP = '%@'", [currentApp localizedName]);
    [self bringAppToFront:currentApp];
    SlateLogger(@"------------------ Done Checking Running Applications ------------------");
    [[[NSWorkspace sharedWorkspace] notificationCenter] addObserver:self selector:@selector(applicationKilled:) name:NSWorkspaceDidTerminateApplicationNotification object:nil];
    [[[NSWorkspace sharedWorkspace] notificationCenter] addObserver:self selector:@selector(applicationLaunched:) name:NSWorkspaceDidLaunchApplicationNotification object:nil];
    [[[NSWorkspace sharedWorkspace] notificationCenter] addObserver:self selector:@selector(applicationDeactivated:) name:NSWorkspaceDidHideApplicationNotification object:nil];
    [[[NSWorkspace sharedWorkspace] notificationCenter] addObserver:self selector:@selector(applicationActivated:) name:NSWorkspaceDidUnhideApplicationNotification object:nil];
    [[[NSWorkspace sharedWorkspace] notificationCenter] addObserver:self selector:@selector(applicationDeactivated:) name:NSWorkspaceDidDeactivateApplicationNotification object:nil];
    [[[NSWorkspace sharedWorkspace] notificationCenter] addObserver:self selector:@selector(applicationActivated:) name:NSWorkspaceDidActivateApplicationNotification object:nil];
  }
  return self;
}

- (NSRunningApplication *)currentApplication {
  // ownsMenuBar is 10.7+ only
  if ([[NSRunningApplication currentApplication] respondsToSelector:@selector(ownsMenuBar)]) {
    NSArray *appsArr = [[NSWorkspace sharedWorkspace] runningApplications];
    for (NSRunningApplication *app in appsArr) {
      if ([RunningApplications isAppSelectable:app]) {
        if ([app ownsMenuBar]) return app;
      }
    }
  }
  return [NSRunningApplication currentApplication];
}

- (BOOL)isCurrentApplication:(NSRunningApplication *)app {
  // ownsMenuBar is 10.7+ only
  if ([[NSRunningApplication currentApplication] respondsToSelector:@selector(ownsMenuBar)]) {
    return [app ownsMenuBar];
  }
  return app == [NSRunningApplication currentApplication];
}

- (TrackedWindow *)trackedWindowForElement:(AXUIElementRef)element {
  for (TrackedWindow *window in trackedWindows) {
    if (CFEqual((__bridge AXUIElementRef)[window element], element)) return window;
  }
  return nil;
}

- (void)trackWindow:(AXUIElementRef)element {
  TrackedWindow *window = [self trackedWindowForElement:element];
  if (window == nil) {
    window = [[TrackedWindow alloc] init];
    [window setElement:(__bridge id)element];
    [window setApp:[NSRunningApplication runningApplicationWithProcessIdentifier:[AccessibilityWrapper processIdentifierOfUIElement:element]]];
    [trackedWindows addObject:window];
  }
  // This can fail while the app is busy, so every later call tries again.
  if ([window observer] == NULL) [window setObserver:createWindowObserver(element, self)];
}

// Windows without a title are skipped because they are invisible.
- (void)trackTitledWindow:(AXUIElementRef)element {
  if ([[AccessibilityWrapper getTitle:element] length] > 0) [self trackWindow:element];
}

- (void)trackWindowsOfApp:(NSRunningApplication *)app {
  CFArrayRef windows = [AccessibilityWrapper windowsInRunningApp:app];
  if (windows == NULL) return;
  for (CFIndex i = 0; i < CFArrayGetCount(windows); i++) {
    [self trackTitledWindow:CFArrayGetValueAtIndex(windows, i)];
  }
  CFRelease(windows);
}

// Only call this if the window was destroyed or its app quit. A window that is missing from its app's window list
// can be on another Space, and while the screen is locked all windows look invalid.
- (void)stopTracking:(TrackedWindow *)window {
  if ([window observer] != NULL) {
    CFRunLoopRemoveSource([[NSRunLoop currentRunLoop] getCFRunLoop], AXObserverGetRunLoopSource([window observer]), kCFRunLoopDefaultMode);
    CFRelease([window observer]);
    [window setObserver:NULL];
  }
  [trackedWindows removeObjectIdenticalTo:window];
}

- (void)stopTrackingWindow:(AXUIElementRef)element {
  TrackedWindow *window = [self trackedWindowForElement:element];
  if (window != nil) [self stopTracking:window];
}

// The lowest number below the limit that no other window has, kept until the window is closed. Returns nil if there is
// none, so that the window gets one on a later call, once another window is closed.
- (NSNumber *)hintNumberForWindow:(AXUIElementRef)element limit:(NSInteger)limit {
  [self trackWindow:element];
  TrackedWindow *window = [self trackedWindowForElement:element];
  if ([window hintNumber] == nil) {
    NSArray *usedNumbers = [trackedWindows valueForKey:@"hintNumber"];
    for (NSInteger i = 0; i < limit; i++) {
      NSNumber *number = [NSNumber numberWithInteger:i];
      if ([usedNumbers containsObject:number]) continue;
      [window setHintNumber:number];
      break;
    }
  }
  return [window hintNumber];
}

/*- (void)notificationRecieved:(id)notification {
  SlateLogger(@"NOTE RECIEVED: %@", [notification name]);
}*/

- (void)applicationActivated:(id)notification {
  SlateLogger(@"Activated: %@", [notification name]);
  NSRunningApplication *activatedApp = [[notification userInfo] objectForKey:NSWorkspaceApplicationKey];
  if ([[activatedApp localizedName] isEqualToString:@"Slate"]) return;
  [self bringAppToFront:activatedApp];
  // An app whose only window is on another Space doesn't send a focus event for it.
  if ([RunningApplications isAppSelectable:activatedApp]) {
    AXUIElementRef focusedWindow = [AccessibilityWrapper focusedWindowInRunningApp:activatedApp];  // +1 owned
    if (focusedWindow != NULL) {
      [self trackTitledWindow:focusedWindow];
      CFRelease(focusedWindow);
    }
  }
  NSString *eventName = prettyifyEventName([notification name]);
  [[JSController getInstance] runCallbacks:eventName
                                   payload:[[JSApplicationWrapper alloc] initWithRunningApplication:activatedApp screenWrapper:[[ScreenWrapper alloc] init]]];
}

- (void)applicationDeactivated:(id)notification {
  SlateLogger(@"Deactivated: %@", [notification name]);
  NSRunningApplication *deactivatedApp = [[notification userInfo] objectForKey:NSWorkspaceApplicationKey];
  NSString *eventName = prettyifyEventName([notification name]);
  [[JSController getInstance] runCallbacks:eventName
                                   payload:[[JSApplicationWrapper alloc] initWithRunningApplication:deactivatedApp screenWrapper:[[ScreenWrapper alloc] init]]];
}

- (void)applicationLaunched:(id)notification {
  SlateLogger(@"Launched: %@", [notification name]);
  NSRunningApplication *launchedApp = [[notification userInfo] objectForKey:NSWorkspaceApplicationKey];
  if ([[launchedApp localizedName] isEqualToString:@"Slate"]) return;
  NSNumber *appPID = [NSNumber numberWithInteger:[launchedApp processIdentifier]];
  // If we somehow already track this PID, release the old app-level observer before
  // overwriting pidToObserver below (otherwise its run-loop source + ref leak).
  NSValue *existingObserver = [pidToObserver objectForKey:appPID];
  if (existingObserver != nil) {
    AXObserverRef oldObserver = (AXObserverRef)[existingObserver pointerValue];
    CFRunLoopRemoveSource([[NSRunLoop currentRunLoop] getCFRunLoop], AXObserverGetRunLoopSource(oldObserver), kCFRunLoopDefaultMode);
    CFRelease(oldObserver);
    [pidToObserver removeObjectForKey:appPID];
  }
  AXError err;
  AXUIElementRef sendingApp = AXUIElementCreateApplication([launchedApp processIdentifier]);
  AXObserverRef observer;
  err = AXObserverCreate([launchedApp processIdentifier], windowCallback, &observer);
  if (err != kAXErrorSuccess) {
    CFRelease(sendingApp);
    return;
  }
  AXObserverAddNotification(observer, sendingApp, kAXWindowCreatedNotification, (__bridge void *)self);
  AXObserverAddNotification(observer, sendingApp, kAXFocusedWindowChangedNotification, (__bridge void *)self);
  err = AXObserverAddNotification(observer, sendingApp, kAXTitleChangedNotification, (__bridge void *)self);
  if (err != kAXErrorSuccess) {
    AXObserverRemoveNotification(observer, sendingApp, kAXWindowCreatedNotification);
    AXObserverRemoveNotification(observer, sendingApp, kAXFocusedWindowChangedNotification);
    AXObserverRemoveNotification(observer, sendingApp, kAXTitleChangedNotification);
    CFRelease(observer);
    CFRelease(sendingApp);
    return;
  }
  CFRunLoopAddSource ([[NSRunLoop currentRunLoop] getCFRunLoop], AXObserverGetRunLoopSource(observer), kCFRunLoopDefaultMode);
  [pidToObserver setObject:[NSValue valueWithPointer:observer] forKey:[NSNumber numberWithInteger:[launchedApp processIdentifier]]];
  CFRelease(sendingApp);
  [self trackWindowsOfApp:launchedApp];
  [self bringAppToFront:launchedApp];
  NSString *eventName = prettyifyEventName([notification name]);
  [[JSController getInstance] runCallbacks:eventName
                                   payload:[[JSApplicationWrapper alloc] initWithRunningApplication:launchedApp screenWrapper:[[ScreenWrapper alloc] init]]];
}

- (void)applicationKilled:(id)notification {
  SlateLogger(@"Killed: %@", [notification name]);
  NSRunningApplication *app = [[notification userInfo] objectForKey:NSWorkspaceApplicationKey];
  [apps removeObject:app];
  // An app that restarts itself can already have a new instance under this name.
  if ([[appNameToApp objectForKey:[app localizedName]] isEqual:app]) [appNameToApp removeObjectForKey:[app localizedName]];
  NSNumber *appPID = [NSNumber numberWithInteger:[app processIdentifier]];
  NSValue *observerValue = [pidToObserver objectForKey:appPID];
  if (observerValue) {
    AXObserverRef observer = [observerValue pointerValue];
    AXUIElementRef appRef = AXUIElementCreateApplication([app processIdentifier]);
    AXObserverRemoveNotification(observer, appRef, kAXWindowCreatedNotification);
    AXObserverRemoveNotification(observer, appRef, kAXFocusedWindowChangedNotification);
    AXObserverRemoveNotification(observer, appRef, kAXTitleChangedNotification);
    CFRunLoopRemoveSource([[NSRunLoop currentRunLoop] getCFRunLoop], AXObserverGetRunLoopSource(observer), kCFRunLoopDefaultMode);
    CFRelease(appRef);
    CFRelease(observer);
  }
  [pidToObserver removeObjectForKey:appPID];
  for (TrackedWindow *window in [trackedWindows copy]) {
    if ([[window app] isEqual:app]) [self stopTracking:window];
  }
  [self bringAppToFront:[self currentApplication]];
  NSString *eventName = prettyifyEventName([notification name]);
  [[JSController getInstance] runCallbacks:eventName
                                   payload:[[JSApplicationWrapper alloc] initWithRunningApplication:app screenWrapper:[[ScreenWrapper alloc] init]]];
}

- (void)bringAppToFront:(NSRunningApplication *)app {
  if (![RunningApplications isAppSelectable:app]) return;
  [apps removeObject:app];
  [apps insertObject:app atIndex:0];
  if ([app localizedName] != nil) [appNameToApp setObject:app forKey:[app localizedName]];
#ifdef DEBUG
  SlateLogger(@"  New App Order:");
  for (NSRunningApplication *app in apps) {
    SlateLogger(@"    %@", [app localizedName]);
  }
#endif
}

- (NSUInteger)countByEnumeratingWithState:(NSFastEnumerationState *)state objects:(__unsafe_unretained id *)stackbuf count:(NSUInteger)len {
  return [apps countByEnumeratingWithState:state objects:stackbuf count:len];
}

@end
