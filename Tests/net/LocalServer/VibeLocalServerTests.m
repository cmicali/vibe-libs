#import <XCTest/XCTest.h>
#import "VibeLocalServer.h"

@interface VibeLocalServerTests : XCTestCase
@end

@implementation VibeLocalServerTests

- (VibeLocalResponse *)range:(NSString *)range ifRange:(NSString *)tag {
    return [VibeLocalResponse fileOfSize:5000000000 version:@"\"file\"" range:range ifRange:tag
                                   read:^NSData *(uint64_t offset, NSUInteger length) {
        XCTFail(@"A range calculation should read no bytes");
        return nil;
    }];
}

- (void)testRanges {
    VibeLocalResponse *all = [self range:nil ifRange:nil];
    XCTAssertEqual(all.status, 200);
    XCTAssertEqual(all.length, 5000000000ULL);
    VibeLocalResponse *tail = [self range:@"bytes=4999999990-" ifRange:@"\"file\""];
    XCTAssertEqual(tail.status, 206);
    XCTAssertEqual(tail.offset, 4999999990ULL);
    XCTAssertEqual(tail.length, 10u);
    XCTAssertEqualObjects(tail.headers[@"Content-Range"], @"bytes 4999999990-4999999999/5000000000");
    XCTAssertEqual([self range:@"bytes=100-200" ifRange:nil].length, 101u);
    XCTAssertEqual([self range:@"bytes=-23" ifRange:nil].offset, 4999999977ULL);
    XCTAssertEqual([self range:@"bytes=100-200" ifRange:@"\"older\""].status, 200);
    for (NSString *range in @[@"bytes=5000000000-", @"bytes=12-10", @"bytes=0-0,2-2",
                               @"bytes=-", @"bytes=18446744073709551616-", @"bytes=1x-2"]) {
        VibeLocalResponse *failed = [self range:range ifRange:nil];
        XCTAssertEqual(failed.status, 416);
        XCTAssertEqual(failed.length, 0u);
        XCTAssertEqualObjects(failed.headers[@"Content-Range"], @"bytes */5000000000");
    }
}

@end
