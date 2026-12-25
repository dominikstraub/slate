//
//  UpdateChecker.m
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

#import "UpdateChecker.h"
#import "SlateLogger.h"

NSString *const LATEST_RELEASE_URL = @"https://github.com/dominikstraub/slate/releases/latest";

static NSString *const LAST_CHECK = @"lastUpdateCheck";
static NSString *const LATEST_VERSION = @"latestVersion";
static const NSTimeInterval CHECK_INTERVAL = 24 * 60 * 60;
static const NSTimeInterval RETRY_INTERVAL = 60 * 60;

static NSArray<NSString *> *versionNumbers(NSString *version) {
  if (version == nil || [version rangeOfString:@"^[0-9]+(\\.[0-9]+)*$" options:NSRegularExpressionSearch].location == NSNotFound) return nil;
  return [version componentsSeparatedByString:@"."];
}

@implementation UpdateChecker {
  NSUserDefaults *defaults;
  BOOL checking;
}

// GitHub redirects the latest release to its tag page. Reading the version from there avoids the
// API, whose hourly limit is shared by everyone behind the same IP address.
+ (NSString *)versionFromReleaseURL:(NSURL *)url {
  NSString *page = [url absoluteString];
  if (page == nil) return nil;
  NSRegularExpression *regex = [NSRegularExpression regularExpressionWithPattern:@"^https://github\\.com/[^/]+/[^/]+/releases/tag/v([0-9]+\\.[0-9]+\\.[0-9]+)$" options:0 error:NULL];
  NSTextCheckingResult *match = [regex firstMatchInString:page options:0 range:NSMakeRange(0, [page length])];
  return match == nil ? nil : [page substringWithRange:[match rangeAtIndex:1]];
}

// NSNumericSearch would order 1.4 before 1.4.0.
+ (BOOL)isVersion:(NSString *)version newerThan:(NSString *)other {
  NSArray<NSString *> *a = versionNumbers(version);
  NSArray<NSString *> *b = versionNumbers(other);
  if (a == nil || b == nil) return NO;
  for (NSUInteger i = 0; i < MAX([a count], [b count]); i++) {
    NSInteger left = i < [a count] ? [a[i] integerValue] : 0;
    NSInteger right = i < [b count] ? [b[i] integerValue] : 0;
    if (left != right) return left > right;
  }
  return NO;
}

// Reads the file because NSBundle caches the values from launch. Homebrew empties the bundle for a
// moment during an upgrade, so a missing file doesn't count as replaced.
+ (BOOL)isBuild:(NSString *)build replacedInBundle:(NSURL *)bundleURL {
  NSDictionary *info = [NSDictionary dictionaryWithContentsOfURL:[bundleURL URLByAppendingPathComponent:@"Contents/Info.plist"] error:NULL];
  NSString *buildOnDisk = info[@"CFBundleVersion"];
  return buildOnDisk != nil && ![buildOnDisk isEqualToString:build];
}

- (instancetype)initWithDefaults:(NSUserDefaults *)theDefaults {
  self = [super init];
  if (self) defaults = theDefaults;
  return self;
}

- (void)start {
  [self checkIfDue];
  // Also repeats failed checks.
  NSTimer *timer = [NSTimer scheduledTimerWithTimeInterval:RETRY_INTERVAL
                                                   repeats:YES
                                                     block:^(NSTimer *_) {
                                                       [self checkIfDue];
                                                     }];
  [timer setTolerance:RETRY_INTERVAL / 10];
}

- (void)checkIfDue {
  if ([self isCheckDue]) [self check];
}

- (BOOL)isCheckDue {
  NSDate *lastCheck = [defaults objectForKey:LAST_CHECK];
  if (![lastCheck isKindOfClass:[NSDate class]]) return YES;
  return fabs([lastCheck timeIntervalSinceNow]) >= CHECK_INTERVAL;
}

- (void)check {
  if (checking) return;
  checking = YES;

  NSURLSessionConfiguration *config = [NSURLSessionConfiguration ephemeralSessionConfiguration];
  [config setWaitsForConnectivity:YES];  // at login the network may not be up yet
  [config setTimeoutIntervalForResource:RETRY_INTERVAL];
  // The defaults would reveal the build number, macOS version and language.
  [config setHTTPAdditionalHeaders:@{@"User-Agent" : @"Slate", @"Accept-Language" : @"en"}];
  NSURLSession *session = [NSURLSession sessionWithConfiguration:config];

  NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:LATEST_RELEASE_URL]];
  [request setHTTPMethod:@"HEAD"];
  NSURLSessionDataTask *task = [session dataTaskWithRequest:request
                                          completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
                                            NSURL *url = [(NSHTTPURLResponse *)response statusCode] == 200 ? [response URL] : nil;
                                            if (url == nil) SlateLogger(@"Update check failed: %@ %@", response, error);
                                            dispatch_async(dispatch_get_main_queue(), ^{
                                              self->checking = NO;
                                              [self recordReleaseURL:url];
                                            });
                                          }];
  [task resume];
  [session finishTasksAndInvalidate];
}

- (void)recordReleaseURL:(NSURL *)url {
  if (url == nil) return;
  [defaults setObject:[NSDate date] forKey:LAST_CHECK];
  NSString *version = [UpdateChecker versionFromReleaseURL:url];
  if (version != nil) [defaults setObject:version forKey:LATEST_VERSION];
}

- (NSString *)updateForVersion:(NSString *)installedVersion {
  NSString *latest = [defaults stringForKey:LATEST_VERSION];
  return [UpdateChecker isVersion:latest newerThan:installedVersion] ? latest : nil;
}

@end
