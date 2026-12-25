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
// CMD+Tab event taps. Kept at file scope (not locals) so the tap callbacks can
// re-enable their own tap after macOS disables it on a timeout. Owned for the
// app lifetime; intentionally never released.
static CFMachPortRef keyDownEventTap = NULL;
static CFMachPortRef keyUpEventTap = NULL;
static NSString *const SUPPRESS_LIMITED_ACCESS_ALERT = @"suppressLimitedAccessAlert";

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
          [binding doOperation];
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
    [binding doOperation];
    if (!(cmdTabBinding >= 0 && [[[SlateConfig getInstance] bindings] objectAtIndex:cmdTabBinding] == binding) &&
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
CGEventRef EatAppSwitcherCallback(CGEventTapProxy proxy, CGEventType type,  CGEventRef event, void *refcon) {
  if (type == kCGEventTapDisabledByTimeout || type == kCGEventTapDisabledByUserInput) {
    // macOS disabled the tap (our synchronous work exceeded the tap timeout).
    // Re-enable it so CMD+Tab interception keeps working instead of silently
    // dying until the user relaunches.
    if (keyDownEventTap != NULL) CGEventTapEnable(keyDownEventTap, true);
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
        SlateAppDelegate *del = (__bridge SlateAppDelegate *)refcon;
        EventHotKeyID myHotKeyID;
        NSInteger hotkeyID = ((flags & kCGEventFlagMaskShift) == kCGEventFlagMaskShift) ? [del cmdShiftTabBinding] : [del cmdTabBinding];
        if (hotkeyID < 0) return NULL;
        myHotKeyID.signature = *[[NSString stringWithFormat:@"hotkey%li",hotkeyID] cStringUsingEncoding:NSASCIIStringEncoding];
        myHotKeyID.id = (UInt32)hotkeyID;
        [del activateBinding:myHotKeyID isRepeat:NO];
      } else {
        SlateLogger(@"    KEY UP NOT SEEN");
        @synchronized(timerLock) {
          if (currentTimer != nil) {
            [currentTimer invalidate];
            currentTimer = nil;
          }
        }
        SlateAppDelegate *del = (__bridge SlateAppDelegate *)refcon;
        EventHotKeyID myHotKeyID;
        NSInteger hotkeyID = ((flags & kCGEventFlagMaskShift) == kCGEventFlagMaskShift) ? [del cmdShiftTabBinding] : [del cmdTabBinding];
        if (hotkeyID < 0) return NULL;
        myHotKeyID.signature = *[[NSString stringWithFormat:@"hotkey%li",hotkeyID] cStringUsingEncoding:NSASCIIStringEncoding];
        myHotKeyID.id = (UInt32)hotkeyID;
        [del activateBinding:myHotKeyID isRepeat:YES];
      }
      return NULL;
    }
    return event;
  }
}

