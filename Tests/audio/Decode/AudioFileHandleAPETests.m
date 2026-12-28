//
//  AudioFileHandleAPETests.m
//
//  Monkey's Audio through the handle: each compression level and sample
//  width decoded bit for bit, the facts, the seeks, a file cut short, a
//  damaged frame, an ID3v2 tag before the descriptor, and an image with its
//  CUE sheet. The fixtures in APE/ are a signal this file computes
//  (APEFixtureSample), encoded by the SDK's own encoder
//  (APE/make-fixtures.py), so every sample is checked against the formula.
//

#import <XCTest/XCTest.h>
#import <AVFoundation/AVFoundation.h>
#include <libkern/OSByteOrder.h>

#import "AudioFileFixtures.h"
#import "AudioFileHandle.h"
#import "CueWindowMath.h"
#import "VibePlaylistEntry.h"
#import "VibePlaylistFile.h"
#include "VibeAPEDecoder.h"

// APE/make-fixtures.py's sample16: a triangle and two bits of hashed noise,
// in [-8194, 8192].
static int32_t APEFixtureSample(int64_t frame, uint32_t channel) {
    uint32_t phase = (uint32_t)((uint64_t)frame * (300 + 97 * channel)) & 0xFFFF;
    int32_t triangle = phase < 32768 ? (int32_t)phase : 65535 - (int32_t)phase;
    uint32_t hash = (uint32_t)frame * 2654435761u + channel * 40503u;
    return (triangle >> 1) - 8192 + (int32_t)((hash >> 16) & 3) - 2;
}

// The float the decode gives for a fixture of `bits`: exact at every width,
// since each scale is a power of two. 8-bit keeps the top bits.
static float APEFixtureFloat(int64_t frame, uint32_t channel, uint32_t bits) {
    int32_t sample = APEFixtureSample(frame, channel);
    return bits == 8 ? (float)(sample >> 7) / 128.0f : (float)sample / 32768.0f;
}

@interface AudioFileHandleAPETests : XCTestCase
@property (strong) NSURL *directory;
@end

@implementation AudioFileHandleAPETests

- (void)setUp {
    [super setUp];
    self.directory = [NSURL fileURLWithPath:[NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString]
                                isDirectory:YES];
    XCTAssertTrue([NSFileManager.defaultManager createDirectoryAtURL:self.directory withIntermediateDirectories:YES
                                                          attributes:nil error:NULL]);
}

- (void)tearDown {
    [NSFileManager.defaultManager removeItemAtURL:self.directory error:NULL];
    [super tearDown];
}

- (NSURL *)fixture:(NSString *)name {
    return VibeAPEFixture([name stringByAppendingPathExtension:@"ape"]);
}

- (AudioFileHandle *)open:(NSURL *)url {
    NSError *error = nil;
    AudioFileHandle *handle = [[AudioFileHandle alloc] initForReading:url error:&error];
    XCTAssertNotNil(handle, @"%@: %@", url.lastPathComponent, error);
    XCTAssertEqualObjects(handle.decoderName, @"MACLib", @"%@", url.lastPathComponent);
    return handle;
}

// Reads from the cursor in chunks of `chunk` until a read delivers nothing
// or `limit` frames, checking each sample against the formula from `start`.
// Answers the frames read.
- (int64_t)check:(AudioFileHandle *)handle from:(int64_t)start limit:(int64_t)limit chunk:(AVAudioFrameCount)chunk
            bits:(uint32_t)bits context:(NSString *)context {
    AVAudioPCMBuffer *buffer = [[AVAudioPCMBuffer alloc] initWithPCMFormat:handle.processingFormat frameCapacity:chunk];
    uint32_t channels = handle.processingFormat.channelCount;
    BOOL interleaved = handle.processingFormat.isInterleaved;
    int64_t read = 0;
    while (read < limit) {
        NSError *error = nil;
        AVAudioFrameCount wanted = (AVAudioFrameCount)MIN((int64_t)chunk, limit - read);
        XCTAssertTrue([handle readIntoBuffer:buffer frameCount:wanted error:&error], @"%@: %@", context, error);
        if (buffer.frameLength == 0) {
            break;
        }
        for (AVAudioFrameCount f = 0; f < buffer.frameLength; f++) {
            for (uint32_t c = 0; c < channels; c++) {
                float got = interleaved ? buffer.floatChannelData[0][f * channels + c] : buffer.floatChannelData[c][f];
                float expected = APEFixtureFloat(start + read + f, c, bits);
                if (got != expected) {
                    XCTFail(@"%@: frame %lld channel %u is %g, expected %g", context, start + read + f, c, got, expected);
                    return read;
                }
            }
        }
        read += buffer.frameLength;
    }
    return read;
}

