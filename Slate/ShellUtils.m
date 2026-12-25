//
//  ShellUtils.m
//  Slate
//
//  Created by Jigish Patel on 10/17/12.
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

#import "ShellUtils.h"
#import "Constants.h"
#import "SlateLogger.h"
#import "StringTokenizer.h"

@interface ShellUtils ()
+ (NSString *)resolveLaunchPath:(NSString *)command;
+ (dispatch_semaphore_t)launch:(NSTask *)task error:(NSError **)error;
@end

@implementation ShellUtils

+ (BOOL)commandExists:(NSString *)command {
  if (command == nil || [EMPTY isEqualToString:command]) return NO;
  @try {
    NSTask *task = [[NSTask alloc] init];
    [task setLaunchPath:@"/usr/bin/command"];

    NSArray *arguments = [NSArray arrayWithObjects:@"-v", command, nil];
    [task setArguments:arguments];

    NSPipe *pipe = [NSPipe pipe];
    [task setStandardOutput:pipe];
    [task setStandardInput:[NSFileHandle fileHandleWithNullDevice]]; // null stdin: a child that reads stdin gets EOF instead of hanging

    NSFileHandle *file = [pipe fileHandleForReading];

    NSError *err = nil;
    if (![task launchAndReturnError:&err]) return NO;

    NSData *data = [file readDataToEndOfFile];

    NSString *string = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    if ([string isEqualToString:EMPTY]) {
      return NO;
    }
    return YES;
  } @catch (id ex) {
    return NO;
  }
}

// Resolve a command to an absolute launch path NSTask can use. Tilde/absolute
// paths are expanded and returned as-is; a bare name is resolved via `command -v`
// (PATH lookup) when that yields an absolute path. Shell builtins/functions have
// no executable file and are returned unchanged (they require a /bin/sh -c wrapper).
+ (NSString *)resolveLaunchPath:(NSString *)command {
  if (command == nil) return command;
  NSString *expanded = [command stringByExpandingTildeInPath];
  if ([expanded hasPrefix:@"/"]) return expanded;
  @try {
    NSTask *task = [[NSTask alloc] init];
    [task setLaunchPath:@"/usr/bin/command"];
    [task setArguments:[NSArray arrayWithObjects:@"-v", command, nil]];
    NSPipe *pipe = [NSPipe pipe];
    [task setStandardOutput:pipe];
    [task setStandardInput:[NSFileHandle fileHandleWithNullDevice]]; // null stdin: a child that reads stdin gets EOF instead of hanging
    NSError *err = nil;
    if (![task launchAndReturnError:&err]) return expanded;
    NSData *data = [[pipe fileHandleForReading] readDataToEndOfFile];
    NSString *resolved = [[[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if ([resolved hasPrefix:@"/"]) return resolved;
    return expanded; // builtin / function / not found: leave as-is
  } @catch (id ex) {
    return expanded;
  }
}

// Launches the task. The returned semaphore is signalled when it exits. Unlike -waitUntilExit, waiting
// for it doesn't run the run loop: an event could change the app list that a layout is iterating over.
+ (dispatch_semaphore_t)launch:(NSTask *)task error:(NSError **)error {
  dispatch_semaphore_t exited = dispatch_semaphore_create(0);
  [task setTerminationHandler:^(NSTask *finishedTask) {
    dispatch_semaphore_signal(exited);
  }];
  NSError *launchError = nil;
  if (![task launchAndReturnError:&launchError]) {
    NSLog(@"Could not run '%@': %@", [task launchPath], [launchError localizedDescription]);
    if (error != NULL) *error = launchError;
    return nil;
  }
  return exited;
}

+ (NSTask *)run:(NSString *)command args:(NSArray *)args wait:(BOOL)wait path:(NSString *)path error:(NSError **)error {
  NSTask *task = [[NSTask alloc] init];
  [task setLaunchPath:[ShellUtils resolveLaunchPath:command]];
  [task setArguments:args];
  if (path != nil) [task setCurrentDirectoryPath:[path stringByExpandingTildeInPath]];

  // Nobody reads the output. With a pipe, a chatty command would block once it is full, and
  // reading it to the end would also wait for background children that inherited it.
  [task setStandardOutput:[NSFileHandle fileHandleWithNullDevice]];
  [task setStandardError:[NSFileHandle fileHandleWithNullDevice]];
  [task setStandardInput:[NSFileHandle fileHandleWithNullDevice]]; // null stdin: a child that reads stdin gets EOF instead of hanging

  dispatch_semaphore_t exited = [ShellUtils launch:task error:error];
  if (exited == nil) return nil;
  if (wait) dispatch_semaphore_wait(exited, DISPATCH_TIME_FOREVER);
  return task;
}

+ (NSString *)run:(NSString *)commandAndArgs wait:(BOOL)wait path:(NSString *)path {
  NSMutableArray *commandAndArgsTokens = [NSMutableArray array];
  [StringTokenizer tokenize:commandAndArgs into:commandAndArgsTokens quoteChars:[NSCharacterSet characterSetWithCharactersInString:@"'\""]];
  if ([commandAndArgsTokens count] < 1) {
    SlateLogger(@"ERROR: Invalid Shell Parameter '%@'", commandAndArgs);
    @throw([NSException exceptionWithName:@"Invalid Shell Parameter" reason:[NSString stringWithFormat:@"Invalid Shell Parameter '%@'.", commandAndArgs] userInfo:nil]);
  }
  NSString *command = [commandAndArgsTokens objectAtIndex:0];
  NSMutableArray *args = [NSMutableArray array];
  for (NSInteger i = 1; i < [commandAndArgsTokens count]; i++) {
    [args addObject:[commandAndArgsTokens objectAtIndex:i]];
  }
  NSTask *task;
  task = [[NSTask alloc] init];
  [task setLaunchPath:[ShellUtils resolveLaunchPath:command]];
  [task setArguments:args];
  if (path != nil) [task setCurrentDirectoryPath:[path stringByExpandingTildeInPath]];

  NSPipe *pipe = wait ? [NSPipe pipe] : nil;  // without wait, nobody reads the output (see above)
  [task setStandardOutput:wait ? pipe : [NSFileHandle fileHandleWithNullDevice]];
  [task setStandardError:wait ? pipe : [NSFileHandle fileHandleWithNullDevice]];
  [task setStandardInput:[NSFileHandle fileHandleWithNullDevice]]; // null stdin: a child that reads stdin gets EOF instead of hanging

  dispatch_semaphore_t exited = [ShellUtils launch:task error:NULL];
  if (exited == nil || !wait) return nil;
  NSData *data = [[pipe fileHandleForReading] readDataToEndOfFile];  // drain BEFORE waiting to avoid a full-pipe deadlock
  dispatch_semaphore_wait(exited, DISPATCH_TIME_FOREVER);
  NSString *res = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
  return res;
}

@end
