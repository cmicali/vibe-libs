//
//  AudioFileHandleSACDTests.m
//  vibe-libs
//
//  DSD in a DSDIFF file, plain or DST, and in an SACD image. Each must decode
//  to the samples the same DSD gives in a DSF. Then the seeks, and damaged
//  and hostile files. The fixtures are made here (DSTFixtures.h).
//

#import <XCTest/XCTest.h>

#import "AudioFileHandle.h"
#import "AudioFileFixtures.h"
#import "DSFFixtures.h"
#import "DSTFixtures.h"
#import "VibeDSDIFF.h"
#import "VibeDST.h"
#import "VibeSACD.h"

@interface AudioFileHandleSACDTests : XCTestCase
@property (strong) NSURL *directory;
@end

@implementation AudioFileHandleSACDTests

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

- (AudioFileHandle *)open:(NSData *)data named:(NSString *)name {
    NSURL *url = [self.directory URLByAppendingPathComponent:name];
    XCTAssertTrue([data writeToURL:url atomically:NO]);
    return [[AudioFileHandle alloc] initForReading:url error:NULL];
}

- (NSData *)decode:(AudioFileHandle *)handle {
    NSMutableData *capture = [NSMutableData data];
    NSError *error = nil;
    XCTAssertTrue(VibeReadToEnd(handle, capture, &error), @"%@", error);
    return capture;
}

// A tone a channel, `frames` frames of 1/75 s at `multiple` times DSD64.
static VibeDSFSignal VibeSACDTones(void) {
    return ^double(uint32_t channel, double t) { return 0.4 * sin(2 * M_PI * (500 + 400 * channel) * t); };
}

static NSData *VibeInterleavedDSD(uint32_t channels, uint32_t multiple, size_t frames) {
    size_t bytes = frames * 4704 * multiple;
    NSMutableData *dsd = [NSMutableData dataWithLength:bytes * channels];
    uint8_t *plane = malloc(bytes);
    for (uint32_t c = 0; c < channels; c++) {
        VibeDSDModulate(VibeSACDTones(), c, 2822400.0 * multiple, bytes * 8, plane);
        for (size_t i = 0; i < bytes; i++) {
            ((uint8_t *)dsd.mutableBytes)[i * channels + c] = plane[i];
        }
    }
    free(plane);
    return dsd;
}

- (void)testADSDIFFFileDecodesAsTheSameDSDInADSF {
    // A DSF's channel types for the same speakers, in the same order.
    struct { uint32_t channels, type, multiple; } kinds[] = {{1, 1, 1}, {2, 2, 1}, {2, 2, 2}, {2, 2, 4}, {5, 6, 1}, {6, 7, 1}};
    for (size_t k = 0; k < sizeof kinds / sizeof kinds[0]; k++) {
        uint32_t channels = kinds[k].channels, multiple = kinds[k].multiple;
        const size_t frames = 9;
        NSData *dsd = VibeInterleavedDSD(channels, multiple, frames);
        AudioFileHandle *dsf = [self open:VibeDSFFile(kinds[k].type, multiple, NO, frames * 37632 * multiple, VibeSACDTones(), nil)
                                    named:@"same.dsf"];
        NSData *expected = [self decode:dsf];
        for (int dst = 0; dst < 2; dst++) {
            AudioFileHandle *handle = [self open:VibeDFFFile(dsd, channels, 2822400 * multiple, dst) named:@"same.dff"];
            XCTAssertNotNil(handle);
            XCTAssertEqualObjects(handle.decoderName, @"dsd");
            XCTAssertEqual(handle.dsdSampleRate, 2822400.0 * multiple);
            XCTAssertEqual(handle.length, dsf.length);
            XCTAssertEqualObjects(handle.processingFormat, dsf.processingFormat);
            XCTAssertEqualObjects([self decode:handle], expected, @"%u channels, %ux, DST %d", channels, multiple, dst);
        }
    }
}