#pragma mark - Levels, widths, and facts

// Fast through Insane, 16-bit stereo at 44.1 kHz. The source depth is the
// lossless formats' flag, and the packet is one of the file's frames.
- (void)testEachLevelDecodesBitForBit {
    NSDictionary<NSString *, NSNumber *> *framesPerPacket = @{
        @"level-fast": @73728, @"level-normal": @73728, @"level-high": @73728,
        @"level-extrahigh": @(73728 * 4), @"level-insane": @(73728 * 16),
    };
    for (NSString *name in framesPerPacket) {
        AudioFileHandle *handle = [self open:[self fixture:name]];
        const AudioStreamBasicDescription *file = handle.fileFormat.streamDescription;
        XCTAssertEqual(file->mFormatID, (AudioFormatID)'APE ', @"%@", name);
        XCTAssertEqual(file->mFormatFlags, kAppleLosslessFormatFlag_16BitSourceData, @"%@", name);
        XCTAssertEqual(file->mFramesPerPacket, framesPerPacket[name].unsignedIntValue, @"%@", name);
        XCTAssertEqual(handle.fileFormat.sampleRate, 44100, @"%@", name);
        XCTAssertEqual(handle.fileFormat.channelCount, 2u, @"%@", name);
        XCTAssertEqual(handle.length, 11025, @"%@", name);
        XCTAssertEqual([self check:handle from:0 limit:INT64_MAX chunk:4096 bits:16 context:name], 11025, @"%@", name);
        XCTAssertEqual(handle.framePosition, 11025, @"%@", name);
    }
}

// 8, 24, and 32-bit integers, 32-bit float, and an AIFF's big-endian
// samples, each to float32 exactly.
- (void)testEachSampleWidthDecodesBitForBit {
    NSDictionary<NSString *, NSArray<NSNumber *> *> *widths = @{
        @"depth8": @[@8, @(kAppleLosslessFormatFlag_16BitSourceData), @48000, @4800],
        @"depth24": @[@24, @(kAppleLosslessFormatFlag_24BitSourceData), @48000, @4800],
        @"depth32": @[@32, @(kAppleLosslessFormatFlag_32BitSourceData), @48000, @4800],
        @"float32": @[@32, @(kAppleLosslessFormatFlag_32BitSourceData), @48000, @4800],
        @"aiff16": @[@16, @(kAppleLosslessFormatFlag_16BitSourceData), @44100, @4410],
    };
    for (NSString *name in widths) {
        NSArray<NSNumber *> *facts = widths[name];
        AudioFileHandle *handle = [self open:[self fixture:name]];
        XCTAssertEqual(handle.fileFormat.streamDescription->mFormatFlags, facts[1].unsignedIntValue, @"%@", name);
        XCTAssertEqual(handle.fileFormat.sampleRate, facts[2].doubleValue, @"%@", name);
        XCTAssertEqual(handle.length, facts[3].longLongValue, @"%@", name);
        XCTAssertEqual([self check:handle from:0 limit:INT64_MAX chunk:1000 bits:facts[0].unsignedIntValue context:name],
                       facts[3].longLongValue, @"%@", name);
    }
}

