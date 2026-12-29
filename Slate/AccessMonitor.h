//
//  AccessMonitor.h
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

#import "AccessibilityWrapper.h"
#import <Foundation/Foundation.h>

// Why a hotkey can fail although it is set up correctly.
typedef NS_ENUM(NSInteger, AccessProblem) {
  AccessProblemNone,
  AccessProblemAppReplaced,  // macOS refuses the running process, because its app on disk is another build
  AccessProblemNoAccess,
  AccessProblemAppRefused,
};

@protocol AccessMonitorDelegate <NSObject>
// Called on every check, before a lower level is confirmed. `notified` is YES if macOS reported a change to
// the permission of any app, which can also be a change that leaves the level the same.
- (void)accessWasChecked:(AccessibilityAccess)access notified:(BOOL)notified;
// Return NO if the new level can't be used yet. The next check then reports it again.
- (BOOL)accessWasExtended:(AccessibilityAccess)access;
@end

// Notices when the user changes the Accessibility permission. Use it on the main thread only.
@interface AccessMonitor : NSObject

@property(readonly) AccessibilityAccess access;

+ (AccessProblem)problemWithAccess:(AccessibilityAccess)access appReplaced:(BOOL)replaced appRefused:(BOOL)refused;

- (instancetype)initWithAccess:(AccessibilityAccess)access delegate:(id<AccessMonitorDelegate>)delegate;
- (void)startWithNotification:(const char *)name;
- (void)stop;
- (void)checkSoon;
- (void)handleAccess:(AccessibilityAccess)newAccess atTime:(NSTimeInterval)time notified:(BOOL)notified;
// YES if this failure of a hotkey should show an alert instead of only a beep.
- (BOOL)shouldAlertForProblem:(AccessProblem)problem inApp:(NSString *)bundleId;

@end
