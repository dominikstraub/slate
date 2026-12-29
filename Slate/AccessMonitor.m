//
//  AccessMonitor.m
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

#import "AccessMonitor.h"
#import "SlateLogger.h"
#include <notify.h>

// Seconds.
static const NSTimeInterval FALLBACK_INTERVAL = 5;  // the notification is undocumented and may not cover every change
static const NSTimeInterval SETTLE_DELAY = 0.25;
static const NSTimeInterval CONFIRM_DELAY = 1.1;

@implementation AccessMonitor {
  __weak id<AccessMonitorDelegate> delegate;
  NSTimer *fallbackTimer;
  int notifyToken;
  AccessibilityAccess lowerAccess;
  NSTimeInterval lowerSince;  // 0 if the last check didn't find a lower level
  NSCountedSet<NSString *> *failures;
}

@synthesize access;

+ (AccessProblem)problemWithAccess:(AccessibilityAccess)access appReplaced:(BOOL)replaced appRefused:(BOOL)refused {
  if (replaced) return AccessProblemAppReplaced;
  if (access == AccessibilityAccessNone) return AccessProblemNoAccess;
  return refused ? AccessProblemAppRefused : AccessProblemNone;
}

- (instancetype)initWithAccess:(AccessibilityAccess)theAccess delegate:(id<AccessMonitorDelegate>)theDelegate {
  self = [super init];
  if (self) {
    access = theAccess;
    delegate = theDelegate;
    notifyToken = NOTIFY_TOKEN_INVALID;
    failures = [NSCountedSet set];
  }
  return self;
}

- (void)dealloc {
  [self stop];
}

- (void)startWithNotification:(const char *)name {
  __weak AccessMonitor *weakSelf = self;
  // Only starts timers: an alert that is opened or closed inside a main-queue block would stop the
  // queue or let an exception escape into it.
  notify_register_dispatch(name, &notifyToken, dispatch_get_main_queue(), ^(int token) {
    [weakSelf checkAfter:0 notified:YES];
    [weakSelf checkAfter:SETTLE_DELAY notified:YES];
  });
  fallbackTimer = [self timerAfter:FALLBACK_INTERVAL repeats:YES notified:NO];
  [fallbackTimer setTolerance:1];
}

- (void)stop {
  if (notifyToken != NOTIFY_TOKEN_INVALID) notify_cancel(notifyToken);
  notifyToken = NOTIFY_TOKEN_INVALID;
  [fallbackTimer invalidate];
  fallbackTimer = nil;
}

- (void)checkSoon {
  [self checkAfter:0 notified:NO];
}

- (void)checkAfter:(NSTimeInterval)delay notified:(BOOL)notified {
  [self timerAfter:delay repeats:NO notified:notified];
}

- (NSTimer *)timerAfter:(NSTimeInterval)delay repeats:(BOOL)repeats notified:(BOOL)notified {
  __weak AccessMonitor *weakSelf = self;
  NSTimer *timer = [NSTimer timerWithTimeInterval:delay
                                          repeats:repeats
                                            block:^(NSTimer *_) {
                                              [weakSelf checkNotified:notified];
                                            }];
  // The common modes include those of an open alert or menu.
  [[NSRunLoop mainRunLoop] addTimer:timer forMode:NSRunLoopCommonModes];
  return timer;
}

- (void)checkNotified:(BOOL)notified {
  [AccessibilityWrapper forgetTrustedApps];
  [self handleAccess:[AccessibilityWrapper accessWithPrompt:NO] atTime:[[NSProcessInfo processInfo] systemUptime] notified:notified];
}

- (void)handleAccess:(AccessibilityAccess)newAccess atTime:(NSTimeInterval)time notified:(BOOL)notified {
  [delegate accessWasChecked:newAccess notified:notified];
  if (newAccess >= access) {
    lowerSince = 0;
    if (newAccess > access && [delegate accessWasExtended:newAccess]) access = newAccess;
    return;
  }
  // macOS can briefly deny access that exists, for example after login, so a lower level needs a second check.
  if (lowerSince == 0 || newAccess != lowerAccess) {
    lowerAccess = newAccess;
    lowerSince = time;
    [self checkAfter:CONFIRM_DELAY notified:NO];
  } else if (time - lowerSince >= 1) {
    SlateLogger(@"Accessibility access was reduced from %ld to %ld", (long)access, (long)newAccess);
    access = newAccess;
    lowerSince = 0;
  }
}

- (BOOL)shouldAlertForProblem:(AccessProblem)problem inApp:(NSString *)bundleId {
  if (problem == AccessProblemNone) return NO;
  BOOL isAppSpecific = problem == AccessProblemAppRefused;
  NSString *key = [NSString stringWithFormat:@"%ld %@", (long)problem, isAppSpecific ? bundleId : @""];
  [failures addObject:key];
  // The first refusal can make macOS show a dialog of its own.
  return [failures countForObject:key] == (isAppSpecific ? 2 : 1);
}

@end