// 5.1 keeps the source WAV's channel mask, read interleaved.
- (void)testSurroundKeepsItsChannelMask {
    NSError *error = nil;
    AudioFileHandle *handle = [[AudioFileHandle alloc] initForReading:[self fixture:@"surround51"] interleaved:YES
                                                                error:&error];
    XCTAssertNotNil(handle, @"%@", error);
    XCTAssertEqual(handle.fileFormat.channelCount, 6u);
    const AudioChannelLayout *layout = handle.fileFormat.channelLayout.layout;
    XCTAssertEqual(layout->mChannelLayoutTag, kAudioChannelLayoutTag_UseChannelBitmap);
    XCTAssertEqual(layout->mChannelBitmap, 0x3Fu);
    XCTAssertEqual([self check:handle from:0 limit:INT64_MAX chunk:777 bits:16 context:@"5.1"], 4800);
}

// An ID3v2 tag before the descriptor, which the sniff skips as the SDK does.
- (void)testAnID3v2TagBeforeTheDescriptorIsSkipped {
    AudioFileHandle *handle = [self open:[self fixture:@"id3v2-before"]];
    XCTAssertEqual(handle.length, 4410);
    XCTAssertEqual([self check:handle from:0 limit:INT64_MAX chunk:4096 bits:16 context:@"id3v2"], 4410);
}

#pragma mark - Seeks and frames

// Three and a half of Normal's frames, read in chunks that cross each frame.
- (void)testReadsAcrossTheFilesFrames {
    AudioFileHandle *handle = [self open:[self fixture:@"long"]];
    XCTAssertEqual(handle.length, 258048);
    XCTAssertEqual([self check:handle from:0 limit:INT64_MAX chunk:1001 bits:16 context:@"long"], 258048);
}

// Each seek restarts at the frame that holds its target, forward and back:
// a frame's first and last, the middle of one, and the last frame's end.
- (void)testSeeksLandOnTheirFrame {
    AudioFileHandle *handle = [self open:[self fixture:@"long"]];
    for (NSNumber *target in @[@100000, @0, @73727, @73728, @1, @221183, @147456, @258000, @50]) {
        NSError *error = nil;
        XCTAssertTrue([handle seekToFrame:target.longLongValue error:&error], @"%@: %@", target, error);
        XCTAssertEqual(handle.framePosition, target.longLongValue);
        int64_t expected = MIN(3000, 258048 - target.longLongValue);
        XCTAssertEqual([self check:handle from:target.longLongValue limit:3000 chunk:1024 bits:16
                           context:target.stringValue], expected);
    }
}

// A target at or past the end lands there and reads nothing. A seek back
// reads again.
- (void)testASeekPastTheEndReadsNothing {
    AudioFileHandle *handle = [self open:[self fixture:@"long"]];
    for (NSNumber *target in @[@258048, @999999]) {
        NSError *error = nil;
        XCTAssertTrue([handle seekToFrame:target.longLongValue error:&error], @"%@", error);
        XCTAssertEqual(handle.framePosition, 258048);
        XCTAssertEqual([self check:handle from:258048 limit:100 chunk:100 bits:16 context:@"end"], 0);
    }
    XCTAssertTrue([handle seekToFrame:258000 error:NULL]);
    XCTAssertEqual([self check:handle from:258000 limit:INT64_MAX chunk:100 bits:16 context:@"back"], 48);
}

#pragma mark - Damage

- (NSURL *)write:(NSData *)bytes named:(NSString *)name {
    NSURL *url = [self.directory URLByAppendingPathComponent:name];
    XCTAssertTrue([bytes writeToURL:url atomically:YES]);
    return url;
}

