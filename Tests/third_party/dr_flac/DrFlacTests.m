//
//  DrFlacTests.m
//
//  The vendored dr_flac builds and links on its own: it names its version, and
//  it refuses bytes that are not FLAC.
//

#import <XCTest/XCTest.h>

#include "dr_flac/dr_flac.h"

@interface DrFlacTests : XCTestCase
@end

static void CountSeekTables(void *context, drflac_metadata *metadata) {
    if (metadata->type == DRFLAC_METADATA_BLOCK_TYPE_SEEKTABLE) {
        (*(int *)context)++;
    }
}

@implementation DrFlacTests

- (void)testPartialSeekTableDoesNotHideTheFirstFrame {
    // A single byte of seek table, empty padding, and 16 mono samples of value 42.
    const uint8_t bytes[] = {
        'f', 'L', 'a', 'C', 0, 0, 0, 34, 0, 16, 0, 16,
        [18] = 0x0a, 0xc4, 0x40, 0xf0, 0, 0, 0, 16,
        [42] = 3, 0, 0, 1, 0, 0x81, 0, 0, 0,
        0xff, 0xf8, 0x69, 0x08, 0x00, 0x0f, 0x30, 0x00, 0x00, 0x2a, 0xc6, 0x7f
    };
    int tables = 0;
    drflac *decoder = drflac_open_memory_with_metadata(bytes, sizeof bytes, CountSeekTables, &tables, NULL);
    XCTAssertEqual(tables, 0);
    XCTAssertTrue(decoder != NULL);
    if (decoder) {
        drflac_int16 samples[16] = {0};
        XCTAssertEqual(drflac_read_pcm_frames_s16(decoder, 16, samples), 16u);
        XCTAssertEqual(samples[0], 42);
        drflac_close(decoder);
    }
}

- (void)testNamesItsVersion {
    XCTAssertTrue(strlen(drflac_version_string()) > 0);
}

- (void)testRefusesBytesThatAreNotFLAC {
    uint8_t junk[64] = {0};
    XCTAssertTrue(drflac_open_memory(junk, sizeof junk, NULL) == NULL);
}

@end
