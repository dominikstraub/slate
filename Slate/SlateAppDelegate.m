//
//  SlateAppDelegate.m
//  Slate
//
//  Created by Jigish Patel on 5/18/11.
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

#import "Constants.h"
#import "SlateAppDelegate.h"
#import "SlateConfig.h"
#import "JSController.h"
#import "Binding.h"
#import "HintOperation.h"
#import "SlateLogger.h"
#import "SnapshotList.h"
#import "SnapshotOperation.h"
#import "ActivateSnapshotOperation.h"
#import "DeleteSnapshotOperation.h"
#import "SwitchOperation.h"
#import "RunningApplications.h"
#import "GridOperation.h"
#import "UpdateChecker.h"
#import <ServiceManagement/ServiceManagement.h>

@implementation SlateAppDelegate

@synthesize currentHintOperation, currentGridOperation, currentSwitchBinding, menuSnapshotOperation;
@synthesize menuActivateSnapshotOperation, cmdTabBinding, cmdShiftTabBinding, modalHotKeyRefs, modalIdToKey;
@synthesize currentModalKey, currentModalHotKeyRefs, undoSnapshotOperation, undoDeleteSnapshotOperation, hasUndoOperation;

static NSObject *timerLock = nil;
static NSObject *keyUpLock = nil;
static NSTimer *currentTimer = nil;
static EventHotKeyID currentHotKey;
static SlateAppDelegate *selfRef = nil;
static EventHandlerRef modifiersEvent;
// CMD+Tab event taps, managed by updateEventTaps:. Before macOS 27.3, an active tap that outlives the permission
// blocks all keyboard and mouse input, because macOS still sends it every event but drops what it returns.
static CFMachPortRef keyDownEventTap = NULL;
static CFMachPortRef keyUpEventTap = NULL;
static BOOL tapBindingIsRunning = NO;
static NSString *const SUPPRESS_LIMITED_ACCESS_ALERT = @"suppressLimitedAccessAlert";
static NSString *const SUPPRESS_REFUSED_APP_ALERT = @"suppressRefusedAppAlert";

- (IBAction)updateLaunchState {
  if ([launchOnLoginItem state] == NSControlStateValueOn) {
    // currently on
    [self deleteFromLoginItems];
    [self setLaunchOnLoginItemStatus];
  } else {
    // currently off
    [self addToLoginItems];
    [self setLaunchOnLoginItemStatus];
  }
}

- (IBAction)relaunch {
  NSString *appPath = [[NSBundle mainBundle] bundlePath];
  NSTask *task = [[NSTask alloc] init];
  [task setExecutableURL:[NSURL fileURLWithPath:@"/usr/bin/open"]];
  [task setArguments:@[@"-n", @"-a", appPath]];
  [task launchAndReturnError:nil];
  [NSApp terminate:self];
}

- (IBAction)openReleasePage {
  [[NSWorkspace sharedWorkspace] openURL:[NSURL URLWithString:LATEST_RELEASE_URL]];
}

- (IBAction)currentWindowInfo {
  [windowInfoController showWindow:windowInfo];
  [windowInfo makeKeyAndOrderFront:NSApp];
  [windowInfo setLevel:(NSScreenSaverWindowLevel - 1)];
}

- (IBAction)configurationHelper {
  NSString *configFile = [@"~/.slate" stringByExpandingTildeInPath];
  [configHelperTextView setFont:[NSFont fontWithName:@"Menlo" size:11]];
  [configHelperTextView setString:[NSString stringWithContentsOfFile:[configFile stringByExpandingTildeInPath] encoding:NSUTF8StringEncoding error:nil]];
  [configHelperController showWindow:configHelper];
  [configHelper makeKeyAndOrderFront:NSApp];
  [configHelper setLevel:(NSScreenSaverWindowLevel - 1)];
}

- (void)loadConfig {
  [self setHasUndoOperation:NO];
  [[SlateConfig getInstance] load];
  [self hideMenuBarIconIfNecessary];
}

