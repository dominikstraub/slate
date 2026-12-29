//
//  TestAccessMonitor.m
//  Slate
//
//  Created by Dominik Straub in 2026.
//  Copyright 2026 Dominik Straub. All rights reserved.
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

#import "TestAccessMonitor.h"
#import "AccessMonitor.h"
#include <notify.h>

static const char *const NOTIFICATION = "com.slate.SlateTests.accessChanged";

@interface TestAccessMonitor () <AccessMonitorDelegate>
@end

@implementation TestAccessMonitor {
  AccessMonitor *monitor;
  NSMutableArray<NSNumber *> *extensions;
  BOOL canUseNewAccess;
  void (^onNotifiedCheck)(void);
}

- (void)setUp {
  extensions = [NSMutableArray array];
  canUseNewAccess = YES;
  onNotifiedCheck = nil;
}

- (void)tearDown {
  [monitor stop];
}

- (void)accessWasChecked:(AccessibilityAccess)access notified:(BOOL)notified {
  if (notified && onNotifiedCheck) onNotifiedCheck();
}

- (BOOL)accessWasExtended:(AccessibilityAccess)access {
  [extensions addObject:@(access)];
  return canUseNewAccess;
}

- (void)testMoreAccessCountsAtOnce {
  monitor = [[AccessMonitor alloc] initWithAccess:AccessibilityAccessNone delegate:self];
  [monitor handleAccess:AccessibilityAccessChosenApps atTime:100 notified:NO];
  XCTAssertEqual([monitor access], AccessibilityAccessChosenApps);
  [monitor handleAccess:AccessibilityAccessAllApps atTime:100.1 notified:NO];
  XCTAssertEqual([monitor access], AccessibilityAccessAllApps);
  XCTAssertEqualObjects(extensions, (@[ @(AccessibilityAccessChosenApps), @(AccessibilityAccessAllApps) ]));
}

// For example while another alert is open.
- (void)testMoreAccessIsReportedAgainUntilItCanBeUsed {
  monitor = [[AccessMonitor alloc] initWithAccess:AccessibilityAccessNone delegate:self];
  canUseNewAccess = NO;
  [monitor handleAccess:AccessibilityAccessAllApps atTime:100 notified:NO];
  XCTAssertEqual([monitor access], AccessibilityAccessNone);
  canUseNewAccess = YES;
  [monitor handleAccess:AccessibilityAccessAllApps atTime:105 notified:NO];
  XCTAssertEqual([monitor access], AccessibilityAccessAllApps);
  XCTAssertEqual([extensions count], 2);
}

- (void)testLessAccessNeedsTwoChecks {
  monitor = [[AccessMonitor alloc] initWithAccess:AccessibilityAccessAllApps delegate:self];
  [monitor handleAccess:AccessibilityAccessNone atTime:100 notified:NO];
  [monitor handleAccess:AccessibilityAccessNone atTime:100.25 notified:NO];
  XCTAssertEqual([monitor access], AccessibilityAccessAllApps, @"the checks are too close together");
  [monitor handleAccess:AccessibilityAccessNone atTime:101.1 notified:NO];
  XCTAssertEqual([monitor access], AccessibilityAccessNone);
}

- (void)testBriefDenialIsIgnored {
  monitor = [[AccessMonitor alloc] initWithAccess:AccessibilityAccessAllApps delegate:self];
  [monitor handleAccess:AccessibilityAccessNone atTime:100 notified:NO];
  [monitor handleAccess:AccessibilityAccessAllApps atTime:100.5 notified:NO];
  [monitor handleAccess:AccessibilityAccessNone atTime:102 notified:NO];
  XCTAssertEqual([monitor access], AccessibilityAccessAllApps, @"the denials weren't in a row");
  XCTAssertEqual([extensions count], 0, @"Slate would relaunch");
}

- (void)testNotificationTriggersCheck {
  XCTestExpectation *checked = [self expectationWithDescription:@"checked"];
  [checked setAssertForOverFulfill:NO];
  onNotifiedCheck = ^{
    [checked fulfill];
  };
  monitor = [[AccessMonitor alloc] initWithAccess:[AccessibilityWrapper accessWithPrompt:NO] delegate:self];
  [monitor startWithNotification:NOTIFICATION];
  notify_post(NOTIFICATION);
  [self waitForExpectations:@[ checked ] timeout:3];
}

