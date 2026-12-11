//
//  VibeMacrosTests.m
//
//  The realtime brackets compile a checked function and leave it callable.
//  A message's subject is logged private.
//

#import <OSLog/OSLog.h>
#import <XCTest/XCTest.h>

#import "VibeMacros.h"

int VibeCommonProbeAdd(int a, int b);

@interface VibeMacrosTests : XCTestCase
@end

@implementation VibeMacrosTests

- (void)testCheckedFunctionRuns {
    XCTAssertEqual(VibeCommonProbeAdd(2, 3), 5);
}

// The message reads in the log, and its subject, a made-up file name, doesn't.
- (void)testASubjectIsLoggedPrivate {
    NSString *marker = [NSUUID UUID].UUIDString;
    NSDate *since = [NSDate dateWithTimeIntervalSinceNow:-1];
    LogWarnFor(@"Made Up Song.flac", @"Subject check %@ in %.1fs", marker, 0.5);
    NSError *error = nil;
    OSLogStore *store = [OSLogStore storeWithScope:OSLogStoreCurrentProcessIdentifier error:&error];
    XCTAssertNotNil(store, @"%@", error);
    OSLogEnumerator *entries = [store entriesEnumeratorWithOptions:0
                                                          position:[store positionWithDate:since]
                                                         predicate:nil
                                                             error:&error];
    XCTAssertNotNil(entries, @"%@", error);
    NSString *found = nil;
    for (OSLogEntry *entry in entries) {
        if ([entry.composedMessage containsString:marker]) found = entry.composedMessage;
    }
    XCTAssertNotNil(found);
    XCTAssertTrue([found hasPrefix:[NSString stringWithFormat:@"Subject check %@ in 0.5s: ", marker]], @"%@", found);
    XCTAssertFalse([found containsString:@"Made Up Song"], @"%@", found);
}

// A subject is formatted only when the level is taken, as a message is.
- (void)testASubjectIsFormattedOnlyWhenLogged {
    __block NSUInteger asked = 0;
    NSString * (^subject)(void) = ^{
        asked++;
        return @"Made Up Title";
    };
    VibeLogForAt(OS_LOG_TYPE_DEBUG, subject(), @"Never kept");
    XCTAssertEqual(asked, VibeLogWants(OS_LOG_TYPE_DEBUG) ? 1u : 0u);
}

@end