- (void)registerHotKeys {
  SlateLogger(@"Registering HotKeys...");
  EventTypeSpec eventType;
  EventTypeSpec eventReleasedType;
  eventType.eventClass = kEventClassKeyboard;
  eventType.eventKind = kEventHotKeyPressed;
  eventReleasedType.eventClass = kEventClassKeyboard;
  eventReleasedType.eventKind = kEventHotKeyReleased;

  InstallEventHandler(GetEventMonitorTarget(), &OnHotKeyEvent, 1, &eventType, (__bridge void *)self, NULL);
  InstallEventHandler(GetEventMonitorTarget(), &OnHotKeyReleasedEvent, 1, &eventReleasedType, (__bridge void *)self, NULL);

  NSMutableArray *bindings = [[SlateConfig getInstance] bindings];

  for (NSInteger i = 0; i < [bindings count]; i++) {
    Binding *binding = [bindings objectAtIndex:i];
    SlateLogger(@"REGISTERING KEY: %u, MODIFIERS: %u", [binding keyCode], [binding modifiers]);
    if ([binding keyCode] == 48 && [binding modifiers] == cmdKey) {
      cmdTabBinding = i;
      SlateLogger(@"Found CMD+Tab binding!");
    } else if ([binding keyCode] == 48 && [binding modifiers] == (cmdKey + shiftKey)) {
      cmdShiftTabBinding = i;
      SlateLogger(@"Found CMD+Shift+Tab binding!");
    }
    EventHotKeyID myHotKeyID;
    EventHotKeyRef myHotKeyRef;
    myHotKeyID.signature = *[[NSString stringWithFormat:@"hotkey%li",i] cStringUsingEncoding:NSASCIIStringEncoding];
    myHotKeyID.id = (UInt32)i;
    if (RegisterEventHotKey([binding keyCode], [binding modifiers], myHotKeyID, GetEventMonitorTarget(), 0, &myHotKeyRef) != noErr)
      SlateLogger(@"WARNING: could not register hotkey (keyCode %u, modifiers %u) — it may collide with an existing global hotkey", (unsigned)[binding keyCode], (unsigned)[binding modifiers]);
    [binding setHotKeyRef:myHotKeyRef];
  }

  NSArray *modalKeys = [[[SlateConfig getInstance] modalBindings] allKeys];
  NSInteger i = MODAL_BEGIN_ID;
  for (NSString *modalHashKey in modalKeys) {
    SlateLogger(@"REGISTERING MODAL KEY: %@", modalHashKey);
    NSArray *modalKeyArr = [Binding modalHashKeyToKeyAndModifiers:modalHashKey];
    if (modalKeyArr == nil) continue;
    EventHotKeyID myHotKeyID;
    EventHotKeyRef myHotKeyRef;
    myHotKeyID.signature = *[[NSString stringWithFormat:@"hotkey%li",i] cStringUsingEncoding:NSASCIIStringEncoding];
    myHotKeyID.id = (UInt32)i;
    if (RegisterEventHotKey([[modalKeyArr objectAtIndex:0] unsignedIntValue], [[modalKeyArr objectAtIndex:1] unsignedIntValue], myHotKeyID, GetEventMonitorTarget(), 0, &myHotKeyRef) != noErr)
      SlateLogger(@"WARNING: could not register modal hotkey '%@'", modalHashKey);
    [[self modalHotKeyRefs] setObject:[NSValue valueWithPointer:myHotKeyRef] forKey:modalHashKey];
    [[self modalIdToKey] setObject:modalHashKey forKey:[NSNumber numberWithInteger:i]];
    i++;
  }
  SlateLogger(@"HotKeys registered.");
}

- (void)createSnapshotOperations {
  SnapshotOperation *undoSnapOp = [SnapshotOperation operationFromString:[NSString stringWithFormat:@"snapshot %@ save-to-disk;stack", UNDO_SNAPSHOT]];
  [undoSnapOp setStackSize:[[SlateConfig getInstance] getIntegerConfig:UNDO_MAX_STACK_SIZE]];
  [self setUndoSnapshotOperation:undoSnapOp];
  [self setUndoDeleteSnapshotOperation:[DeleteSnapshotOperation operationFromString:[NSString stringWithFormat:@"delete-snapshot %@ all", UNDO_SNAPSHOT]]];
  [self setMenuSnapshotOperation:[SnapshotOperation operationFromString:[NSString stringWithFormat:@"snapshot %@ save-to-disk", MENU_SNAPSHOT]]];
  [self setMenuActivateSnapshotOperation:[ActivateSnapshotOperation operationFromString:[NSString stringWithFormat:@"activate-snapshot %@", MENU_SNAPSHOT]]];
  [[self undoDeleteSnapshotOperation] doOperation];
}

- (IBAction)takeSnapshot {
  [menuSnapshotOperation doOperation];
}

- (IBAction)activateSnapshot {
  [menuActivateSnapshotOperation doOperation];
}

- (IBAction)aboutWindow {
  [NSApp orderFrontStandardAboutPanel:self];
  NSArray *windows = [NSApp windows];
  for (NSWindow *window in windows) {
    [window setLevel:(NSScreenSaverWindowLevel - 1)];
  }
}

- (IBAction)hideMenuBarIcon {
  [[NSStatusBar systemStatusBar] removeStatusItem:statusItem];
}

- (void)hideMenuBarIconIfNecessary {
  BOOL menuBarIconHidden = [[SlateConfig getInstance] getBoolConfig:MENU_BAR_ICON_HIDDEN];
  if (menuBarIconHidden) [self hideMenuBarIcon];
}

- (OSStatus)timerActivateBinding:(NSTimer *)timer {
  return [self activateBinding:currentHotKey isRepeat:YES];
}

- (void)resetModalKey {
  // clear out bindings
  for (NSValue *hotKeyRef in [self currentModalHotKeyRefs]) {
    UnregisterEventHotKey([hotKeyRef pointerValue]);
  }
  // reset status image
  statusItem.button.image = [NSImage imageNamed:@"status"];
  currentModalKey = nil;
}

