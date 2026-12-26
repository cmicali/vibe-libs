#import <XCTest/XCTest.h>
#include "VibeDTS.h"

@interface VibeDTSTests : XCTestCase
@end

@implementation VibeDTSTests

- (void)testExtendedSyncRequiresANormalFrame {
    const uint8_t packed[] = {0xff, 0x1f, 0x00, 0xe8, 0xf1, 0x07};
    const uint8_t raw[] = {0x7f, 0xfe, 0x80, 0x01, 0xfc, 0x00};
    const uint8_t shortSync[] = {0x7f, 0xfe, 0x80, 0x01, 0, 0};
    XCTAssertTrue(VibeDTSStartsHere(packed));
    XCTAssertTrue(VibeDTSStartsHere(raw));
    XCTAssertFalse(VibeDTSStartsHere(shortSync));
}

@end
