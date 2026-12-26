// DTS Core through the handle: raw streams, the packings of a DTS CD's WAV,
// DTS-HD's extensions, damage, and padding. DTS/make-fixture.sh says where the
// fixtures come from.
#import <XCTest/XCTest.h>
#import "AudioFileFixtures.h"
#import "AudioFileHandle.h"

// tones.dts: 12 packets of six distinct tones, 512 frames each.
enum { kPacket = 1792, kPackets = 12, kFrames = 512, kChannels = 6 };

@interface AudioFileHandleDTSTests : XCTestCase
@property (strong) NSURL *directory;
@end

@implementation AudioFileHandleDTSTests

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

- (NSMutableData *)tones {
    NSMutableData *stream = [NSMutableData dataWithContentsOfURL:VibeDecodeFixture(@"DTS", @"tones.dts")];
    XCTAssertEqual(stream.length, (NSUInteger)kPackets * kPacket);
    return stream;
}

- (NSURL *)wavOf:(NSData *)stream {
    return VibeWriteWAV([self.directory URLByAppendingPathComponent:@"track.wav"], stream, 44100, 2, 16, (uint32_t)stream.length);
}

- (AudioFileHandle *)open:(NSURL *)url {
    NSError *error = nil;
    AudioFileHandle *file = [[AudioFileHandle alloc] initForReading:url error:&error];
    XCTAssertNotNil(file, @"%@: %@", url.lastPathComponent, error);
    return file;
}

// A Core stream with an extension of sizes[i % 2] bytes after each packet.
- (NSURL *)streamWithExtensions:(const uint16_t[2])sizes {
    NSData *core = [self tones];
    NSMutableData *packets = [NSMutableData data];
    for (NSUInteger i = 0; i < kPackets; i++) {
        [packets appendData:[core subdataWithRange:NSMakeRange(i * kPacket, kPacket)]];
        // A 16-byte header, and the whole extension's size less 1 in 16 bits.
        uint32_t size = sizes[i % 2] - 1u;
        uint8_t extension[64] = {0x64, 0x58, 0x20, 0x25, 0, 0x01, 0xe0 | (uint8_t)(size >> 11), (uint8_t)(size >> 3), (uint8_t)(size << 5)};
        [packets appendBytes:extension length:sizes[i % 2]];
    }
    NSURL *url = [self.directory URLByAppendingPathComponent:@"track.dts"];
    XCTAssertTrue([packets writeToURL:url atomically:YES]);
    return url;
}

// Pack the same elementary stream as a DTS CD. Sign-extend each word.
static NSData *VibePackDTS(NSData *stream, unsigned width, BOOL little) {
    NSMutableData *data = [NSMutableData data];
    const uint8_t *bytes = stream.bytes;
    unsigned bits = 0, value = 0;
    for (NSUInteger i = 0; i < stream.length; i++) {
        value = (value << 8) | bytes[i];
        bits += 8;
        if (bits < width) continue;
        bits -= width;
        unsigned word = (value >> bits) & ((1u << width) - 1);
        if (width == 14 && (word & 0x2000)) word |= 0xc000;
        uint8_t pair[2];
        pair[little] = (uint8_t)(word >> 8);
        pair[!little] = (uint8_t)word;
        [data appendBytes:pair length:2];
    }
    return data;
}

- (void)testRawAndWAVPackingsReadTheSameSixChannels {
    NSData *stream = [self tones], *reference = nil;
    for (int variant = 0; variant < 5; variant++) {
        NSURL *url = variant ? [self wavOf:VibePackDTS(stream, variant > 2 ? 14 : 16, variant % 2)] : VibeDecodeFixture(@"DTS", @"tones.dts");
        AudioFileHandle *file = [self open:url];
        XCTAssertEqualObjects(file.decoderName, @"DTS Core");
        XCTAssertEqual(file.fileFormat.streamDescription->mFormatID, (AudioFormatID)'dtsc');
        XCTAssertEqual(file.processingFormat.sampleRate, 48000);
        XCTAssertEqual(file.length, kPackets * kFrames);
        NSMutableData *pcm = [NSMutableData data];
        NSError *error = nil;
        XCTAssertTrue(file && VibeReadToEnd(file, pcm, &error), @"variant %d: %@", variant, error);
        if (file.processingFormat.channelCount != kChannels || pcm.length != kPackets * kFrames * kChannels * sizeof(float)) {
            XCTFail(@"variant %d: %u channels, %lu bytes", variant, file.processingFormat.channelCount, (unsigned long)pcm.length);
            continue;
        }
        // Independent reference decode at a sample where all six speakers differ.
        const float sample[kChannels] = {0.202262f, -0.039115f, -0.237765f, -0.105967f, -0.176783f, 0.077266f};
        for (unsigned ch = 0; ch < kChannels; ch++) {
            XCTAssertEqualWithAccuracy(((const float *)pcm.bytes)[2234 * kChannels + ch], sample[ch], 0.00001);
        }
        if (!reference) reference = pcm;
        XCTAssertTrue([reference isEqualToData:pcm], @"variant %d", variant);
        XCTAssertTrue([file seekToFrame:1037 error:&error]);
        NSMutableData *rest = [NSMutableData data];
        XCTAssertTrue(VibeReadToEnd(file, rest, &error));
        NSUInteger skipped = 1037 * kChannels * sizeof(float);
        XCTAssertTrue([rest isEqualToData:[reference subdataWithRange:NSMakeRange(skipped, reference.length - skipped)]]);
        XCTAssertTrue([file seekToFrame:INT64_MAX error:&error]);
        XCTAssertEqual(file.framePosition, file.length);
        rest.length = 0;
        XCTAssertTrue(VibeReadToEnd(file, rest, &error));
        XCTAssertEqual(rest.length, 0u);
    }
}