- (OSStatus)activateBinding:(EventHotKeyID)hkCom isRepeat:(BOOL)isRepeat {
  SlateLogger(@"ACTIVATING BINDING: %u", hkCom.id);
  // check if there is a currently open binding
  HintOperation *hintop = [self currentHintOperation];
  GridOperation *gridop = [self currentGridOperation];
  Binding *switchop = [self currentSwitchBinding];
  if (hintop != nil) {
    [hintop activateHintKey:hkCom.id];
    return noErr;
  }
  if (gridop != nil) {
    [gridop activateGridKey:hkCom.id];
    return noErr;
  }
  if (switchop != nil) {
    [(SwitchOperation *)[switchop op] activateSwitchKey:hkCom isRepeat:isRepeat];
    @synchronized(timerLock) {
      if (currentTimer != nil) {
        [currentTimer invalidate];
        currentTimer = nil;
      }
      // Setup timer to repeat operation
      currentHotKey = hkCom;
      currentTimer = [NSTimer scheduledTimerWithTimeInterval:[[SlateConfig getInstance] getDoubleConfig:(isRepeat ? SWITCH_SECONDS_BETWEEN_REPEAT : SWITCH_SECONDS_BEFORE_REPEAT)]
                                                      target:selfRef
                                                    selector:@selector(timerActivateBinding:)
                                                    userInfo:nil
                                                     repeats:NO];
    }
    return noErr;
  }

  // check modal stuffs
  NSNumber *hkId = [NSNumber numberWithInteger:hkCom.id];
  NSString *modalKey = [[self modalIdToKey] objectForKey:hkId];
  if (modalKey != nil) {
    if (currentModalKey != nil && [modalKey isEqualToString:currentModalKey]) {
      [self resetModalKey];
      return noErr;
    } else if (currentModalKey == nil) {
      SlateLogger(@"FOUND MODAL KEY BINDING, REGISTERING!");
      // register all these bindings
      [[self currentModalHotKeyRefs] removeAllObjects];
      NSArray *modalOperations = [[[SlateConfig getInstance] modalBindings] objectForKey:modalKey];
      NSInteger i = CURRENT_MODAL_BEGIN_ID;
      for (Binding *binding in modalOperations) {
        EventHotKeyID myHotKeyID;
        EventHotKeyRef myHotKeyRef;
        myHotKeyID.signature = *[[NSString stringWithFormat:@"hotkey%li",i] cStringUsingEncoding:NSASCIIStringEncoding];
        myHotKeyID.id = (UInt32)i;
        if (RegisterEventHotKey([binding keyCode], 0, myHotKeyID, GetEventMonitorTarget(), 0, &myHotKeyRef) != noErr)
          SlateLogger(@"WARNING: could not register modal binding hotkey (keyCode %u)", (unsigned)[binding keyCode]);
        [binding setHotKeyRef:myHotKeyRef];
        [[self currentModalHotKeyRefs] addObject:[NSValue valueWithPointer:myHotKeyRef]];
        i++;
      }
      if (![EMPTY isEqualToString:[[SlateConfig getInstance] getConfig:MODAL_ESCAPE_KEY]]) {
        EventHotKeyID myHotKeyID;
        EventHotKeyRef myHotKeyRef;
        myHotKeyID.signature = *[[NSString stringWithFormat:@"hotkey%li",MODAL_ESCAPE_ID] cStringUsingEncoding:NSASCIIStringEncoding];
        myHotKeyID.id = (UInt32)MODAL_ESCAPE_ID;
        NSArray *keyarr = [Binding getKeystrokeFromString:[[SlateConfig getInstance] getConfig:MODAL_ESCAPE_KEY]];
        if (RegisterEventHotKey([[keyarr objectAtIndex:0] unsignedIntValue], [[keyarr objectAtIndex:1] unsignedIntValue], myHotKeyID, GetEventMonitorTarget(), 0, &myHotKeyRef) != noErr)
          SlateLogger(@"WARNING: could not register modal escape hotkey");
        [[self currentModalHotKeyRefs] addObject:[NSValue valueWithPointer:myHotKeyRef]];
      }
      [self setCurrentModalKey:modalKey];
      // change status image
      statusItem.button.image = [NSImage imageNamed:@"statusActive"];
      return noErr;
    }
  }

  if (hkCom.id >= [[[SlateConfig getInstance] bindings] count]) {
    if (currentModalKey != nil) {
      if (hkCom.id == MODAL_ESCAPE_ID) {
        [self resetModalKey];
      } else {
        NSInteger potentialId = hkCom.id - CURRENT_MODAL_BEGIN_ID;
        if (potentialId >= 0 && potentialId < [[[[SlateConfig getInstance] modalBindings] objectForKey:currentModalKey] count]) {
          Binding *binding = [[[[SlateConfig getInstance] modalBindings] objectForKey:currentModalKey] objectAtIndex:potentialId];
          [binding doOperationAsRepeat:isRepeat];
          if (![binding toggle]) {
            // clear out bindings
            [self resetModalKey];
          }
        }
      }
    }
    return noErr;
  }

  Binding *binding = [[[SlateConfig getInstance] bindings] objectAtIndex:hkCom.id];
  if (binding) {
    SlateLogger(@"Running Operation %@", [[[SlateConfig getInstance] bindings] objectAtIndex:hkCom.id]);
    if ([[binding op] isKindOfClass:[SwitchOperation class]]) {
      // makes sure that if switch is called immediately after opening slate we don't run into issues
      NSArray *currentApps = [[RunningApplications getInstance] apps];
      if ([currentApps count] > 0) {
        [AccessibilityWrapper focusApp:[currentApps objectAtIndex:0]];
      }
      [self setCurrentSwitchBinding:binding];
      EventTypeSpec modifiersChangedType;
      modifiersChangedType.eventClass = kEventClassKeyboard;
      modifiersChangedType.eventKind = kEventRawKeyModifiersChanged;
      InstallEventHandler(GetEventMonitorTarget(), &OnModifiersChangedEvent, 1, &modifiersChangedType, (__bridge void *)self, &modifiersEvent);
    }
    BOOL mayRepeat = [binding doOperationAsRepeat:isRepeat];
    if (mayRepeat && !(cmdTabBinding >= 0 && [[[SlateConfig getInstance] bindings] objectAtIndex:cmdTabBinding] == binding) &&
        !(cmdShiftTabBinding >= 0 && [[[SlateConfig getInstance] bindings] objectAtIndex:cmdShiftTabBinding] == binding) &&
        ([binding repeat] || [[binding op] isKindOfClass:[SwitchOperation class]])) {
      @synchronized(timerLock) {
        if (currentTimer != nil) {
          [currentTimer invalidate];
          currentTimer = nil;
        }
        // Setup timer to repeat operation
        currentHotKey = hkCom;
        if (![[binding op] isKindOfClass:[SwitchOperation class]] || !keyUpSeen) {
          currentTimer = [NSTimer scheduledTimerWithTimeInterval:[[SlateConfig getInstance] getDoubleConfig:([[binding op] isKindOfClass:[SwitchOperation class]] ?
                                                                                                             (isRepeat ? SWITCH_SECONDS_BETWEEN_REPEAT : SWITCH_SECONDS_BEFORE_REPEAT) :
                                                                                                             (isRepeat ? SECONDS_BETWEEN_REPEAT : SECONDS_BEFORE_REPEAT))]
                                                          target:selfRef
                                                        selector:@selector(timerActivateBinding:)
                                                        userInfo:nil
                                                         repeats:NO];
        }
      }
    }
  }
  return noErr;
}