- (void)testAnSACDImageDecodesAsTheSameDSDInADSF {
    const size_t frames = 24;
    for (NSNumber *count in @[@1, @2, @3, @4, @5, @6]) {
        uint32_t channels = count.unsignedIntValue;
        NSData *dsd = VibeInterleavedDSD(channels, 1, frames);
        AudioFileHandle *dsf = [self open:VibeDSFFile(channels < 5 ? channels : channels + 1, 1, NO, frames * 37632, VibeSACDTones(), nil)
                                    named:@"same.dsf"];
        NSData *expected = [self decode:dsf];
        for (int kind = 0; kind < 4; kind++) {
            AudioFileHandle *handle = [self open:VibeSACDImage(dsd, channels, kind & 1, @[@0, @8], @[@"A", @"B"],
                                                              kind & 2 ? 150 : 0, kind == 0 ? 0 : kind == 1 ? 6 : 12) named:@"disc.ISO"];
            XCTAssertNotNil(handle);
            XCTAssertEqual(handle.length, dsf.length);
            XCTAssertEqualObjects(handle.processingFormat, dsf.processingFormat);
            XCTAssertEqualObjects([self decode:handle], expected, @"%u channels, kind %d", channels, kind);
        }
    }
}

- (void)testASeekLandsOnTheSamplesAReadFromTheStartGives {
    const size_t frames = 40;
    NSData *dsd = VibeInterleavedDSD(2, 1, frames);
    NSArray<NSArray *> *files = @[@[@"plain.dff", VibeDFFFile(dsd, 2, 2822400, NO)], @[@"dst.dff", VibeDFFFile(dsd, 2, 2822400, YES)],
                                  @[@"plain.iso", VibeSACDImage(dsd, 2, NO, @[@0], @[@"A"], 0, NO)],
                                  @[@"dst.iso", VibeSACDImage(dsd, 2, YES, @[@0], @[@"A"], 150, NO)]];
    for (NSArray *file in files) {
        AudioFileHandle *handle = [self open:file[1] named:file[0]];
        NSData *all = [self decode:handle];
        AVAudioPCMBuffer *buffer = [[AVAudioPCMBuffer alloc] initWithPCMFormat:handle.processingFormat frameCapacity:3000];
        for (NSNumber *target in @[@50000, @0, @2351, @2352, @2353, @90000, @41000, @(handle.length - 100), @7]) {
            AVAudioFramePosition frame = target.longLongValue;
            NSError *error = nil;
            XCTAssertTrue([handle seekToFrame:frame error:&error], @"%@", error);
            XCTAssertTrue([handle readIntoBuffer:buffer frameCount:3000 error:&error], @"%@", error);
            XCTAssertEqual((SInt64)buffer.frameLength, MIN(3000, handle.length - frame));
            const float *expected = (const float *)all.bytes + frame * 2;
            BOOL same = YES;
            for (AVAudioFrameCount i = 0; i < buffer.frameLength * 2; i++) {
                float sample = buffer.format.isInterleaved ? buffer.floatChannelData[0][i] : buffer.floatChannelData[i % 2][i / 2];
                same &= sample == expected[i];
            }
            XCTAssertTrue(same, @"%@ at %@", file[0], target);
        }
    }
}

- (void)testAnImageOfAnotherDiscIsRefused {
    NSMutableData *image = [NSMutableData dataWithLength:600 * 2048];
    memcpy((char *)image.mutableBytes + 32769, "CD001", 5);
    XCTAssertNil([self open:image named:@"data.iso"]);
    XCTAssertNil([self open:[NSData dataWithBytes:"x" length:1] named:@"short.iso"]);
}