// Each value is ffmpeg's, at a sample where the bug named beside it was worst.
- (void)testRareStreamsMatchTheReferenceDecode {
    static const struct { const char *name; unsigned channels, channel, frame; float value; } cases[] = {
        {"peak.dts", 1, 0, 565, 0.805805f},                // prediction without its limit
        {"odd-size.dts", 2, 1, 836, -0.007703f},           // an odd packet's last byte left unread
        {"crc-14bit.dts", 2, 1, 1062, 0.003020f},          // a 14-bit header with a CRC cut short
        {"loud-joint.dts", 3, 0, 437, 0.201484f},          // a joint band without its limit
        {"changing-bands.dts", 4, 1, 1284, 0.003039f},     // prediction from a band's old samples
    };
    for (size_t i = 0; i < sizeof cases / sizeof *cases; i++) {
        NSString *name = @(cases[i].name);
        AudioFileHandle *file = [self open:VibeDecodeFixture(@"DTS", name)];
        NSMutableData *pcm = [NSMutableData data];
        NSError *error = nil;
        XCTAssertTrue(file && VibeReadToEnd(file, pcm, &error), @"%@: %@", name, error);
        XCTAssertEqual(file.processingFormat.channelCount, cases[i].channels, @"%@", name);
        XCTAssertEqual(pcm.length, (NSUInteger)file.length * cases[i].channels * sizeof(float), @"%@", name);
        NSUInteger at = cases[i].frame * cases[i].channels + cases[i].channel;
        if (pcm.length <= at * sizeof(float)) continue;
        XCTAssertEqualWithAccuracy(((const float *)pcm.bytes)[at], cases[i].value, 0.00001, @"%@", name);
    }
}

- (void)testFixedSizeHDExtensionsLeaveTheCorePlayable {
    AudioFileHandle *file = [self open:[self streamWithExtensions:(const uint16_t[]){32, 32}]];
    XCTAssertEqual(file.fileFormat.streamDescription->mBytesPerPacket, kPacket + 32u);
    XCTAssertEqual(file.length, kPackets * kFrames);
    NSMutableData *pcm = [NSMutableData data];
    XCTAssertTrue(file && VibeReadToEnd(file, pcm, NULL));
    XCTAssertEqualObjects(pcm, VibeDecodeFile(VibeDecodeFixture(@"DTS", @"tones.dts")));
}

// Its packets do not start where a fixed size says, so its length would be wrong.
- (void)testHDExtensionsThatChangeSizeAreRefused {
    NSError *error = nil;
    NSURL *url = [self streamWithExtensions:(const uint16_t[]){32, 48}];
    XCTAssertNil([[AudioFileHandle alloc] initForReading:url error:&error]);
    XCTAssertNotNil(error);
}

- (void)testBadSecondPacketStopsBeforeItCanPlayAsPCM {
    NSMutableData *stream = [self tones];
    [stream resetBytesInRange:NSMakeRange(kPacket, 4)];
    NSError *error = nil;
    AudioFileHandle *file = [[AudioFileHandle alloc] initForReading:[self wavOf:stream] interleaved:YES error:&error];
    XCTAssertNotNil(file, @"%@", error);
    if (!file) return;
    AVAudioPCMBuffer *buffer = [[AVAudioPCMBuffer alloc] initWithPCMFormat:file.processingFormat frameCapacity:1024];
    XCTAssertFalse([file readIntoBuffer:buffer error:&error]);
    XCTAssertNotNil(error);
    XCTAssertEqual(buffer.frameLength, (AVAudioFrameCount)kFrames);
    XCTAssertEqual(file.framePosition, kFrames);
    XCTAssertTrue([file seekToFrame:0 error:NULL]);
}

- (void)testASeekPastADamagedPacketLands {
    NSMutableData *stream = [self tones];
    NSData *whole = VibeDecodeFile([self wavOf:stream]);
    [stream resetBytesInRange:NSMakeRange(3 * kPacket, 4)];
    AudioFileHandle *file = [self open:[self wavOf:stream]];
    XCTAssertFalse([file seekToFrame:3 * kFrames error:NULL]);
    XCTAssertTrue([file seekToFrame:9 * kFrames error:NULL]);
    NSMutableData *pcm = [NSMutableData data];
    XCTAssertTrue(file && VibeReadToEnd(file, pcm, NULL));
    NSUInteger skipped = 9 * kFrames * kChannels * sizeof(float);
    XCTAssertEqualObjects(pcm, [whole subdataWithRange:NSMakeRange(skipped, whole.length - skipped)]);
}

// A CD track's data runs to the end of its last sector.
- (void)testZerosAfterTheLastPacketEndTheAudio {
    NSMutableData *stream = [self tones];
    NSData *whole = VibeDecodeFile([self wavOf:stream]);
    [stream increaseLengthBy:2 * kPacket + 300];
    AudioFileHandle *file = [self open:[self wavOf:stream]];
    XCTAssertEqual(file.length, (kPackets + 2) * kFrames);
    NSMutableData *pcm = [NSMutableData data];
    NSError *error = nil;
    XCTAssertTrue(file && VibeReadToEnd(file, pcm, &error), @"%@", error);
    XCTAssertEqualObjects(pcm, whole);
    XCTAssertTrue([file seekToFrame:(kPackets + 1) * kFrames error:&error], @"%@", error);
    pcm.length = 0;
    XCTAssertTrue(file && VibeReadToEnd(file, pcm, &error), @"%@", error);
    XCTAssertEqual(pcm.length, 0u);
}

@end