// Quartz Event Tap for reserved key bindings (CMD+Tab or CMD+Shift+Tab)
static const NSTimeInterval KEY_UP_BUFFER = -0.020;
static BOOL keyUpSeen = YES;
static NSDate *keyUpTime = nil;
static void activateTabBinding(SlateAppDelegate *del, CGEventFlags flags, BOOL isRepeat) {
  NSInteger hotkeyID = ((flags & kCGEventFlagMaskShift) == kCGEventFlagMaskShift) ? [del cmdShiftTabBinding] : [del cmdTabBinding];
  if (hotkeyID < 0) return;
  EventHotKeyID myHotKeyID;
  myHotKeyID.signature = *[[NSString stringWithFormat:@"hotkey%li", hotkeyID] cStringUsingEncoding:NSASCIIStringEncoding];
  myHotKeyID.id = (UInt32)hotkeyID;
  BOOL wasRunning = tapBindingIsRunning;  // CMD+Tab can be pressed again while an alert of the first one is open
  tapBindingIsRunning = YES;
  [del activateBinding:myHotKeyID isRepeat:isRepeat];
  tapBindingIsRunning = wasRunning;
}

CGEventRef EatAppSwitcherCallback(CGEventTapProxy proxy, CGEventType type,  CGEventRef event, void *refcon) {
  if (type == kCGEventTapDisabledByTimeout || type == kCGEventTapDisabledByUserInput) {
    [(__bridge SlateAppDelegate *)refcon eventTapWasDisabled:keyDownEventTap];
    return event;
  }
  @synchronized(keyUpLock) {
    CGEventFlags flags = CGEventGetFlags(event);
    int64_t keyCode = CGEventGetIntegerValueField(event, kCGKeyboardEventKeycode);
    SlateLogger(@"KEY DOWN - FLAGS: %llu, KEYCODE: %lld", (uint64_t)flags, keyCode);
    // 48 is tab key code
    if (keyCode == 48 &&
        ((flags & kCGEventFlagMaskCommand) == kCGEventFlagMaskCommand) &&
        ((flags & kCGEventFlagMaskAlternate) != kCGEventFlagMaskAlternate) &&
        ((flags & kCGEventFlagMaskControl) != kCGEventFlagMaskControl) &&
        ((flags & kCGEventFlagMaskAlphaShift) != kCGEventFlagMaskAlphaShift) &&
        ((flags & kCGEventFlagMaskHelp) != kCGEventFlagMaskHelp) &&
        ((flags & kCGEventFlagMaskNumericPad) != kCGEventFlagMaskNumericPad) &&
        ((flags & kCGEventFlagMaskSecondaryFn) != kCGEventFlagMaskSecondaryFn)) {
      SlateLogger(@"  IS CMD+TAB");
      if (keyUpSeen) {
        SlateLogger(@"    KEY UP SEEN: %f", [keyUpTime timeIntervalSinceNow]);
        if (keyUpTime && [keyUpTime timeIntervalSinceNow] > KEY_UP_BUFFER) {
          return NULL;
        }
        @synchronized(timerLock) {
          if (currentTimer != nil) {
            [currentTimer invalidate];
            currentTimer = nil;
          }
        }
        keyUpSeen = NO;
        keyUpTime = nil;
        activateTabBinding((__bridge SlateAppDelegate *)refcon, flags, NO);
      } else {
        SlateLogger(@"    KEY UP NOT SEEN");
        @synchronized(timerLock) {
          if (currentTimer != nil) {
            [currentTimer invalidate];
            currentTimer = nil;
          }
        }
        activateTabBinding((__bridge SlateAppDelegate *)refcon, flags, YES);
      }
      return NULL;
    }
    return event;
  }
}

CGEventRef EatAppSwitcherResetCallback(CGEventTapProxy proxy, CGEventType type,  CGEventRef event, void *refcon) {
  if (type == kCGEventTapDisabledByTimeout || type == kCGEventTapDisabledByUserInput) {
    [(__bridge SlateAppDelegate *)refcon eventTapWasDisabled:keyUpEventTap];
    return event;
  }
  @synchronized(keyUpLock) {
    SlateLogger(@"KEY UP");
    @synchronized(timerLock) {
      if (currentTimer != nil) {
        [currentTimer invalidate];
        currentTimer = nil;
      }
    }
    keyUpSeen = YES;
    keyUpTime = [NSDate date];
    return event;
  }
}

OSStatus OnHotKeyEvent(EventHandlerCallRef nextHandler, EventRef theEvent, void *userData) {
  @synchronized(timerLock) {
    if (currentTimer != nil) {
      [currentTimer invalidate];
      currentTimer = nil;
    }
  }
  if (![(__bridge id)userData isKindOfClass:[SlateAppDelegate class]]) return noErr;
  EventHotKeyID hkCom;
  GetEventParameter(theEvent, kEventParamDirectObject, typeEventHotKeyID, NULL, sizeof(hkCom), NULL, &hkCom);
  return [(__bridge SlateAppDelegate *)userData activateBinding:hkCom isRepeat:NO];
}

