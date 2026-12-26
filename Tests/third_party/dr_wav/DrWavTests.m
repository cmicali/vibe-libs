//
//  DrWavTests.m
//
//  The vendored dr_wav builds and links on its own: it names its version, and
//  it refuses bytes that are not a WAV or AIFF file.
//

#import <XCTest/XCTest.h>

#include "dr_wav/dr_wav.h"

@interface DrWavTests : XCTestCase
@end

@implementation DrWavTests

- (void)testNamesItsVersion {
    XCTAssertTrue(strlen(drwav_version_string()) > 0);
}

- (void)testRF64CountsThePCMFramesEvenWhenTheRecorderReportsTooFew {
    // Two mono 16-bit samples. The ds64 chunk claims only one.
    const uint8_t bytes[] = {
        'R','F','6','4', 255,255,255,255, 'W','A','V','E',
        'd','s','6','4', 28,0,0,0, 76,0,0,0,0,0,0,0, 4,0,0,0,0,0,0,0, 1,0,0,0,0,0,0,0, 0,0,0,0,
        'f','m','t',' ', 16,0,0,0, 1,0,1,0, 0x44,0xac,0,0, 0x88,0x58,1,0, 2,0,16,0,
        'd','a','t','a', 255,255,255,255, 1,0,2,0
    };
    drwav wav;
    if (!drwav_init_memory(&wav, bytes, sizeof bytes, NULL)) {
        XCTFail(@"RF64 open failed");
        return;
    }
    XCTAssertEqual(wav.totalPCMFrameCount, 2u);
    int16_t samples[2] = {0};
    XCTAssertEqual(drwav_read_pcm_frames_s16(&wav, 2, samples), 2u);
    XCTAssertEqual(samples[1], 2);
    drwav_uninit(&wav);
}

- (void)testRefusesBytesThatAreNotWAV {
    uint8_t junk[64] = {0};
    drwav wav;
    XCTAssertFalse(drwav_init_memory(&wav, junk, sizeof junk, NULL));
}

@end
