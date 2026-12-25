//
//  TestUpdateChecker.m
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

#import "TestUpdateChecker.h"
#import "SlateAppDelegate.h"
#import "UpdateChecker.h"

static NSString *const SUITE = @"com.slate.SlateTests.updateChecker";

@implementation TestUpdateChecker {
  NSUserDefaults *defaults;
  UpdateChecker *checker;
}

- (void)setUp {
  defaults = [[NSUserDefaults alloc] initWithSuiteName:SUITE];
  [defaults removePersistentDomainForName:SUITE];
  checker = [[UpdateChecker alloc] initWithDefaults:defaults];
}

- (void)tearDown {
  [defaults removePersistentDomainForName:SUITE];
}

- (void)testVersionFromReleaseURL {
  NSString * (^version)(NSString *) = ^(NSString *url) {
    return [UpdateChecker versionFromReleaseURL:[NSURL URLWithString:url]];
  };
  XCTAssertEqualObjects(version(@"https://github.com/dominikstraub/slate/releases/tag/v1.5.0"), @"1.5.0");
  XCTAssertEqualObjects(version(@"https://github.com/someone/renamed/releases/tag/v10.20.30"), @"10.20.30");
  XCTAssertNil(version(LATEST_RELEASE_URL));
  XCTAssertNil(version(@"https://github.com/dominikstraub/slate/releases"), @"GitHub shows this page if there is no release");
  XCTAssertNil(version(@"https://github.com/dominikstraub/slate/releases/tag/v1.5"));
  XCTAssertNil(version(@"https://github.com/dominikstraub/slate/releases/tag/v1.5.0-beta1"));
  XCTAssertNil(version(@"https://example.com/dominikstraub/slate/releases/tag/v1.5.0"));
  XCTAssertNil(version(@"http://github.com/dominikstraub/slate/releases/tag/v1.5.0"));
  XCTAssertNil([UpdateChecker versionFromReleaseURL:nil]);
}

- (void)testIsVersionNewerThan {
  XCTAssertTrue([UpdateChecker isVersion:@"1.5.0" newerThan:@"1.4"]);
  XCTAssertTrue([UpdateChecker isVersion:@"1.10.0" newerThan:@"1.9.0"]);
  XCTAssertTrue([UpdateChecker isVersion:@"2.0.0" newerThan:@"1.99.99"]);
  XCTAssertTrue([UpdateChecker isVersion:@"1.4.1" newerThan:@"1.4"]);
  XCTAssertFalse([UpdateChecker isVersion:@"1.4.0" newerThan:@"1.4"], @"a missing part counts as 0");
  XCTAssertFalse([UpdateChecker isVersion:@"1.4" newerThan:@"1.4.0"]);
  XCTAssertFalse([UpdateChecker isVersion:@"1.4.0" newerThan:@"1.5.0"]);
  XCTAssertFalse([UpdateChecker isVersion:@"v1.6.0" newerThan:@"1.5.0"]);
  XCTAssertFalse([UpdateChecker isVersion:@"" newerThan:@"1.5.0"]);
  XCTAssertFalse([UpdateChecker isVersion:nil newerThan:@"1.5.0"]);
  XCTAssertFalse([UpdateChecker isVersion:@"1.6.0" newerThan:nil]);
}

- (void)testFailedCheckKeepsTheKnownUpdate {
  XCTAssertTrue([checker isCheckDue]);
  XCTAssertNil([checker updateForVersion:@"1.5.0"]);

  [checker recordReleaseURL:nil];
  XCTAssertTrue([checker isCheckDue], @"a failed check must be repeated");

  [checker recordReleaseURL:[NSURL URLWithString:@"https://github.com/dominikstraub/slate/releases/tag/v1.6.0"]];
  XCTAssertFalse([checker isCheckDue]);
  XCTAssertEqualObjects([checker updateForVersion:@"1.5.0"], @"1.6.0");
  XCTAssertNil([checker updateForVersion:@"1.6.0"], @"no hint after the update");

  [checker recordReleaseURL:nil];
  XCTAssertEqualObjects([checker updateForVersion:@"1.5.0"], @"1.6.0");
}

- (void)testUnknownTagWaitsForTheNextDay {
  [checker recordReleaseURL:[NSURL URLWithString:@"https://github.com/dominikstraub/slate/releases/tag/v1.6.0"]];
  [defaults removeObjectForKey:@"lastUpdateCheck"];
  [checker recordReleaseURL:[NSURL URLWithString:@"https://github.com/dominikstraub/slate/releases/tag/v1.7"]];
  XCTAssertFalse([checker isCheckDue], @"asking again every hour wouldn't change the answer");
  XCTAssertEqualObjects([checker updateForVersion:@"1.5.0"], @"1.6.0");
}

- (void)testCheckIsDueAfterADay {
  [defaults setObject:[NSDate dateWithTimeIntervalSinceNow:-23 * 60 * 60] forKey:@"lastUpdateCheck"];
  XCTAssertFalse([checker isCheckDue]);
  [defaults setObject:[NSDate dateWithTimeIntervalSinceNow:-25 * 60 * 60] forKey:@"lastUpdateCheck"];
  XCTAssertTrue([checker isCheckDue]);
  [defaults setObject:[NSDate dateWithTimeIntervalSinceNow:48 * 60 * 60] forKey:@"lastUpdateCheck"];
  XCTAssertTrue([checker isCheckDue], @"a date in the future, after a clock change, must not stop the checks");
}

- (void)testBundleReplacedOnDisk {
  NSFileManager *files = [NSFileManager defaultManager];
  NSURL *bundle = [[files temporaryDirectory] URLByAppendingPathComponent:[[NSUUID UUID] UUIDString]];
  NSURL *contents = [bundle URLByAppendingPathComponent:@"Contents"];
  NSURL *plist = [contents URLByAppendingPathComponent:@"Info.plist"];
  XCTAssertFalse([UpdateChecker isBuild:@"5" replacedInBundle:bundle], @"a missing bundle is not a replaced one");

  XCTAssertTrue([files createDirectoryAtURL:contents withIntermediateDirectories:YES attributes:nil error:NULL]);
  XCTAssertTrue([@{@"CFBundleVersion" : @"5"} writeToURL:plist error:NULL]);
  XCTAssertFalse([UpdateChecker isBuild:@"5" replacedInBundle:bundle]);
  XCTAssertTrue([@{@"CFBundleVersion" : @"6"} writeToURL:plist error:NULL]);
  XCTAssertTrue([UpdateChecker isBuild:@"5" replacedInBundle:bundle]);
  XCTAssertTrue([[NSData data] writeToURL:plist atomically:YES]);
  XCTAssertFalse([UpdateChecker isBuild:@"5" replacedInBundle:bundle], @"an unreadable file must not ask for a relaunch");
  [files removeItemAtURL:bundle error:NULL];
}

- (void)testUpdateItemTitle {
  XCTAssertNil([SlateAppDelegate updateItemTitleForReplacedBundle:NO update:nil]);
  XCTAssertEqualObjects([SlateAppDelegate updateItemTitleForReplacedBundle:NO update:@"1.6.0"], @"Update Available: 1.6.0…");
  XCTAssertEqualObjects([SlateAppDelegate updateItemTitleForReplacedBundle:YES update:nil], @"Relaunch to Finish Update");
  XCTAssertEqualObjects([SlateAppDelegate updateItemTitleForReplacedBundle:YES update:@"1.6.0"], @"Relaunch to Finish Update", @"the update is already installed");
}

@end