OSStatus OnHotKeyReleasedEvent(EventHandlerCallRef nextHandler, EventRef theEvent, void *userData) {
  @synchronized(timerLock) {
    if (currentTimer != nil) {
      [currentTimer invalidate];
      currentTimer = nil;
    }
  }
  return noErr;
}

OSStatus OnModifiersChangedEvent(EventHandlerCallRef nextHandler, EventRef theEvent, void *userData) {
  SlateLogger(@"Modifiers changed");
  @synchronized(timerLock) {
    if (currentTimer != nil) {
      [currentTimer invalidate];
      currentTimer = nil;
    }
  }
  Binding *currSwitch = [(__bridge SlateAppDelegate *)userData currentSwitchBinding];
  UInt32 modifiers;
  GetEventParameter(theEvent, kEventParamKeyModifiers, typeUInt32, NULL, sizeof(modifiers), NULL, &modifiers);
  if (currSwitch != nil) {
    if ([(SwitchOperation *)[currSwitch op] modifiersChanged:[currSwitch modifiers] new:modifiers]) {
      [(__bridge SlateAppDelegate *)userData setCurrentSwitchBinding:nil];
      RemoveEventHandler(modifiersEvent);
      @synchronized(keyUpLock) { keyUpSeen = YES; } // keep keyUpSeen access under keyUpLock like the other sites
    }
  }
  return noErr;
}

- (void)applicationDidFinishLaunching:(NSNotification *)aNotification {
  [self startUpdateChecks];
  [self updateEventTaps:[AccessibilityWrapper accessWithPrompt:NO]];
}

static BOOL appWasReplaced(void) {
  NSBundle *bundle = [NSBundle mainBundle];
  return [UpdateChecker isBuild:[bundle objectForInfoDictionaryKey:@"CFBundleVersion"] replacedInBundle:[bundle bundleURL]];
}

- (BOOL)mayUseEventTaps:(AccessibilityAccess)access {
  if (cmdTabBinding < 0 && cmdShiftTabBinding < 0) return NO;
  // With access to chosen apps only, macOS creates the taps but sends them nothing.
  return access == AccessibilityAccessAllApps && !appWasReplaced() && [AccessibilityWrapper canFilterEvents];
}

static void installEventTap(CFMachPortRef *tap, CGEventType type, CGEventTapCallBack callback, void *refcon) {
  if (*tap != NULL) {
    if (!CGEventTapIsEnabled(*tap)) CGEventTapEnable(*tap, true);
    return;
  }
  *tap = CGEventTapCreate(kCGSessionEventTap, kCGHeadInsertEventTap, 0, CGEventMaskBit(type), callback, refcon);
  if (*tap == NULL) {
    SlateLogger(@"ERROR: Could not create CMD+Tab event tap for event type %u", type);
    return;
  }
  CFRunLoopSourceRef source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, *tap, 0);
  CFRunLoopAddSource(CFRunLoopGetMain(), source, kCFRunLoopCommonModes);
  CFRelease(source);  // the run loop retains the source
  CGEventTapEnable(*tap, true);
}

static void removeEventTap(CFMachPortRef *tap) {
  if (*tap == NULL) return;
  CGEventTapEnable(*tap, false);
  if (tapBindingIsRunning) return;  // still in its callback, for example because of an open alert; the next check removes it
  CFMachPortInvalidate(*tap);
  CFRelease(*tap);
  *tap = NULL;
}

- (void)updateEventTaps:(AccessibilityAccess)access {
  if ([self mayUseEventTaps:access]) {
    installEventTap(&keyDownEventTap, kCGEventKeyDown, EatAppSwitcherCallback, (__bridge void *)self);
    installEventTap(&keyUpEventTap, kCGEventKeyUp, EatAppSwitcherResetCallback, (__bridge void *)self);
    return;
  }
  if (keyDownEventTap == NULL && keyUpEventTap == NULL) return;
  SlateLogger(@"Removing the CMD+Tab event taps");
  // No hotkey fails because of this, CMD+Tab just opens the macOS switcher.
  if (appWasReplaced() && [accessMonitor shouldAlertForProblem:AccessProblemAppReplaced inApp:nil]) [self showAlertSoonForProblem:AccessProblemAppReplaced inApp:nil];
  removeEventTap(&keyDownEventTap);
  removeEventTap(&keyUpEventTap);
  // The key-up event that normally ends these won't arrive anymore.
  @synchronized(keyUpLock) {
    keyUpSeen = YES;
    keyUpTime = nil;
  }
  @synchronized(timerLock) {
    [currentTimer invalidate];
    currentTimer = nil;
  }
}

// macOS disables a tap if Slate is too slow, but also after the permission is gone.
- (void)eventTapWasDisabled:(CFMachPortRef)tap {
  if (tap != NULL && [self mayUseEventTaps:[AccessibilityWrapper accessWithPrompt:NO]]) {
    CGEventTapEnable(tap, true);
  } else {
    [accessMonitor checkSoon];
  }
}

- (void)startUpdateChecks {
  SlateConfig *config = [SlateConfig getInstance];
  // The menu is the only place that shows an update.
  if (![config getBoolConfig:CHECK_FOR_UPDATES] || [config getBoolConfig:MENU_BAR_ICON_HIDDEN]) return;
  updateChecker = [[UpdateChecker alloc] initWithDefaults:[NSUserDefaults standardUserDefaults]];
#ifndef DEBUG
  [updateChecker start];
#endif
}

- (void)setLaunchOnLoginItemStatus {
  if ([self isInLoginItems]) [launchOnLoginItem setState:NSControlStateValueOn];
  else [launchOnLoginItem setState:NSControlStateValueOff];
}

