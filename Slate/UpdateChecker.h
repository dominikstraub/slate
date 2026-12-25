//
//  UpdateChecker.h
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

#import <Foundation/Foundation.h>

extern NSString *const LATEST_RELEASE_URL;

// Looks up the latest release on GitHub. It never downloads or installs anything.
// Use it on the main thread only.
@interface UpdateChecker : NSObject

+ (NSString *)versionFromReleaseURL:(NSURL *)url;
+ (BOOL)isVersion:(NSString *)version newerThan:(NSString *)other;
+ (BOOL)isBuild:(NSString *)build replacedInBundle:(NSURL *)bundleURL;

- (instancetype)initWithDefaults:(NSUserDefaults *)defaults;
- (void)start;
- (void)check;
- (void)recordReleaseURL:(NSURL *)url;
- (BOOL)isCheckDue;
- (NSString *)updateForVersion:(NSString *)installedVersion;

@end
