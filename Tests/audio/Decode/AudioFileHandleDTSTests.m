// The test signal has six distinct tones, encoded by DTS/make-fixture.sh.
#import <XCTest/XCTest.h>
#import "AudioFileFixtures.h"
#import "AudioFileHandle.h"

@interface AudioFileHandleDTSTests : XCTestCase
@end

@implementation AudioFileHandleDTSTests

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
    NSURL *raw = VibeDecodeFixture(@"DTS", @"tones.dts");
    NSData *stream = [NSData dataWithContentsOfURL:raw];
    XCTAssertEqual(stream.length, 12 * 1792u);
    NSURL *wav = [NSURL fileURLWithPath:[NSTemporaryDirectory() stringByAppendingPathComponent:
            [NSUUID.UUID.UUIDString stringByAppendingPathExtension:@"wav"]]];
    NSData *reference = nil;
    for (int variant = 0; variant < 5; variant++) {
        NSData *data = VibePackDTS(stream, variant > 2 ? 14 : 16, variant % 2);
        NSURL *url = variant ? VibeWriteWAV(wav, data, 44100, 2, 16, (uint32_t)data.length) : raw;
        NSError *error = nil;
        AudioFileHandle *file = [[AudioFileHandle alloc] initForReading:url error:&error];
        XCTAssertNotNil(file, @"variant %d: %@", variant, error);
        if (!file) continue;
        XCTAssertEqualObjects(file.decoderName, @"DTS Core");
        XCTAssertEqual(file.fileFormat.streamDescription->mFormatID, (AudioFormatID)'dtsc');
        XCTAssertEqual(file.processingFormat.sampleRate, 48000);
        XCTAssertEqual(file.processingFormat.channelCount, 6u);
        XCTAssertEqual(file.length, 6144);
        AVAudioPCMBuffer *buffer = [[AVAudioPCMBuffer alloc] initWithPCMFormat:file.processingFormat frameCapacity:6144];
        XCTAssertTrue([file readIntoBuffer:buffer error:&error], @"%@", error);
        XCTAssertEqual(buffer.frameLength, 6144u);
        if (buffer.frameLength != 6144 || file.processingFormat.channelCount != 6) continue;
        // Independent reference decode at a sample where all six speakers differ.
        const float sample[] = {0.202262f, -0.039115f, -0.237765f, -0.105967f, -0.176783f, 0.077266f};
        NSMutableData *pcm = [NSMutableData data];
        for (unsigned ch = 0; ch < 6; ch++) {
            XCTAssertEqualWithAccuracy(buffer.floatChannelData[ch][2234], sample[ch], 0.00001);
            [pcm appendBytes:buffer.floatChannelData[ch] length:6144 * sizeof(float)];
        }
        if (!reference) reference = pcm;
        XCTAssertTrue([reference isEqual:pcm]);
        XCTAssertTrue([file seekToFrame:1037 error:&error]);
        XCTAssertTrue([file readIntoBuffer:buffer error:&error]);
        XCTAssertEqual(buffer.frameLength, 6144u - 1037);
        const float *expected = reference.bytes;
        for (unsigned ch = 0; ch < 6; ch++) {
            XCTAssertEqual(memcmp(buffer.floatChannelData[ch], expected + ch * 6144 + 1037,
                                  buffer.frameLength * sizeof(float)), 0);
        }
        XCTAssertTrue([file seekToFrame:INT64_MAX error:&error]);
        XCTAssertEqual(file.framePosition, file.length);
        XCTAssertTrue([file readIntoBuffer:buffer error:&error]);
        XCTAssertEqual(buffer.frameLength, 0u);
    }
    [NSFileManager.defaultManager removeItemAtURL:wav error:NULL];
}