+ (NSString *)accessibilityPaneNameForVersion:(NSOperatingSystemVersion)version {
  if (version.majorVersion < 27) return @"Accessibility";
  if (version.majorVersion == 27 && version.minorVersion < 3) return @"Device Control and Data Access";
  return @"System & App Protection Override";
}

+ (NSString *)accessibilityPanePath {
  NSString *paneName = [SlateAppDelegate accessibilityPaneNameForVersion:[[NSProcessInfo processInfo] operatingSystemVersion]];
  return [NSString stringWithFormat:@"System Settings > Privacy & Security > %@", paneName];
}

- (void)openAccessibilityPane {
  [[NSWorkspace sharedWorkspace] openURL:[NSURL URLWithString:@"x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"]];
}

+ (NSAlert *)alertForAccessibilityAccess:(AccessibilityAccess)access {
  if (access == AccessibilityAccessAllApps) return nil;
  NSString *pane = [SlateAppDelegate accessibilityPanePath];
  NSAlert *alert = [SlateConfig warningAlertWithKeyEquivalents:@[ @"Open System Settings", @"Continue", @"Quit" ]];
  if (access == AccessibilityAccessChosenApps) {
    [alert setMessageText:@"Slate can only control the apps you chose."];
    [alert setInformativeText:[NSString stringWithFormat:@"Window hotkeys don't work in other apps, and CMD+Tab bindings don't work at all. Set the chosen apps to “Always” in %@.\n\nTo let Slate control all apps, remove it from that list and add it again with “Override System Protections”.", pane]];
    [alert setShowsSuppressionButton:YES];
    [[alert suppressionButton] setTitle:@"Don't show again"];
    return alert;
  }
  [alert setAlertStyle:NSAlertStyleCritical];
  [alert setMessageText:@"Slate needs your permission to manage windows."];
  NSString *purpose = @"Slate uses this to read the title, position and size of windows, and to move, resize and focus them.";
  NSString *steps = [NSString stringWithFormat:@"%@\n\nAllow Slate in %@.", purpose, pane];
  if (@available(macOS 27.3, *)) {
    steps = [NSString stringWithFormat:@"%@ macOS has no narrower permission for all apps, so its warning lists much more.\n\nIn %@:\n\n1. Click + and choose Slate under “Recently Requested”. If it isn't listed, or a file dialog opens instead, select Slate in your Applications folder.\n2. Click “Override System Protections”. “Choose Apps” also works, but with limits.\n3. Click OK on each item (scroll down if needed), then “Allow System & App Protection Override”.", purpose, pane];
  }
  [alert setInformativeText:[steps stringByAppendingString:@"\n\nSlate relaunches as soon as it has access."]];
  return alert;
}

+ (NSAlert *)alertForRefusedApp:(NSString *)appName {
  NSAlert *alert = [SlateConfig warningAlertWithKeyEquivalents:@[ @"Open System Settings", @"Cancel" ]];
  [alert setMessageText:[NSString stringWithFormat:@"Slate isn't allowed to control %@.", appName]];
  [alert setInformativeText:[NSString stringWithFormat:@"To use window hotkeys there, add %@ to the apps Slate can control in %@, and set it to “Always”.", appName, [SlateAppDelegate accessibilityPanePath]]];
  [alert setShowsSuppressionButton:YES];
  [[alert suppressionButton] setTitle:@"Don't show again"];
  return alert;
}

+ (NSAlert *)alertForReplacedApp {
  NSAlert *alert = [SlateConfig warningAlertWithKeyEquivalents:@[ @"Relaunch", @"Later" ]];
  [alert setMessageText:@"Slate was updated and has to relaunch."];
  [alert setInformativeText:@"Until then, macOS may not let it control apps that you open."];
  return alert;
}

// Returns NO if Slate is quitting or relaunching.
- (BOOL)presentAccessAlert:(AccessibilityAccess)access {
  NSAlert *alert = [SlateAppDelegate alertForAccessibilityAccess:access];
  if (alert == nil) return YES;
  openAccessAlert = alert;
  NSModalResponse response;
  do {
    response = [self runAlertInFront:alert];
    if (response == NSAlertFirstButtonReturn) [self openAccessibilityPane];
  } while (response == NSAlertFirstButtonReturn);  // the alert has the steps to follow in System Settings, so keep it open
  openAccessAlert = nil;

  if ([alert showsSuppressionButton]) {
    [[NSUserDefaults standardUserDefaults] setBool:([[alert suppressionButton] state] == NSControlStateValueOn) forKey:SUPPRESS_LIMITED_ACCESS_ALERT];
  }
  if (response == NSAlertSecondButtonReturn) return YES;
  if (response == NSAlertThirdButtonReturn) {
    SlateLogger(@"User selected quit");
    [NSApp terminate:nil];
  } else {
    SlateLogger(@"Accessibility access was extended, relaunching");
    [self relaunch];
  }
  return NO;
}

- (NSModalResponse)runAlertInFront:(NSAlert *)alert {
  // At login another app is usually active and -activate may be ignored, so raise the window too.
  [NSApp activate];
  [[alert window] setLevel:NSModalPanelWindowLevel];
  return [alert runModal];
}

// Returns NO if startup must not go on, because Slate is quitting or relaunching.
- (BOOL)checkAccessibilityAccess {
  AccessibilityAccess access = [AccessibilityWrapper accessWithPrompt:YES];
  SlateLogger(@"Accessibility access: %ld", (long)access);
  accessMonitor = [[AccessMonitor alloc] initWithAccess:access delegate:self];
  [accessMonitor startWithNotification:"com.apple.tcc.access.changed"];
  if (access == AccessibilityAccessChosenApps && [[NSUserDefaults standardUserDefaults] boolForKey:SUPPRESS_LIMITED_ACCESS_ALERT]) return YES;
  // The alert already explains why hotkeys fail.
  if (access == AccessibilityAccessNone) [accessMonitor shouldAlertForProblem:AccessProblemNoAccess inApp:nil];
  return [self presentAccessAlert:access];
}