// A file cut short keeps its header's length. Its reads end at the last
// frame whose bytes are all there, each frame before it exact.
- (void)testAFileCutShortEndsWhereItsBytesDo {
    NSData *whole = [NSData dataWithContentsOfURL:[self fixture:@"long"]];
    NSURL *url = [self write:[whole subdataWithRange:NSMakeRange(0, whole.length * 6 / 10)] named:@"cut.ape"];
    AudioFileHandle *handle = [self open:url];
    XCTAssertEqual(handle.length, 258048);
    int64_t read = [self check:handle from:0 limit:INT64_MAX chunk:4096 bits:16 context:@"cut"];
    XCTAssertGreaterThan(read, 0);
    XCTAssertLessThan(read, 258048);
    XCTAssertEqual(read % 73728, 0, @"ends on a frame of the file's");
    // A seek past the bytes lands, and reads nothing.
    XCTAssertTrue([handle seekToFrame:250000 error:NULL]);
    XCTAssertEqual([self check:handle from:250000 limit:100 chunk:100 bits:16 context:@"past"], 0);
    // One cut inside its header opens nothing.
    XCTAssertNil([[AudioFileHandle alloc] initForReading:[self write:[whole subdataWithRange:NSMakeRange(0, 40)]
                                                                 named:@"head.ape"] error:NULL]);
}

// A frame whose bytes are damaged plays as silence, its own length, and the
// decode goes on, exact, from the next frame.
- (void)testADamagedFramePlaysAsSilence {
    NSMutableData *bytes = [[NSData dataWithContentsOfURL:[self fixture:@"long"]] mutableCopy];
    uint8_t *raw = bytes.mutableBytes;
    for (NSUInteger i = 70000; i < 70064; i++) {
        raw[i] ^= 0x5A;
    }
    AudioFileHandle *handle = [self open:[self write:bytes named:@"damaged.ape"]];
    AVAudioPCMBuffer *buffer = [[AVAudioPCMBuffer alloc] initWithPCMFormat:handle.processingFormat frameCapacity:4096];
    int64_t frame = 0, silent = 0;
    while (YES) {
        NSError *error = nil;
        XCTAssertTrue([handle readIntoBuffer:buffer error:&error], @"%@", error);
        if (buffer.frameLength == 0) {
            break;
        }
        for (AVAudioFrameCount f = 0; f < buffer.frameLength; f++, frame++) {
            float got = buffer.floatChannelData[0][f], expected = APEFixtureFloat(frame, 0, 16);
            if (got == 0 && expected != 0) {
                silent++;
            } else if (got != expected) {
                XCTFail(@"frame %lld is %g, expected %g or silence", frame, got, expected);
                return;
            }
        }
    }
    XCTAssertEqual(frame, 258048);
    XCTAssertGreaterThan(silent, 0, @"the damage was found");
    XCTAssertLessThanOrEqual(silent, 73728, @"one frame's worth at most");
}

// A 3.94 file at the Insane level, mono, whose frames start at `starts`. The
// open takes Insane in any version, but the SDK has no Insane predictor before
// 3.95, and throws on its worker's thread as it makes one. So every frame is
// damaged.
- (NSURL *)writeOldInsane:(NSArray<NSNumber *> *)starts flags:(uint16_t)flags size:(NSUInteger)size {
    NSMutableData *bytes = [NSMutableData dataWithLength:size];
    uint8_t *raw = bytes.mutableBytes;
    memcpy(raw, "MAC ", 4);
    OSWriteLittleInt16(raw, 4, 3940);
    OSWriteLittleInt16(raw, 6, 5000);            // the level
    OSWriteLittleInt16(raw, 8, 1 << 5 | flags);  // no WAV header is stored
    OSWriteLittleInt16(raw, 10, 1);              // the channels
    OSWriteLittleInt32(raw, 12, 44100);
    OSWriteLittleInt32(raw, 24, (uint32_t)starts.count);
    OSWriteLittleInt32(raw, 28, 1000);           // the last frame's length
    for (NSUInteger i = 0; i < starts.count; i++) {
        OSWriteLittleInt32(raw, 32 + 4 * i, starts[i].unsignedIntValue);
    }
    return [self write:bytes named:@"old-insane.ape"];
}

