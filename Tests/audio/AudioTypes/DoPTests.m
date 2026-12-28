//
//  DoPTests.m
//

#import <XCTest/XCTest.h>
#import "VibeDoP.h"

@interface DoPTests : XCTestCase
@end

@implementation DoPTests

- (void)testASampleHoldsItsSixteenBitsExactly {
    for (uint32_t bits = 0; bits <= 0xFFFF; bits++) {
        for (int b = 0; b < 2; b++) {
            float sample = VibeDoPSample(bits, b);
            uint32_t word = (uint32_t)(int32_t)(sample * 8388608.0f) & 0xFFFFFF;
            if (word != ((b ? 0xFAu : 0x05u) << 16 | bits) || VibeDoPBits(sample) != (int32_t)bits) {
                XCTFail(@"%04x marker %d gives %06x", bits, b, word);
                return;
            }
        }
    }
}

- (void)testOtherSamplesAreNotDoP {
    float sample = VibeDoPSample(0x1234, false);
    for (NSNumber *other in @[@0, @1, @(-1), @(NAN), @(INFINITY), @0.5, @(sample * 0.5f), @(sample + 1.0f / (1 << 26))]) {
        XCTAssertEqual(VibeDoPBits(other.floatValue), -1, @"%@", other);
    }
}

- (void)testARestampMendsMarkersAndSilencesDamage {
    float left[4], right[4], *channels[2] = {left, right};
    for (int i = 0; i < 4; i++) {
        left[i] = VibeDoPSample(100 + i, false); // every marker the same
        right[i] = VibeDoPSample(200 + i, false);
    }
    right[1] = 0.25f;
    uint8_t changed[4] = {0, 0, 1, 0};
    bool markerB = true;
    VibeDoPRestamp(channels, 2, 4, changed, &markerB);
    for (int i = 0; i < 4; i++) {
        bool damaged = i == 1 || i == 2;
        XCTAssertEqual(left[i], VibeDoPSample(damaged ? kVibeDoPSilence : 100 + i, i % 2 == 0));
        XCTAssertEqual(right[i], VibeDoPSample(damaged ? kVibeDoPSilence : 200 + i, i % 2 == 0));
    }
    XCTAssertTrue(markerB);
}

@end
