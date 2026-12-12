//
//  VibeTextDecodingTests.m
//
//  The two halves of the shared decoding. media/Playlists' tests cover the
//  whole ladder on real sheets and playlists.
//

#import <XCTest/XCTest.h>

#import "VibeTextDecoding.h"

@interface VibeTextDecodingTests : XCTestCase
@end

@implementation VibeTextDecodingTests

- (void)testEmptyDataIsNil {
    XCTAssertNil(VibeUnicodeTextFromData([NSData data]));
    XCTAssertNil(VibeSingleByteTextFromData([NSData data]));
    XCTAssertNil(VibeTextFromData([NSData data]));
}

- (void)testBOMLessUTF16IsDecidedBeforeUTF8 {
    NSData *data = [@"abc.flac" dataUsingEncoding:NSUTF16LittleEndianStringEncoding];
    XCTAssertEqualObjects(VibeUnicodeTextFromData(data), @"abc.flac");
    data = [@"abc.flac" dataUsingEncoding:NSUTF16BigEndianStringEncoding];
    XCTAssertEqualObjects(VibeUnicodeTextFromData(data), @"abc.flac");
}

- (void)testAUTF8BOMIsDropped {
    NSMutableData *data = [NSMutableData dataWithBytes:"\xEF\xBB\xBF" length:3];
    [data appendData:[@"café" dataUsingEncoding:NSUTF8StringEncoding]];
    XCTAssertEqualObjects(VibeUnicodeTextFromData(data), @"café");
}

- (void)testSingleByteTextIsNoUnicode {
    NSData *data = [NSData dataWithBytes:"caf\xE9" length:4];
    XCTAssertNil(VibeUnicodeTextFromData(data));
    XCTAssertEqualObjects(VibeSingleByteTextFromData(data), @"café");
    XCTAssertEqualObjects(VibeTextFromData(data), @"café");
}

- (void)testLatin1TakesWhatWindows1252Leaves {
    NSData *data = [NSData dataWithBytes:"a\x81" length:2];
    XCTAssertEqualObjects(VibeSingleByteTextFromData(data), ([NSString stringWithFormat:@"a%C", (unichar)0x81]));
}

@end
