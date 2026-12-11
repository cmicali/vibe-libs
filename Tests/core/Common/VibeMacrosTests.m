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

// The placeholders of the newest line in this process's log that holds the
// marker. Read in-process, a line's composed message shows private values as
// they were, so the test reads how each value was marked.
static NSArray<NSString *> *VibeTestPlaceholders(NSString *marker, NSString **message) {
    OSLogStore *store = [OSLogStore storeWithScope:OSLogStoreCurrentProcessIdentifier error:NULL];
    OSLogEnumerator *entries = [store entriesEnumeratorAndReturnError:NULL];
    OSLogEntryLog *found = nil;
    for (OSLogEntry *entry in entries) {
        if ([entry isKindOfClass:OSLogEntryLog.class] && [entry.composedMessage containsString:marker]) {
            found = (OSLogEntryLog *)entry;
        }
    }
    *message = found.composedMessage;
    NSMutableArray<NSString *> *placeholders = [NSMutableArray array];
    for (OSLogMessageComponent *component in found.components) {
        if (component.placeholder.length > 0) [placeholders addObject:component.placeholder];
    }
    return placeholders;
}

// The message is public, and its subject, a made-up file name, is private.
- (void)testASubjectIsLoggedPrivate {
    NSString *marker = [NSUUID UUID].UUIDString;
    LogWarnFor(@"Made Up Song.flac", @"Subject check %@ in %.1fs", marker, 0.5);
    NSString *message = nil;
    NSArray<NSString *> *placeholders = VibeTestPlaceholders(marker, &message);
    NSString *prefix = [NSString stringWithFormat:@"Subject check %@ in 0.5s: ", marker];
    XCTAssertTrue([message hasPrefix:prefix], @"%@", message);
    XCTAssertEqual(placeholders.count, 2u, @"%@", placeholders);
    XCTAssertTrue([placeholders.firstObject containsString:@"public"], @"%@", placeholders);
    XCTAssertTrue([placeholders.lastObject containsString:@"private"], @"%@", placeholders);
}

// An error's domain and code are public, and the subject and the error's text
// are private.
- (void)testAnErrorsTextIsLoggedPrivate {
    NSString *marker = [NSUUID UUID].UUIDString;
    NSError *error = [NSError errorWithDomain:@"MadeUpDomain"
                                         code:7
                                     userInfo:@{NSLocalizedDescriptionKey : @"/Made/Up/Folder"}];
    LogErrorForError(@"Made Up Title", error, @"Error check %@", marker);
    NSString *message = nil;
    NSArray<NSString *> *placeholders = VibeTestPlaceholders(marker, &message);
    NSString *prefix = [NSString stringWithFormat:@"Error check %@, MadeUpDomain 7: ", marker];
    XCTAssertTrue([message hasPrefix:prefix], @"%@", message);
    XCTAssertEqual(placeholders.count, 5u, @"%@", placeholders);
    for (NSUInteger i = 0; i < placeholders.count; i++) {
        XCTAssertTrue([placeholders[i] containsString:i < 3 ? @"public" : @"private"], @"%@", placeholders);
    }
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