// A cut or changed file may lose sound. It must open or refuse, and read to
// the length it states, with every sample finite.
- (void)testDamagedFilesNeitherCrashNorHang {
    NSData *dsd = VibeInterleavedDSD(2, 1, 9);
    NSArray<NSArray *> *files = @[@[@"a.dff", VibeDFFFile(dsd, 2, 2822400, NO)], @[@"b.dff", VibeDFFFile(dsd, 2, 2822400, YES)],
                                  @[@"c.iso", VibeSACDImage(dsd, 2, NO, @[@0, @4], @[@"A", @"B"], 0, NO)],
                                  @[@"d.iso", VibeSACDImage(dsd, 2, YES, @[@0, @4], @[@"A", @"B"], 0, NO)]];
    srandom(7);
    NSUInteger opened = 0;
    for (NSArray *file in files) {
        NSData *whole = file[1];
        BOOL image = [file[0] hasSuffix:@"iso"];
        for (int round = 0; round < 120; round++) {
            NSMutableData *data = [whole mutableCopy];
            if (round % 4 == 0) {
                data.length = (NSUInteger)random() % whole.length;
            }
            uint8_t *bytes = data.mutableBytes;
            for (int change = 0; data.length && change < 1 + round % 12; change++) {
                // Half the changes land in the headers.
                NSUInteger base = image ? 510 * 2048 : 0, span = image ? 40 * 2048 : 400;
                NSUInteger at = random() & 1 ? base + (NSUInteger)random() % span : (NSUInteger)random() % data.length;
                if (at < data.length) {
                    bytes[at] = random() % 3 ? (uint8_t)random() : random() & 1 ? 0xFF : 0;
                }
            }
            AudioFileHandle *handle = [self open:data named:file[0]];
            if (!handle || handle.length > 10000000) {
                continue;
            }
            opened++;
            NSMutableData *pcm = [NSMutableData data];
            VibeReadToEnd(handle, pcm, NULL);
            const float *samples = pcm.bytes;
            for (NSUInteger i = 0; i < pcm.length / sizeof(float); i++) {
                if (!isfinite(samples[i])) {
                    XCTFail(@"%@ round %d gave a sample that is not finite", file[0], round);
                    break;
                }
            }
            [handle seekToFrame:handle.length / 2 error:NULL];
        }
    }
    XCTAssertGreaterThan(opened, 100u);
}

static float VibePeak(NSData *pcm) {
    float peak = 0;
    for (NSUInteger i = 0; i < pcm.length / sizeof(float); i++) peak = MAX(peak, fabsf(((const float *)pcm.bytes)[i]));
    return peak;
}

// A frame cut short is refused, not decoded on past its end to noise at full
// scale. A silent frame's code can end well before its samples do.
- (void)testACutDSTFrameIsSilence {
    NSData *dsd = VibeInterleavedDSD(2, 1, 9);
    NSData *whole = VibeDFFFile(dsd, 2, 2822400, YES);
    const float peak = VibePeak([self decode:[self open:whole named:@"whole.dff"]]);
    for (NSUInteger length = 1000; length < whole.length; length += 397) {
        AudioFileHandle *handle = [self open:[whole subdataWithRange:NSMakeRange(0, length)] named:@"cut.dff"];
        if (handle) XCTAssertLessThan(VibePeak([self decode:handle]), 1.5f * peak, @"cut to %lu", (unsigned long)length);
    }
    VibeDST *dst = VibeDSTCreate(2, 4704);
    uint8_t *out = malloc(2 * 4704);
    for (unsigned variant = 0; variant < 9; variant++) {
        NSData *frame = VibeDSTEncodeFrame((const uint8_t *)dsd.bytes + variant * 2 * 4704, 2, 4704, variant);
        XCTAssertTrue(VibeDSTDecodeFrame(dst, frame.bytes, frame.length, out));
        for (int part = 5; part < 10; part++) {
            XCTAssertFalse(VibeDSTDecodeFrame(dst, frame.bytes, frame.length * part / 10, out), @"variant %u, %d tenths", variant, part);
        }
    }
    NSMutableData *silence = [NSMutableData dataWithLength:2 * 4704];
    memset(silence.mutableBytes, 0x69, silence.length);
    NSData *frame = VibeDSTEncodeFrame(silence.bytes, 2, 4704, 0);
    NSUInteger kept = frame.length;
    while (kept && ((const uint8_t *)frame.bytes)[kept - 1] == 0) kept--;
    XCTAssertTrue(VibeDSTDecodeFrame(dst, frame.bytes, kept, out));
    XCTAssertEqual(memcmp(out, silence.bytes, silence.length), 0);
    free(out);
    VibeDSTFree(dst);
}