// Otherwise the event taps could block the mouse clicks that would close the alert.
- (void)testChecksGoOnWhileAnAlertIsOpen {
  __block NSString *mode = nil;
  onNotifiedCheck = ^{
    mode = [[NSRunLoop mainRunLoop] currentMode];
    [NSApp abortModal];
  };
  monitor = [[AccessMonitor alloc] initWithAccess:[AccessibilityWrapper accessWithPrompt:NO] delegate:self];
  [monitor startWithNotification:NOTIFICATION];
  // Ends the test if the check doesn't.
  NSTimer *timeout = [NSTimer timerWithTimeInterval:3
                                            repeats:NO
                                              block:^(NSTimer *timer) {
                                                [NSApp abortModal];
                                              }];
  [[NSRunLoop mainRunLoop] addTimer:timeout forMode:NSModalPanelRunLoopMode];
  NSWindow *window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 100, 100) styleMask:NSWindowStyleMaskTitled backing:NSBackingStoreBuffered defer:YES];
  [window setReleasedWhenClosed:NO];
  notify_post(NOTIFICATION);
  [NSApp runModalForWindow:window];
  [timeout invalidate];
  [window close];
  XCTAssertEqualObjects(mode, NSModalPanelRunLoopMode);
}

- (void)testProblemPriority {
  XCTAssertEqual([AccessMonitor problemWithAccess:AccessibilityAccessAllApps appReplaced:NO appRefused:NO], AccessProblemNone);
  XCTAssertEqual([AccessMonitor problemWithAccess:AccessibilityAccessChosenApps appReplaced:NO appRefused:NO], AccessProblemNone);
  XCTAssertEqual([AccessMonitor problemWithAccess:AccessibilityAccessChosenApps appReplaced:NO appRefused:YES], AccessProblemAppRefused);
  XCTAssertEqual([AccessMonitor problemWithAccess:AccessibilityAccessNone appReplaced:NO appRefused:NO], AccessProblemNoAccess);
  XCTAssertEqual([AccessMonitor problemWithAccess:AccessibilityAccessAllApps appReplaced:YES appRefused:NO], AccessProblemAppReplaced);
  XCTAssertEqual([AccessMonitor problemWithAccess:AccessibilityAccessNone appReplaced:YES appRefused:NO], AccessProblemAppReplaced, @"only a relaunch helps");
}

// macOS shows a dialog of its own for the first refusal if the app is set to "Ask First".
- (void)testRefusedAppAlertsOnSecondFailure {
  monitor = [[AccessMonitor alloc] initWithAccess:AccessibilityAccessChosenApps delegate:self];
  XCTAssertFalse([monitor shouldAlertForProblem:AccessProblemAppRefused inApp:@"com.example.a"]);
  XCTAssertFalse([monitor shouldAlertForProblem:AccessProblemAppRefused inApp:@"com.example.b"], @"counted per app");
  XCTAssertTrue([monitor shouldAlertForProblem:AccessProblemAppRefused inApp:@"com.example.a"]);
  XCTAssertFalse([monitor shouldAlertForProblem:AccessProblemAppRefused inApp:@"com.example.a"], @"only once per app");
}

- (void)testOtherProblemsAlertOnce {
  monitor = [[AccessMonitor alloc] initWithAccess:AccessibilityAccessNone delegate:self];
  XCTAssertFalse([monitor shouldAlertForProblem:AccessProblemNone inApp:@"com.example.a"]);
  XCTAssertTrue([monitor shouldAlertForProblem:AccessProblemNoAccess inApp:@"com.example.a"]);
  XCTAssertFalse([monitor shouldAlertForProblem:AccessProblemNoAccess inApp:@"com.example.b"], @"not per app");
  XCTAssertTrue([monitor shouldAlertForProblem:AccessProblemAppReplaced inApp:@"com.example.b"]);
}

@end