// Reads `expected` frames from the cursor, each of them zero.
- (void)checkSilence:(AudioFileHandle *)handle frames:(AVAudioFrameCount)expected {
    AVAudioPCMBuffer *buffer = [[AVAudioPCMBuffer alloc] initWithPCMFormat:handle.processingFormat
                                                             frameCapacity:(AVAudioFrameCount)handle.length];
    NSError *error = nil;
    XCTAssertTrue([handle readIntoBuffer:buffer error:&error], @"%@", error);
    XCTAssertEqual(buffer.frameLength, expected);
    for (AVAudioFrameCount f = 0; f < buffer.frameLength; f++) {
        if (buffer.floatChannelData[0][f] != 0) {
            XCTFail(@"frame %u is %g, not silence", f, buffer.floatChannelData[0][f]);
            return;
        }
    }
}

// An SDK throw on its worker's thread is that frame's error. Uncaught, it
// ended the process.
- (void)testAThrowOnTheWorkerIsADamagedFrame {
    AudioFileHandle *handle = [self open:[self writeOldInsane:@[@40, @240] flags:0 size:440]];
    XCTAssertEqual(handle.length, 73728 + 1000);
    [self checkSilence:handle frames:73728 + 1000];
    XCTAssertTrue([handle seekToFrame:100 error:NULL]);
    [self checkSilence:handle frames:73728 + 1000 - 100];
}

// The second frame's bytes run out, so scheduling it fails as the first, a
// damaged one, is read. The first is still silence. Its error was lost, and
// the SDK's own silence, one step below zero at 8 bits, passed for audio.
- (void)testADamagedFrameBeforeTheCutIsSilence {
    AudioFileHandle *handle = [self open:[self writeOldInsane:@[@44, @244, @444] flags:1 size:300]];
    XCTAssertEqual(handle.length, 2 * 73728 + 1000);
    [self checkSilence:handle frames:73728];
}

// A damaged 24-bit frame, then an intact one of three wide samples. The SDK
// tries the damaged one again with its old 24-bit predictors. It kept those
// when that failed too, and every later frame was silence, after a seek too.
- (void)testADamaged24BitFrameLeavesTheNextOneExact {
    const uint8_t intact[] = {
        0x88, 0xaa, 0xb5, 0xf9, 0x04, 0x00, 0x00, 0x00, 0x00, 0xff, 0xff, 0x00,
        0x00, 0x02, 0x40, 0x00, 0x10, 0x99, 0xf4, 0x7f, 0x28, 0x73, 0xe7, 0x79,
    };
    const float samples[] = {-4194816 / 8388608.0f, 67601 / 8388608.0f, 460388 / 8388608.0f};
    // depth24's descriptor and header, with two seek entries and no WAV header.
    NSMutableData *bytes = [[[NSData dataWithContentsOfURL:[self fixture:@"depth24"]]
                                subdataWithRange:NSMakeRange(0, 76)] mutableCopy];
    [bytes setLength:84 + 64 + sizeof(intact) + 16];
    uint8_t *raw = bytes.mutableBytes;
    OSWriteLittleInt32(raw, 16, 8);   // the seek table's bytes
    OSWriteLittleInt32(raw, 20, 0);   // the WAV header's
    OSWriteLittleInt32(raw, 24, 64 + sizeof(intact) + 16);  // the frames'
    raw[54] |= 1 << 5;                // no WAV header is stored
    OSWriteLittleInt32(raw, 60, 3);   // the last frame's length
    OSWriteLittleInt32(raw, 64, 2);   // the frames
    OSWriteLittleInt16(raw, 70, 2);   // the channels
    OSWriteLittleInt32(raw, 76, 84);
    OSWriteLittleInt32(raw, 80, 84 + 64);
    memset(raw + 84, 0x5A, 64);
    memcpy(raw + 84 + 64, intact, sizeof(intact));
    AudioFileHandle *handle = [self open:[self write:bytes named:@"damaged24.ape"]];
    XCTAssertEqual(handle.length, 73728 + 3);
    AVAudioPCMBuffer *buffer = [[AVAudioPCMBuffer alloc] initWithPCMFormat:handle.processingFormat frameCapacity:73728 + 3];
    // Played through, then after a seek.
    for (NSNumber *start in @[@0, @73728]) {
        AVAudioFrameCount silent = 73728 - start.unsignedIntValue;
        XCTAssertTrue([handle seekToFrame:start.longLongValue error:NULL]);
        NSError *error = nil;
        XCTAssertTrue([handle readIntoBuffer:buffer error:&error], @"%@", error);
        XCTAssertEqual(buffer.frameLength, silent + 3);
        for (AVAudioFrameCount f = 0; f < silent; f += 100) {
            XCTAssertEqual(buffer.floatChannelData[0][f], 0);
        }
        for (AVAudioFrameCount f = 0; f < 3; f++) {
            XCTAssertEqual(buffer.floatChannelData[0][silent + f], samples[f], @"from %@", start);
        }
    }
}