CGEventRef EatAppSwitcherResetCallback(CGEventTapProxy proxy, CGEventType type,  CGEventRef event, void *refcon) {
  if (type == kCGEventTapDisabledByTimeout || type == kCGEventTapDisabledByUserInput) {
    if (keyUpEventTap != NULL) CGEventTapEnable(keyUpEventTap, true);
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

  if (cmdTabBinding >= 0 || cmdShiftTabBinding >= 0) {
    keyDownEventTap = CGEventTapCreate(kCGSessionEventTap, kCGHeadInsertEventTap, 0, CGEventMaskBit(kCGEventKeyDown), EatAppSwitcherCallback, (__bridge void *)self);
    if (keyDownEventTap != NULL) {
      CFRunLoopSourceRef keyDownRunLoopSource = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, keyDownEventTap, 0);
      CFRunLoopAddSource(CFRunLoopGetCurrent(), keyDownRunLoopSource, kCFRunLoopCommonModes);
      CFRelease(keyDownRunLoopSource); // the run loop retains the source
      CGEventTapEnable(keyDownEventTap, true);
    } else {
      SlateLogger(@"ERROR: Could not create CMD+Tab key-down event tap (is Accessibility trusted?)");
    }

    keyUpEventTap = CGEventTapCreate(kCGSessionEventTap, kCGHeadInsertEventTap, 0, CGEventMaskBit(kCGEventKeyUp), EatAppSwitcherResetCallback, (__bridge void *)self);
    if (keyUpEventTap != NULL) {
      CFRunLoopSourceRef keyUpRunLoopSource = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, keyUpEventTap, 0);
      CFRunLoopAddSource(CFRunLoopGetCurrent(), keyUpRunLoopSource, kCFRunLoopCommonModes);
      CFRelease(keyUpRunLoopSource); // the run loop retains the source
      CGEventTapEnable(keyUpEventTap, true);
    } else {
      SlateLogger(@"ERROR: Could not create CMD+Tab key-up event tap (is Accessibility trusted?)");
    }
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

+ (NSAlert *)alertForAccessibilityAccess:(AccessibilityAccess)access {
  if (access == AccessibilityAccessAllApps) return nil;
  NSString *paneName = [SlateAppDelegate accessibilityPaneNameForVersion:[[NSProcessInfo processInfo] operatingSystemVersion]];
  NSString *pane = [NSString stringWithFormat:@"System Settings > Privacy & Security > %@", paneName];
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
  NSString *steps = [NSString stringWithFormat:@"Allow Slate in %@.", pane];
  if (@available(macOS 27.3, *)) {
    steps = [NSString stringWithFormat:@"In %@:\n\n1. Click + and choose Slate under “Recently Requested”. If it isn't listed, or a file dialog opens instead, select Slate in your Applications folder.\n2. Click “Override System Protections”.\n3. Click OK on each item, then “Allow System & App Protection Override”.", pane];
  }
  [alert setInformativeText:[steps stringByAppendingString:@"\n\nSlate relaunches as soon as it has access."]];
  return alert;
}

// Returns NO if startup must not go on, because Slate is quitting or relaunching.
- (BOOL)checkAccessibilityAccess {
  AccessibilityAccess access = [AccessibilityWrapper accessWithPrompt:YES];
  SlateLogger(@"Accessibility access: %ld", (long)access);
  NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
  if (access == AccessibilityAccessChosenApps && [defaults boolForKey:SUPPRESS_LIMITED_ACCESS_ALERT]) return YES;
  NSAlert *alert = [SlateAppDelegate alertForAccessibilityAccess:access];
  if (alert == nil) return YES;

  __block BOOL alertIsOpen = YES;
  NSTimer *accessTimer = [NSTimer timerWithTimeInterval:1
                                                repeats:YES
                                                  block:^(NSTimer *timer) {
                                                    if ([AccessibilityWrapper accessWithPrompt:NO] <= access) return;
                                                    if (alertIsOpen) {
                                                      [NSApp abortModal];
                                                    } else if ([NSApp modalWindow] == nil) {
                                                      [timer invalidate];
                                                      [self relaunch];
                                                    }
                                                  }];
  [[NSRunLoop currentRunLoop] addTimer:accessTimer forMode:NSRunLoopCommonModes];  // includes the alert's modal mode

  NSModalResponse response;
  do {
    // At login another app is usually active and -activate may be ignored, so raise the window too.
    [NSApp activate];
    [[alert window] setLevel:NSModalPanelWindowLevel];
    response = [alert runModal];
    if (response == NSAlertFirstButtonReturn) {
      [[NSWorkspace sharedWorkspace] openURL:[NSURL URLWithString:@"x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"]];
    }
  } while (response == NSAlertFirstButtonReturn);  // the alert has the steps to follow in System Settings, so keep it open
  alertIsOpen = NO;

  if ([alert showsSuppressionButton]) {
    [defaults setBool:([[alert suppressionButton] state] == NSControlStateValueOn) forKey:SUPPRESS_LIMITED_ACCESS_ALERT];
  }
  if (response == NSAlertSecondButtonReturn) return YES;  // the timer stays, to relaunch if access arrives later
  [accessTimer invalidate];
  if (response == NSAlertThirdButtonReturn) {
    SlateLogger(@"User selected quit");
    [NSApp terminate:nil];
  } else {
    SlateLogger(@"Accessibility access was extended, relaunching");
    [self relaunch];
  }
  return NO;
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
}

+ (NSString *)updateItemTitleForReplacedBundle:(BOOL)replaced update:(NSString *)version {
  if (replaced) return @"Relaunch to Finish Update";
  return version == nil ? nil : [NSString stringWithFormat:@"Update Available: %@…", version];
}

- (void)menuNeedsUpdate:(NSMenu *)menu {
  NSBundle *bundle = [NSBundle mainBundle];
  // After Homebrew replaced the bundle, macOS may refuse this process access to newly launched apps.
  BOOL replaced = [UpdateChecker isBuild:[bundle objectForInfoDictionaryKey:@"CFBundleVersion"] replacedInBundle:[bundle bundleURL]];
  NSString *update = [updateChecker updateForVersion:[bundle objectForInfoDictionaryKey:@"CFBundleShortVersionString"]];
  NSString *title = [SlateAppDelegate updateItemTitleForReplacedBundle:replaced update:update];
  [updateItem setHidden:title == nil];
  [updateSeparator setHidden:title == nil];
  if (title == nil) return;
  [updateItem setTitle:title];
  [updateItem setAction:replaced ? @selector(relaunch) : @selector(openReleasePage)];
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