// Sound that stops partway through a frame ends in a run of hits, whose zeros
// the frame leaves out. However long the run, the frame is whole.
- (void)testADSTFrameThatFallsSilentIsWhole {
    NSData *dsd = VibeInterleavedDSD(2, 1, 2);
    VibeDST *dst = VibeDSTCreate(2, 4704);
    uint8_t *out = malloc(2 * 4704);
    for (NSUInteger stop = 400; stop < 4704; stop += 200) {
        NSMutableData *sound = [[dsd subdataWithRange:NSMakeRange(2 * 4704, 2 * 4704)] mutableCopy];
        memset((uint8_t *)sound.mutableBytes + 2 * stop, 0x69, 2 * (4704 - stop));
        for (unsigned variant = 0; variant < 6; variant++) {
            NSData *frame = VibeDSTEncodeFrame(sound.bytes, 2, 4704, variant);
            NSUInteger kept = frame.length;
            while (kept && ((const uint8_t *)frame.bytes)[kept - 1] == 0) kept--;
            XCTAssertTrue(VibeDSTDecodeFrame(dst, frame.bytes, kept, out), @"silent from %lu, variant %u", (unsigned long)stop, variant);
            XCTAssertEqual(memcmp(out, sound.bytes, sound.length), 0, @"silent from %lu, variant %u", (unsigned long)stop, variant);
        }
    }
    free(out);
    VibeDSTFree(dst);
}

typedef struct {
    const uint8_t *bytes;
    uint64_t length;
    int reads, failing; // the read that fails, counted from 1
} VibeFailingImage;

static ssize_t VibeFailingImageRead(void *user, uint64_t offset, void *buffer, size_t count) {
    VibeFailingImage *image = user;
    if (++image->reads == image->failing) return -1;
    count = offset < image->length ? (size_t)MIN(count, image->length - offset) : 0;
    memcpy(buffer, image->bytes + offset, count);
    return (ssize_t)count;
}

// A seek in an image whose read fails leaves nothing behind, whichever read it
// was. The frame that was next still reads as itself.
- (void)testAnImageReadsOnAfterAFailedSeek {
    NSData *data = VibeSACDImage(VibeInterleavedDSD(2, 1, 900), 2, NO, @[@0], @[@"A"], 0, 0);
    VibeFailingImage image = {.bytes = data.bytes, .length = data.length};
    VibeSACDArea *area = malloc(sizeof *area);
    XCTAssertTrue(VibeSACDOpen(VibeFailingImageRead, &image, image.length, area));
    uint8_t *expected = malloc(kVibeSACDMaxFrameBytes), *frame = malloc(kVibeSACDMaxFrameBytes);
    const ssize_t size = VibeSACDReadFrame(area, VibeFailingImageRead, &image, 101, expected);
    XCTAssertGreaterThan(size, 0);
    int failures = 0;
    for (uint32_t far = 300; far < 900; far += 7) {
        for (int failing = 1; ; failing++) {
            XCTAssertGreaterThan(VibeSACDReadFrame(area, VibeFailingImageRead, &image, 100, frame), 0);
            image.reads = 0;
            image.failing = failing;
            const ssize_t read = VibeSACDReadFrame(area, VibeFailingImageRead, &image, far, frame);
            image.failing = 0;
            if (read >= 0) break;
            failures++;
            XCTAssertEqual(VibeSACDReadFrame(area, VibeFailingImageRead, &image, 101, frame), size, @"to %u, read %d", far, failing);
            XCTAssertEqual(memcmp(frame, expected, (size_t)size), 0, @"to %u, read %d", far, failing);
        }
    }
    XCTAssertGreaterThan(failures, 100);
    free(frame);
    free(expected);
    free(area);
}