// The SDK's reads over bytes in memory.
static int64_t APEReadBytes(void *user, int64_t position, void *buffer, int64_t count) {
    NSData *bytes = (__bridge NSData *)user;
    int64_t got = MAX(0, MIN(count, (int64_t)bytes.length - position));
    memcpy(buffer, (const uint8_t *)bytes.bytes + position, (size_t)got);
    return got;
}

// The same bytes, but every read from 244 on fails.
static int64_t APEReadBytesTo244(void *user, int64_t position, void *buffer, int64_t count) {
    return position >= 244 ? -1 : APEReadBytes(user, position, buffer, count);
}

// The same damaged frame, when the read ahead for the second one fails.
- (void)testADamagedFrameBeforeAFailedReadIsSilence {
    NSData *bytes = [NSData dataWithContentsOfURL:[self writeOldInsane:@[@44, @244, @444] flags:1 size:500]];
    int error = 0;
    VibeAPEDecoder *decoder = VibeAPEDecoderOpen(APEReadBytesTo244, (__bridge void *)bytes, (int64_t)bytes.length, &error);
    XCTAssertTrue(decoder != NULL, @"%d", error);
    float samples[100];
    float *planes[] = {samples};
    bool failed = false;
    XCTAssertEqual(VibeAPEDecoderRead(decoder, planes, true, 100, &failed), 100);
    XCTAssertTrue(failed);
    for (int f = 0; f < 100; f++) {
        XCTAssertEqual(samples[f], 0);
    }
    VibeAPEDecoderClose(decoder);
}

// A close stops the SDK's worker wherever it is: never started, waiting for
// its next frame, decoding one ahead, or done after a damaged frame. Without
// Thread Sanitizer, this passes even when the close races the worker. Under
// it (make test-tsan), the race reports, so the test closes many times, in
// each state, on this thread and off it.
- (void)testACloseStopsTheWorkerWhereverItIs {
    NSData *whole = [NSData dataWithContentsOfURL:[self fixture:@"long"]];
    NSMutableData *damaged = [whole mutableCopy];
    uint8_t *raw = damaged.mutableBytes;
    for (NSUInteger i = 70000; i < 70064; i++) {
        raw[i] ^= 0x5A;
    }
    // Frames to read before the close: none, so no worker; a few, so it
    // decodes the next frame ahead; past a frame; and the whole file.
    const int64_t reads[] = {0, 100, 80000, INT64_MAX};
    static float samples[2 * 4096];
    float *planes[] = {samples};
    dispatch_group_t closes = dispatch_group_create();
    for (NSData *bytes in @[whole, damaged]) {
        for (int round = 0; round < 8; round++) {
            for (size_t r = 0; r < sizeof(reads) / sizeof(reads[0]); r++) {
                int64_t wanted = reads[r];
                int error = 0;
                VibeAPEDecoder *decoder = VibeAPEDecoderOpen(APEReadBytes, (__bridge void *)bytes,
                                                             (int64_t)bytes.length, &error);
                XCTAssertTrue(decoder != NULL, @"%d", error);
                XCTAssertLessThanOrEqual(VibeAPEDecoderFacts(decoder).channels, 2u, @"the samples hold two channels");
                int64_t read = 0;
                while (read < wanted) {
                    bool failed = false;
                    int64_t got = VibeAPEDecoderRead(decoder, planes, true, MIN((int64_t)4096, wanted - read), &failed);
                    XCTAssertFalse(failed);
                    if (got <= 0) {
                        break;
                    }
                    read += got;
                }
                if (round % 2) {
                    // As VibeAPEDecoderCloseLater does, but waited for, so no
                    // worker outlives the test.
                    dispatch_group_async(closes, dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
                        VibeAPEDecoderClose(decoder);
                    });
                } else {
                    VibeAPEDecoderClose(decoder);
                }
            }
        }
    }
    XCTAssertEqual(dispatch_group_wait(closes, dispatch_time(DISPATCH_TIME_NOW, 60 * NSEC_PER_SEC)), 0);
}