- (void)accessWasChecked:(AccessibilityAccess)access notified:(BOOL)notified {
  [self updateEventTaps:access];
  // With access to all apps, Slate is about to relaunch anyway. Creating RunningApplications before the config has
  // loaded would lose windowMoved and windowResized.
  if (notified && startupIsDone && access == AccessibilityAccessChosenApps) [[RunningApplications getInstance] updateRefusedApps];
}

- (BOOL)accessWasExtended:(AccessibilityAccess)access {
  NSWindow *modalWindow = [NSApp modalWindow];
  if (modalWindow == nil) {
    [self relaunch];
    return YES;
  }
  if (modalWindow != [openAccessAlert window]) return NO;
  [NSApp abortModal];  // makes presentAccessAlert: relaunch
  return YES;
}

// Returns NO if the permission isn't the reason. Only a key press gets a beep or alert, not a key that is held.
- (BOOL)explainFailedHotkey:(BOOL)isRepeat {
  NSRunningApplication *app = [RunningApplications focusedApp];
  AccessProblem problem = [AccessMonitor problemWithAccess:[AccessibilityWrapper accessWithPrompt:NO]
                                               appReplaced:appWasReplaced()
                                                appRefused:[AccessibilityWrapper isAppRefused:app]];
  if (problem == AccessProblemNone) return NO;
  // Then the failure has another reason, for example `focus` with an app that isn't running.
  if (problem != AccessProblemNoAccess && ![AccessibilityWrapper focusedWindowWasRefused]) return NO;
  if (isRepeat) return YES;
  NSLog(@"A hotkey failed in '%@' because of Slate's permission (problem %ld)", [app localizedName], (long)problem);
  NSBeep();
  BOOL showAlert = [accessMonitor shouldAlertForProblem:problem inApp:[app bundleIdentifier]];
  if (problem == AccessProblemAppRefused && [[NSUserDefaults standardUserDefaults] boolForKey:SUPPRESS_REFUSED_APP_ALERT]) showAlert = NO;
  if (!showAlert) {
    if (problem == AccessProblemAppRefused) [AccessibilityWrapper askForAccessToApp:app];
    return YES;
  }
  [self showAlertSoonForProblem:problem inApp:[app localizedName]];
  return YES;
}

// The caller can be a hotkey handler or a check during another alert, which would only return after this alert is closed.
- (void)showAlertSoonForProblem:(AccessProblem)problem inApp:(NSString *)appName {
  __weak SlateAppDelegate *weakSelf = self;
  [NSTimer scheduledTimerWithTimeInterval:0
                                  repeats:NO
                                    block:^(NSTimer *timer) {
                                      [weakSelf showAlertForProblem:problem inApp:appName];
                                    }];
}

- (void)showAlertForProblem:(AccessProblem)problem inApp:(NSString *)appName {
  if (problem == AccessProblemNoAccess) {
    [self presentAccessAlert:AccessibilityAccessNone];
  } else if (problem == AccessProblemAppReplaced) {
    if ([self runAlertInFront:[SlateAppDelegate alertForReplacedApp]] == NSAlertFirstButtonReturn) [self relaunch];
  } else if (problem == AccessProblemAppRefused) {
    NSAlert *alert = [SlateAppDelegate alertForRefusedApp:appName];
    if ([self runAlertInFront:alert] == NSAlertFirstButtonReturn) [self openAccessibilityPane];
    if ([[alert suppressionButton] state] == NSControlStateValueOn) [[NSUserDefaults standardUserDefaults] setBool:YES forKey:SUPPRESS_REFUSED_APP_ALERT];
  }
}