static int VibeZerosReads;
static ssize_t VibeZerosRead(void *user, uint64_t offset, void *buffer, size_t count) {
    VibeZerosReads++;
    memset(buffer, 0, count);
    return (ssize_t)count;
}

// A hole's zeros end the DST frames. They are not walked as empty chunks.
- (void)testAHoleInADSDIFFFileIsNotWalked {
    const VibeDFFInfo info = {.dataEnd = 64 << 20};
    uint64_t data = 0, next = 0;
    uint32_t size = 0;
    VibeZerosReads = 0;
    XCTAssertEqual(VibeDFFNextFrame(&info, VibeZerosRead, NULL, 0, &data, &size, &next), 0);
    XCTAssertLessThan(VibeZerosReads, 4);
}

// A read that fails, here in a file cut after its open, is an error and not
// silence. Nothing of it is kept, so the same seek plays once it reads again.
- (void)testAFailedReadIsReportedAndNotKept {
    NSData *dsd = VibeInterleavedDSD(2, 1, 40);
    NSArray<NSArray *> *files = @[@[@"plain.dff", VibeDFFFile(dsd, 2, 2822400, NO)], @[@"dst.dff", VibeDFFFile(dsd, 2, 2822400, YES)]];
    for (NSArray *file in files) {
        for (int dop = 0; dop < 2; dop++) {
            NSData *bytes = file[1];
            AudioFileHandle *handle = [self open:bytes named:file[0]];
            handle.deliversDoP = dop;
            NSData *all = [self decode:handle];
            const AVAudioFramePosition frame = handle.length * 3 / 4;
            AVAudioPCMBuffer *buffer = [[AVAudioPCMBuffer alloc] initWithPCMFormat:handle.processingFormat frameCapacity:2000];
            NSError *error = nil;
            // The DST frame offsets are known only as far as reads have walked, so a new handle walks into the cut.
            handle = [self open:bytes named:file[0]];
            handle.deliversDoP = dop;
            NSURL *url = [self.directory URLByAppendingPathComponent:file[0]];
            XCTAssertEqual(truncate(url.fileSystemRepresentation, (off_t)bytes.length / 3), 0);
            XCTAssertFalse([handle seekToFrame:frame error:&error] && [handle readIntoBuffer:buffer error:&error], @"%@ DoP %d", file[0], dop);
            XCTAssertEqual(buffer.frameLength, 0u, @"%@ DoP %d", file[0], dop);
            NSFileHandle *writer = [NSFileHandle fileHandleForWritingAtPath:url.path];
            [writer writeData:bytes];
            [writer closeFile];
            XCTAssertTrue([handle seekToFrame:frame error:&error] && [handle readIntoBuffer:buffer error:&error], @"%@ DoP %d: %@", file[0], dop, error);
            XCTAssertEqual(buffer.frameLength, 2000u);
            BOOL same = YES;
            for (AVAudioFrameCount i = 0; i < buffer.frameLength * 2; i++) {
                float sample = buffer.format.isInterleaved ? buffer.floatChannelData[0][i] : buffer.floatChannelData[i % 2][i / 2];
                same &= sample == ((const float *)all.bytes)[frame * 2 + i];
            }
            XCTAssertTrue(same, @"%@ DoP %d", file[0], dop);
        }
    }
}

// Any bytes at all, straight into the frame decoder.
- (void)testRandomDSTFramesStayInBounds {
    VibeDST *dst = VibeDSTCreate(6, 4704);
    uint8_t *out = malloc(6 * 4704);
    srandom(11);
    for (int round = 0; round < 3000; round++) {
        size_t size = (size_t)random() % 300;
        uint8_t *frame = malloc(size + 1);
        for (size_t i = 0; i < size; i++) frame[i] = (uint8_t)random();
        if (size) frame[0] = 0xF0 | (frame[0] & 0xF);
        VibeDSTDecodeFrame(dst, frame, size, out);
        free(frame);
    }
    free(out);
    VibeDSTFree(dst);
}

@end