// The fixture with `edit` applied, opened by the wrapper alone: its refusal's
// code, or 0 when it opens. The descriptor is 52 bytes, so the header starts
// there, and the seek table after its 24 bytes, at 76.
- (int)openEdited:(NSString *)name edit:(void (^)(uint8_t *bytes))edit {
    NSMutableData *bytes = [[NSData dataWithContentsOfURL:[self fixture:name]] mutableCopy];
    edit(bytes.mutableBytes);
    int error = 0;
    VibeAPEDecoder *decoder = VibeAPEDecoderOpen(APEReadBytes, (__bridge void *)bytes, (int64_t)bytes.length, &error);
    VibeAPEDecoderClose(decoder);
    return decoder ? 0 : error;
}

// Each refusal of the wrapper's own, which the SDK would open (VibeAPEDecoder.h).
- (void)testTheOpenRefusesWhatTheSDKMisreads {
    XCTAssertEqual([self openEdited:@"long" edit:^(uint8_t *b) {}], 0, @"the file as made opens");
    XCTAssertEqual([self openEdited:@"long" edit:^(uint8_t *b) { OSWriteLittleInt16(b, 4, 4000); }],
                   VibeAPEErrorUnsupportedVersion, @"a version past 3.99 and 4.11");
    XCTAssertEqual([self openEdited:@"level-insane" edit:^(uint8_t *b) { OSWriteLittleInt32(b, 56, 73728 * 16 + 1); }],
                   VibeAPEErrorFrameTooLarge, @"a frame past Insane's, which the SDK takes at Insane");
    XCTAssertEqual([self openEdited:@"level-insane" edit:^(uint8_t *b) {
        OSWriteLittleInt16(b, 68, 32);
        OSWriteLittleInt16(b, 70, 32);
    }], VibeAPEErrorFrameTooLarge, @"Insane's frame of 32 channels at 32 bits, 151 MB");
    XCTAssertEqual([self openEdited:@"long" edit:^(uint8_t *b) { OSWriteLittleInt16(b, 68, 12); }],
                   VibeAPEErrorUnsupportedDepth, @"a 12-bit width");
    XCTAssertEqual([self openEdited:@"long" edit:^(uint8_t *b) { OSWriteLittleInt16(b, 54, 1 << 12); }],
                   VibeAPEErrorUnsupportedDepth, @"a float flag on 16 bits");
    XCTAssertEqual([self openEdited:@"long" edit:^(uint8_t *b) { OSWriteLittleInt16(b, 52, 2001); }],
                   VibeAPEErrorUnsupportedLevel, @"a compression level no encoder writes");
    XCTAssertEqual([self openEdited:@"long" edit:^(uint8_t *b) {
        uint32_t second = OSReadLittleInt32(b, 80);
        OSWriteLittleInt32(b, 80, OSReadLittleInt32(b, 84));
        OSWriteLittleInt32(b, 84, second);
    }], VibeAPEErrorBadSeekTable, @"a seek table out of order, which the SDK reads as a jump of 4 GB");
    XCTAssertEqual([self openEdited:@"long" edit:^(uint8_t *b) { OSWriteLittleInt32(b, 16, 8); }],
                   VibeAPEErrorBadSeekTable, @"a seek table of 2 entries for 4 frames");
}