- (void)testLoudPredictedTonesKeepTheirPeaks {
    NSError *error = nil;
    AudioFileHandle *file = [[AudioFileHandle alloc] initForReading:VibeDecodeFixture(@"DTS", @"peak.dts") error:&error];
    XCTAssertNotNil(file, @"%@", error);
    if (!file) return;
    AVAudioPCMBuffer *buffer = [[AVAudioPCMBuffer alloc] initWithPCMFormat:file.processingFormat frameCapacity:1024];
    XCTAssertTrue([file readIntoBuffer:buffer error:&error], @"%@", error);
    XCTAssertEqual(buffer.frameLength, 1024u);
    // The reference decode gives 0.805805 here. Unlimited prediction gives 0.863883.
    if (buffer.frameLength == 1024) XCTAssertEqualWithAccuracy(buffer.floatChannelData[0][565], 0.805805f, 0.00001);
}

- (void)testFixedSizeHDExtensionsLeaveTheCorePlayable {
    NSData *core = [NSData dataWithContentsOfURL:VibeDecodeFixture(@"DTS", @"tones.dts")];
    NSMutableData *packets = [NSMutableData data];
    // A 16-byte extension header describes 32 bytes that the Core reader skips.
    uint8_t extension[32] = {0x64, 0x58, 0x20, 0x25, 0, 0x01, 0xe0, 0x03, 0xe0};
    for (NSUInteger i = 0; i + 1792 <= core.length; i += 1792) {
        [packets appendBytes:(const uint8_t *)core.bytes + i length:1792];
        [packets appendBytes:extension length:sizeof extension];
    }
    NSURL *url = [NSURL fileURLWithPath:[NSTemporaryDirectory() stringByAppendingPathComponent:
            [NSUUID.UUID.UUIDString stringByAppendingPathExtension:@"dts"]]];
    NSError *error = nil;
    XCTAssertTrue([packets writeToURL:url options:0 error:&error], @"%@", error);
    AudioFileHandle *file = [[AudioFileHandle alloc] initForReading:url error:&error];
    XCTAssertNotNil(file, @"%@", error);
    if (file) {
        XCTAssertEqual(file.fileFormat.streamDescription->mBytesPerPacket, 1824u);
        XCTAssertEqual(file.length, 6144);
        XCTAssertTrue([file seekToFrame:2234 error:&error], @"%@", error);
        AVAudioPCMBuffer *out = [[AVAudioPCMBuffer alloc] initWithPCMFormat:file.processingFormat frameCapacity:1];
        XCTAssertTrue([file readIntoBuffer:out error:&error], @"%@", error);
        XCTAssertEqual(out.frameLength, 1u);
        if (out.frameLength) XCTAssertEqualWithAccuracy(out.floatChannelData[0][0], 0.202262f, 0.00001);
    }
    [NSFileManager.defaultManager removeItemAtURL:url error:NULL];
}

- (void)testBadSecondPacketStopsBeforeItCanPlayAsPCM {
    NSMutableData *stream = [NSMutableData dataWithContentsOfURL:VibeDecodeFixture(@"DTS", @"tones.dts")];
    [stream resetBytesInRange:NSMakeRange(1792, 4)];
    NSURL *url = [NSURL fileURLWithPath:[NSTemporaryDirectory() stringByAppendingPathComponent:
            [NSUUID.UUID.UUIDString stringByAppendingPathExtension:@"wav"]]];
    XCTAssertNotNil(VibeWriteWAV(url, stream, 48000, 2, 16, (uint32_t)stream.length));
    NSError *error = nil;
    AudioFileHandle *file = [[AudioFileHandle alloc] initForReading:url interleaved:YES error:&error];
    XCTAssertNotNil(file, @"%@", error);
    if (file) {
        AVAudioPCMBuffer *buffer = [[AVAudioPCMBuffer alloc] initWithPCMFormat:file.processingFormat frameCapacity:1024];
        XCTAssertFalse([file readIntoBuffer:buffer error:&error]);
        XCTAssertNotNil(error);
        XCTAssertEqual(buffer.frameLength, 512u);
        XCTAssertEqual(file.framePosition, 512);
        XCTAssertTrue([file seekToFrame:0 error:NULL]);
    }
    [NSFileManager.defaultManager removeItemAtURL:url error:NULL];
}

@end