- (void)awakeFromNib {
  cmdTabBinding = -1;
  cmdShiftTabBinding = -1;
  currentHintOperation = nil;
  currentGridOperation = nil;

  [self setModalHotKeyRefs:[NSMutableDictionary dictionary]];
  [self setModalIdToKey:[NSMutableDictionary dictionary]];
  [self setCurrentModalHotKeyRefs:[NSMutableArray array]];

  windowInfoController = [[NSWindowController alloc] initWithWindow:windowInfo];
  configHelperController = [[NSWindowController alloc] initWithWindow:configHelper];
  
  activateSnapshotItem = [statusMenu insertItemWithTitle:@"Activate Snapshot" action:@selector(activateSnapshot) keyEquivalent:@"" atIndex:0];
  [activateSnapshotItem setTarget:self];
  
  NSMenuItem *takeSnapshotItem = [statusMenu insertItemWithTitle:@"Take Snapshot" action:@selector(takeSnapshot) keyEquivalent:@"" atIndex:0];
  [takeSnapshotItem setTarget:self];
  
  [statusMenu insertItem:[NSMenuItem separatorItem] atIndex:0];
  
  NSMenuItem *windowInfoItem = [statusMenu insertItemWithTitle:@"Current Window Info" action:@selector(currentWindowInfo) keyEquivalent:@"" atIndex:0];
  [windowInfoItem setTarget:self];
  
  [statusMenu insertItem:[NSMenuItem separatorItem] atIndex:0];
  
  launchOnLoginItem = [statusMenu insertItemWithTitle:@"Launch Slate on Login" action:@selector(updateLaunchState) keyEquivalent:@"" atIndex:0];
  [self setLaunchOnLoginItemStatus];
  [launchOnLoginItem setTarget:self];
  
  NSMenuItem *loadConfigItem = [statusMenu insertItemWithTitle:@"Relaunch and Load Config" action:@selector(relaunch) keyEquivalent:@"" atIndex:0];
  [loadConfigItem setTarget:self];
  
  NSMenuItem *hideItem = [statusMenu insertItemWithTitle:@"Hide Menu Bar Icon" action:@selector(hideMenuBarIcon) keyEquivalent:@"" atIndex:0];
  [hideItem setTarget:self];
  
  NSMenuItem *aboutItem = [statusMenu insertItemWithTitle:@"About Slate" action:@selector(aboutWindow) keyEquivalent:@"" atIndex:0];
  [aboutItem setTarget:self];

  updateSeparator = [NSMenuItem separatorItem];
  [updateSeparator setHidden:YES];
  [statusMenu insertItem:updateSeparator atIndex:0];
  updateItem = [statusMenu insertItemWithTitle:@"" action:NULL keyEquivalent:@"" atIndex:0];
  [updateItem setTarget:self];
  [updateItem setHidden:YES];
  accessItem = [statusMenu insertItemWithTitle:@"" action:@selector(openAccessibilityPane) keyEquivalent:@"" atIndex:0];
  [accessItem setTarget:self];
  [accessItem setHidden:YES];
  [statusMenu setDelegate:self];

  //NSMenuItem *configInfoItem = [statusMenu insertItemWithTitle:@"Configuration Helper" action:@selector(configurationHelper) keyEquivalent:@"" atIndex:2];
  //[configInfoItem setTarget:self];

  statusItem = [[NSStatusBar systemStatusBar] statusItemWithLength: NSVariableStatusItemLength];
  [statusItem setMenu:statusMenu];
  statusItem.button.image = [NSImage imageNamed:@"status"];

  // Initialize the locks once, on the main thread, before any tap/timer can run.
  // Entering @synchronized on these while they are still nil would be a no-op, so
  // create them directly rather than pretend to lock.
  currentTimer = nil;
  timerLock = [[NSObject alloc] init];
  keyUpLock = [[NSObject alloc] init];

  if (![self checkAccessibilityAccess]) return;

  // Read Config
  [self loadConfig];

  // Register Hot Keys
  [self registerHotKeys];

  [self createSnapshotOperations];

  // Setup App list
  NSArray *rapps = [[RunningApplications getInstance] apps];
  if ([rapps count] > 0) [AccessibilityWrapper focusMainWindow:[rapps objectAtIndex:0]];

  selfRef = self;
  startupIsDone = YES;
}

+ (NSString *)updateItemTitleForReplacedBundle:(BOOL)replaced update:(NSString *)version {
  if (replaced) return @"Relaunch to Finish Update";
  return version == nil ? nil : [NSString stringWithFormat:@"Update Available: %@…", version];
}

+ (NSString *)accessItemTitleForAccess:(AccessibilityAccess)access refusedApp:(NSString *)appName {
  if (access == AccessibilityAccessAllApps) return nil;
  if (access == AccessibilityAccessNone) return @"Slate Has No Access to Windows…";
  return appName == nil ? @"Can Only Control Chosen Apps…" : [NSString stringWithFormat:@"Not Allowed to Control %@…", appName];
}

- (void)menuNeedsUpdate:(NSMenu *)menu {
  // After Homebrew replaced the bundle, macOS may refuse this process access to newly launched apps.
  BOOL replaced = appWasReplaced();
  NSString *update = [updateChecker updateForVersion:[[NSBundle mainBundle] objectForInfoDictionaryKey:@"CFBundleShortVersionString"]];
  [self showItem:updateItem withTitle:[SlateAppDelegate updateItemTitleForReplacedBundle:replaced update:update]];
  [updateItem setAction:replaced ? @selector(relaunch) : @selector(openReleasePage)];

  AccessibilityAccess access = [AccessibilityWrapper accessWithPrompt:NO];
  NSRunningApplication *app = [RunningApplications focusedApp];
  NSString *refusedApp = [AccessibilityWrapper isAppRefused:app] ? [app localizedName] : nil;
  NSString *accessTitle = [SlateAppDelegate accessItemTitleForAccess:access refusedApp:refusedApp];
  // Someone who turned off the warning limited Slate on purpose.
  BOOL isDeliberate = access == AccessibilityAccessChosenApps && [[NSUserDefaults standardUserDefaults] boolForKey:SUPPRESS_LIMITED_ACCESS_ALERT];
  if (isDeliberate && refusedApp == nil) accessTitle = nil;
  [self showItem:accessItem withTitle:accessTitle];
  [updateSeparator setHidden:[updateItem isHidden] && [accessItem isHidden]];
}

- (void)showItem:(NSMenuItem *)item withTitle:(NSString *)title {
  [item setHidden:title == nil];
  if (title != nil) [item setTitle:title];
}

- (BOOL)validateMenuItem:(NSMenuItem *)menuItem {
  if (menuItem == activateSnapshotItem) {
    SnapshotList *menuSnapshots = [[[SlateConfig getInstance] snapshots] objectForKey:MENU_SNAPSHOT];
    if (menuSnapshots == nil || [[menuSnapshots snapshots] count] <= 0) {
      return NO;
    }
  }
  return YES;
}

- (BOOL)isInLoginItems {
  return [SMAppService mainAppService].status == SMAppServiceStatusEnabled;
}

- (void)addToLoginItems {
  NSError *error = nil;
  if (![[SMAppService mainAppService] registerAndReturnError:&error]) {
    SlateLogger(@"Failed to add login item: %@", error);
  }
}

- (void)deleteFromLoginItems {
  NSError *error = nil;
  if (![[SMAppService mainAppService] unregisterAndReturnError:&error]) {
    SlateLogger(@"Failed to remove login item: %@", error);
  }
}

@end