// A seek to where the decoder is reads nothing again, and a seek after it
// still lands.
- (void)testASeekToWhereItIsKeepsTheDecode {
    AudioFileHandle *handle = [self open:[self fixture:@"long"]];
    XCTAssertEqual([self check:handle from:0 limit:65536 chunk:65536 bits:16 context:@"first"], 65536);
    for (int i = 0; i < 3; i++) {
        XCTAssertTrue([handle seekToFrame:65536 error:NULL]);
    }
    XCTAssertEqual([self check:handle from:65536 limit:65536 chunk:65536 bits:16 context:@"next"], 65536);
    XCTAssertTrue([handle seekToFrame:-5 error:NULL]);
    XCTAssertEqual(handle.framePosition, 0);
    XCTAssertEqual([self check:handle from:0 limit:10 chunk:10 bits:16 context:@"back"], 10);
}

- (void)testBytesThatAreNoMonkeysAudioFileAreRefused {
    NSMutableData *bytes = [NSMutableData dataWithBytes:"MAC \x96\x0f" length:6];
    [bytes increaseLengthBy:200];
    XCTAssertNil([[AudioFileHandle alloc] initForReading:[self write:bytes named:@"junk.ape"] error:NULL]);
}

#pragma mark - An image and its sheet

// The rip most often kept: one .ape for the album, beside a sheet that
// names the WAV it was made from. The sheet resolves to the .ape, and each
// track's window starts on its own samples.
- (void)testAnImageWithItsCUESheetPlaysEachTrackAtItsOffset {
    NSURL *image = [self.directory URLByAppendingPathComponent:@"Album.ape"];
    XCTAssertTrue([NSFileManager.defaultManager copyItemAtURL:[self fixture:@"long"] toURL:image error:NULL]);
    NSString *sheet = @"PERFORMER \"Seed Artist\"\nTITLE \"Seed Album\"\nFILE \"Album.wav\" WAVE\n"
                       "  TRACK 01 AUDIO\n    TITLE \"One\"\n    INDEX 01 00:00:00\n"
                       "  TRACK 02 AUDIO\n    TITLE \"Two\"\n    INDEX 01 00:02:00\n"
                       "  TRACK 03 AUDIO\n    TITLE \"Three\"\n    INDEX 01 00:04:37\n";
    NSURL *sheetURL = [self.directory URLByAppendingPathComponent:@"Album.cue"];
    XCTAssertTrue([sheet writeToURL:sheetURL atomically:YES encoding:NSUTF8StringEncoding error:NULL]);

    NSArray<VibePlaylistEntry *> *rows = [VibePlaylistFile cueEntriesForSheetAtURL:sheetURL knownFiles:nil];
    XCTAssertEqual(rows.count, 3u);
    AudioFileHandle *handle = [self open:image];
    // 00:02:00 is 88,200 frames at 44.1 kHz, and 00:04:37 is 4 s and 37/75.
    NSArray<NSNumber *> *starts = @[@0, @88200, @198156];
    int64_t previousEnd = 0;
    for (NSUInteger i = 0; i < rows.count; i++) {
        VibePlaylistEntry *row = rows[i];
        XCTAssertEqualObjects(row.url.lastPathComponent, @"Album.ape");
        NSRange window = VibeCueWindow(row.cueStart, row.cueEnd, handle.fileFormat.sampleRate, handle.length, NO);
        XCTAssertEqual((int64_t)window.location, starts[i].longLongValue, @"track %lu", (unsigned long)i + 1);
        XCTAssertEqual((int64_t)window.location, previousEnd, @"track %lu meets the one before", (unsigned long)i + 1);
        previousEnd = (int64_t)NSMaxRange(window);
        NSError *error = nil;
        XCTAssertTrue([handle seekToFrame:(AVAudioFramePosition)window.location error:&error], @"%@", error);
        XCTAssertEqual([self check:handle from:(int64_t)window.location limit:2000 chunk:512 bits:16
                           context:row.cueTitle ?: @"?"], 2000);
    }
    XCTAssertEqual(previousEnd, 258048, @"the last track runs to the image's end");
}

@end
