//
// The audio-open contract: AudioFileHandle's verdicts, facts, reads, cursor and
// descriptor ownership, and the stat-only NSURL check beside it.
//

#import <XCTest/XCTest.h>
#import <AVFoundation/AVFoundation.h>
#include <fcntl.h>
#include <sys/stat.h>
#include <unistd.h>

#import "AudioFileHandle.h"
#import "AudioFileHandle+Debug.h"
#import "AudioFileFixtures.h"
#import "NSURL+Emptiness.h"
#import "OggFixtures.h"
#include "dr_flac/dr_flac.h"

@interface AudioFileHandleTests : XCTestCase
@property (strong) NSURL *fixtureDirectory;
@end

@implementation AudioFileHandleTests

- (void)setUp {
    [super setUp];
    self.fixtureDirectory = [NSURL fileURLWithPath:[NSTemporaryDirectory()
            stringByAppendingPathComponent:NSUUID.UUID.UUIDString]
                                        isDirectory:YES];
    NSError *error = nil;
    XCTAssertTrue([NSFileManager.defaultManager createDirectoryAtURL:self.fixtureDirectory
                                          withIntermediateDirectories:YES
                                                           attributes:nil
                                                                error:&error], @"%@", error);
}

- (void)tearDown {
    [NSFileManager.defaultManager removeItemAtURL:self.fixtureDirectory error:nil];
    self.fixtureDirectory = nil;
    [super tearDown];
}

#pragma mark - Fixtures

// A 16-bit PCM WAV of `frames` frames, sample (n, c) = (n * 37 + c * 1000) % 20000 - 10000.
static int16_t VibeFixtureSample(uint32_t frame, uint32_t channel) {
    return (int16_t)(((int32_t)frame * 37 + (int32_t)channel * 1000) % 20000 - 10000);
}

- (NSURL *)writePCMNamed:(NSString *)name frames:(uint32_t)frames channels:(uint16_t)channels rate:(uint32_t)rate {
    NSMutableData *samples = [NSMutableData data];
    for (uint32_t frame = 0; frame < frames; frame++) {
        for (uint16_t channel = 0; channel < channels; channel++) {
            int16_t sample = VibeFixtureSample(frame, channel);
            [samples appendBytes:&sample length:2];
        }
    }
    NSURL *url = VibeWriteWAV([self.fixtureDirectory URLByAppendingPathComponent:name], samples, rate, channels, 16,
                              (uint32_t)samples.length);
    XCTAssertNotNil(url);
    return url;
}

// Silent MPEG-1 Layer III frames (320 kbps, 44.1 kHz, stereo) after a
// 1024-byte ID3v2.3 tag, with `gap` bytes between them that the tag does not
// declare — a defect taggers leave behind.
static NSData *VibeTaggedMP3WithGap(NSUInteger gap) {
    const uint8_t tag[10] = {'I', 'D', '3', 3, 0, 0, 0, 0, 8, 0};
    NSMutableData *bytes = [NSMutableData dataWithBytes:tag length:sizeof(tag)];
    [bytes increaseLengthBy:1024 + gap];
    const uint8_t header[4] = {0xFF, 0xFB, 0xE0, 0x00};
    for (int i = 0; i < 40; i++) {
        NSMutableData *frame = [NSMutableData dataWithLength:1044];
        [frame replaceBytesInRange:NSMakeRange(0, sizeof(header)) withBytes:header];
        [bytes appendData:frame];
    }
    return bytes;
}

static int VibeOpenDescriptorCount(void) {
    int count = 0, max = getdtablesize();
    for (int fd = 0; fd < max; fd++) {
        if (fcntl(fd, F_GETFD) != -1) {
            count++;
        }
    }
    return count;
}

// The process's descriptors open on this file.
static int VibeDescriptorsOpenOn(NSURL *url) {
    char resolved[PATH_MAX];
    if (!realpath(url.fileSystemRepresentation, resolved)) {
        return 0;
    }
    int count = 0, max = getdtablesize();
    for (int fd = 0; fd < max; fd++) {
        char open[PATH_MAX];
        if (fcntl(fd, F_GETPATH, open) == 0 && strcmp(open, resolved) == 0) {
            count++;
        }
    }
    return count;
}

- (AudioFileHandle *)open:(NSURL *)url {
    NSError *error = nil;
    AudioFileHandle *handle = [[AudioFileHandle alloc] initForReading:url error:&error];
    XCTAssertNotNil(handle, @"%@: %@", url.lastPathComponent, error);
    return handle;
}

#pragma mark - Verdicts

// How much of `samples`, `stride` apart, is a sine of `hertz`: its amplitude.
static double VibeAmplitude(const float *samples, NSUInteger stride, NSUInteger frames, double hertz, double rate) {
    double re = 0, im = 0;
    for (NSUInteger i = 0; i < frames; i++) {
        re += samples[i * stride] * cos(2 * M_PI * hertz * i / rate);
        im += samples[i * stride] * sin(2 * M_PI * hertz * i / rate);
    }
    return 2 * hypot(re, im) / frames;
}

// An MP4 whose edit list was trimmed keeps its priming and leaves fewer frames
// over at the end than Apple's decoder loses. Its length is still what decodes.
// macOS 26's decoder ignores the edit list, and decodes the whole file.
- (void)testATrimmedEAC3MP4StatesTheLengthItDecodes {
    NSMutableData *bytes = [[NSData dataWithContentsOfURL:VibeAC3Fixture(@"tones-eac3.mp4")] mutableCopy];
    uint8_t *at = bytes.mutableBytes;
    NSUInteger movie = [bytes rangeOfData:[NSData dataWithBytes:"mvhd" length:4] options:0 range:NSMakeRange(0, bytes.length)].location;
    NSUInteger edits = [bytes rangeOfData:[NSData dataWithBytes:"elst" length:4] options:0 range:NSMakeRange(0, bytes.length)].location;
    XCTAssertTrue(movie != NSNotFound && edits != NSNotFound);
    // The movie counts in the track's frames, for an edit exact to the frame.
    OSWriteBigInt32(at, movie + 16, 48000);
    OSWriteBigInt32(at, edits + 16, 256);
    for (NSNumber *over in @[@0, @32, @287, @288, @800]) {
        const uint32_t stated = 24576 - 256 - over.unsignedIntValue;
        OSWriteBigInt32(at, movie + 20, stated);
        OSWriteBigInt32(at, edits + 12, stated);
        NSURL *url = [self.fixtureDirectory URLByAppendingPathComponent:@"trimmed.mp4"];
        XCTAssertTrue([bytes writeToURL:url atomically:YES]);
        AudioFileHandle *file = [self open:url];
        XCTAssertEqual(file.leadingFrames, 256, @"%@ over", over);
        AVAudioFramePosition length = 24576 - 288;
        if (@available(macOS 27.0, *)) {
            length = stated - MAX(0, 288 - over.intValue);
        }
        XCTAssertEqual(file.length, length, @"%@ over", over);
        NSError *error = nil;
        AVAudioPCMBuffer *whole = [[AVAudioPCMBuffer alloc] initWithPCMFormat:file.processingFormat frameCapacity:48000];
        XCTAssertTrue([file readIntoBuffer:whole error:&error], @"%@ over: %@", over, error);
        XCTAssertEqual((AVAudioFramePosition)whole.frameLength, file.length, @"%@ over", over);
    }
}

// AC-3 and E-AC-3 are Apple's decode. Each channel is where the layout says,
// at the level it was encoded at, the length is what decodes, and a seek
// lands on its frame.
- (void)testAC3DecodesEachChannelInItsPlace {
    NSDictionary<NSNumber *, NSNumber *> *tones = @{
        @(kAudioChannelLabel_Left): @400, @(kAudioChannelLabel_Right): @500, @(kAudioChannelLabel_Center): @600,
        @(kAudioChannelLabel_LFEScreen): @70, @(kAudioChannelLabel_LeftSurround): @700, @(kAudioChannelLabel_RightSurround): @800,
    };
    for (NSString *name in @[@"tones.ac3", @"tones.eac3", @"tones-eac3.mp4"]) {
        NSError *error = nil;
        AudioFileHandle *file = [[AudioFileHandle alloc] initForReading:VibeAC3Fixture(name) error:&error];
        XCTAssertNotNil(file, @"%@: %@", name, error);
        if (!file) continue;
        XCTAssertEqualObjects(file.decoderName, @"apple", @"%@", name);
        XCTAssertEqual(file.fileFormat.streamDescription->mFormatID,
                       (UInt32)([name hasSuffix:@".ac3"] ? kAudioFormatAC3 : kAudioFormatEnhancedAC3), @"%@", name);
        XCTAssertEqual(file.leadingFrames, 256, @"%@", name);
        AVAudioPCMBuffer *whole = [[AVAudioPCMBuffer alloc] initWithPCMFormat:file.processingFormat frameCapacity:48000];
        XCTAssertTrue([file readIntoBuffer:whole error:&error], @"%@: %@", name, error);
        XCTAssertEqual((AVAudioFramePosition)whole.frameLength, file.length, @"%@", name);
        XCTAssertGreaterThan(file.length, 24000, @"%@", name);

        AudioFormatPropertyID property = kAudioFormatProperty_ChannelLayoutForTag;
        AudioChannelLayoutTag tag = file.processingFormat.channelLayout.layoutTag;
        UInt32 size = 0;
        XCTAssertEqual(AudioFormatGetPropertyInfo(property, sizeof tag, &tag, &size), noErr, @"%@", name);
        NSMutableData *bytes = [NSMutableData dataWithLength:size];
        AudioChannelLayout *layout = bytes.mutableBytes;
        XCTAssertEqual(AudioFormatGetProperty(property, sizeof tag, &tag, &size, layout), noErr, @"%@", name);
        XCTAssertEqual(layout->mNumberChannelDescriptions, 6u, @"%@", name);
        XCTAssertEqual(file.processingFormat.channelCount, 6u, @"%@", name);
        for (UInt32 channel = 0; channel < MIN(layout->mNumberChannelDescriptions, 6u); channel++) {
            AudioChannelLabel label = layout->mChannelDescriptions[channel].mChannelLabel;
            for (NSNumber *other in tones) {
                double amplitude = VibeAmplitude(whole.floatChannelData[channel] + 2400, 1, 19200, tones[other].doubleValue, 48000);
                XCTAssertEqualWithAccuracy(amplitude, other.unsignedIntValue == label ? 0.25 : 0, 0.01, @"%@ channel %u, %@ Hz", name, channel, tones[other]);
            }
        }

        AVAudioPCMBuffer *part = [[AVAudioPCMBuffer alloc] initWithPCMFormat:file.processingFormat frameCapacity:4096];
        for (NSNumber *at in @[@20000, @0, @1535, @1536, @1537, @7777]) {
            XCTAssertTrue([file seekToFrame:at.longLongValue error:&error] && [file readIntoBuffer:part error:&error], @"%@ at %@: %@", name, at, error);
            XCTAssertEqual(part.frameLength, 4096u, @"%@ at %@", name, at);
            float worst = 0;
            for (UInt32 channel = 0; channel < 6; channel++) {
                for (AVAudioFrameCount i = 0; i < part.frameLength; i++) {
                    worst = MAX(worst, fabsf(part.floatChannelData[channel][i] - whole.floatChannelData[channel][at.integerValue + i]));
                }
            }
            // The decoder dithers what the encoder left out, so two decodes differ a little.
            XCTAssertLessThan(worst, 0.001, @"%@ at %@", name, at);
        }
    }
}

// FLAC in Ogg decodes to the native file's samples, and a seek lands where
// the decode from the start does: with a page a frame, with a frame spread
// over pages that have no granule position, and with no stated length.
- (void)testFLACInOggIsTheFLACItHolds {
    NSError *error = nil;
    NSURL *folder = [[NSURL fileURLWithPath:NSTemporaryDirectory()] URLByAppendingPathComponent:NSUUID.UUID.UUIDString isDirectory:YES];
    [NSFileManager.defaultManager createDirectoryAtURL:folder withIntermediateDirectories:YES attributes:nil error:NULL];
    [self addTeardownBlock:^{ [NSFileManager.defaultManager removeItemAtURL:folder error:NULL]; }];
    NSURL *native = VibeWriteFixture([folder URLByAppendingPathComponent:@"native.flac"], VibeToneBuffer(200000, 44100, 2, AVAudioPCMFormatInt16), &error);
    XCTAssertNotNil(native, @"%@", error);
    AudioFileHandle *source = [[AudioFileHandle alloc] initForReading:native error:&error];
    AVAudioPCMBuffer *whole = [[AVAudioPCMBuffer alloc] initWithPCMFormat:source.processingFormat frameCapacity:200000];
    XCTAssertTrue([source readIntoBuffer:whole error:&error], @"%@", error);
    for (NSNumber *segments in @[@255, @3]) {
        for (NSNumber *stated in @[@YES, @NO]) {
            for (NSString *extension in @[@"oga", @"ogg", @"flac"]) {
                NSURL *url = [folder URLByAppendingPathComponent:[NSString stringWithFormat:@"%@-%@.%@", segments, stated, extension]];
                NSData *bytes = VibeOggFLAC([NSData dataWithContentsOfURL:native], segments.unsignedIntegerValue, stated.boolValue, @[]);
                XCTAssertTrue([bytes writeToURL:url atomically:YES]);
                NSString *name = url.lastPathComponent;
                AudioFileHandle *file = [[AudioFileHandle alloc] initForReading:url error:&error];
                XCTAssertEqualObjects(file.decoderName, @"dr_flac", @"%@: %@", name, error);
                XCTAssertEqual(file.length, 200000, @"%@", name);
                if (!file) continue;
                XCTAssertEqual(file.fileFormat.streamDescription->mFormatID, (UInt32)kAudioFormatFLAC, @"%@", name);
                AVAudioPCMBuffer *read = [[AVAudioPCMBuffer alloc] initWithPCMFormat:file.processingFormat frameCapacity:200000];
                for (NSNumber *at in @[@0, @199999, @1, @100000, @4095, @4096, @4097, @150001, @50000]) {
                    AVAudioFramePosition frame = at.longLongValue;
                    XCTAssertTrue([file seekToFrame:frame error:&error] && [file readIntoBuffer:read error:&error], @"%@ at %@: %@", name, at, error);
                    XCTAssertEqual(read.frameLength, (AVAudioFrameCount)(200000 - frame), @"%@ at %@", name, at);
                    for (int channel = 0; channel < 2; channel++) {
                        XCTAssertEqual(memcmp(read.floatChannelData[channel], whole.floatChannelData[channel] + frame, read.frameLength * sizeof(float)), 0, @"%@ at %@", name, at);
                    }
                }
            }
        }
    }
}

// A page whose checksum fails is lost, and silence takes its frames' place. A
// seek lands where the decode from the start does, whether the lost page is the
// first, which only the open reads, or one with audio.
- (void)testADamagedFLACInOggSeeksAsItPlays {
    NSError *error = nil;
    NSURL *native = VibeWriteFixture([self.fixtureDirectory URLByAppendingPathComponent:@"native.flac"], VibeToneBuffer(200000, 44100, 2, AVAudioPCMFormatInt16), &error);
    XCTAssertNotNil(native, @"%@", error);
    NSData *intact = VibeOggFLAC([NSData dataWithContentsOfURL:native], 255, YES, @[]);
    // STREAMINFO's MD5 ends the first page, at 78.
    for (NSNumber *damaged in @[@78, @(intact.length / 2)]) {
        NSMutableData *bytes = [intact mutableCopy];
        ((uint8_t *)bytes.mutableBytes)[damaged.unsignedIntegerValue] ^= 1;
        NSURL *url = [self.fixtureDirectory URLByAppendingPathComponent:@"damaged.oga"];
        XCTAssertTrue([bytes writeToURL:url atomically:YES]);
        AudioFileHandle *file = [[AudioFileHandle alloc] initForReading:url error:&error];
        XCTAssertNotNil(file, @"%@: %@", damaged, error);
        if (!file) continue;
        AVAudioPCMBuffer *whole = [[AVAudioPCMBuffer alloc] initWithPCMFormat:file.processingFormat frameCapacity:200000];
        XCTAssertTrue([file readIntoBuffer:whole error:&error], @"%@: %@", damaged, error);
        XCTAssertEqual(whole.frameLength, 200000u, @"%@", damaged);
        AVAudioPCMBuffer *read = [[AVAudioPCMBuffer alloc] initWithPCMFormat:file.processingFormat frameCapacity:6000];
        for (AVAudioFramePosition i = 0; i < 200; i++) {
            const AVAudioFramePosition frame = i * 77777 % 194000;
            XCTAssertTrue([file seekToFrame:frame error:&error] && [file readIntoBuffer:read error:&error], @"%@ at %lld: %@", damaged, frame, error);
            XCTAssertEqual(read.frameLength, 6000u, @"%@ at %lld", damaged, frame);
            XCTAssertEqual(memcmp(read.floatChannelData[0], whole.floatChannelData[0] + frame, read.frameLength * sizeof(float)), 0, @"%@ at %lld", damaged, frame);
            // Two seeks with no read between: the first can leave a silent frame, which the second must not step back from into another.
            const AVAudioFramePosition back = MAX(frame - 100, 0);
            XCTAssertTrue([file seekToFrame:frame error:&error] && [file seekToFrame:back error:&error] && [file readIntoBuffer:read error:&error], @"%@ back to %lld: %@", damaged, back, error);
            XCTAssertEqual(memcmp(read.floatChannelData[0], whole.floatChannelData[0] + back, read.frameLength * sizeof(float)), 0, @"%@ back to %lld", damaged, back);
        }
    }
}

typedef struct {
    const uint8_t *bytes;
    size_t length, at, read;
} VibeCountedBytes;

static size_t VibeCountedRead(void *user, void *out, size_t count) {
    VibeCountedBytes *source = user;
    count = MIN(count, source->length - source->at);
    memcpy(out, source->bytes + source->at, count);
    source->at += count;
    source->read += count;
    return count;
}

static drflac_bool32 VibeCountedSeek(void *user, int offset, drflac_seek_origin origin) {
    VibeCountedBytes *source = user;
    const int64_t from = origin == DRFLAC_SEEK_SET ? 0 : origin == DRFLAC_SEEK_CUR ? (int64_t)source->at : (int64_t)source->length;
    if (from + offset < 0 || from + offset > (int64_t)source->length) return DRFLAC_FALSE;
    source->at = (size_t)(from + offset);
    return DRFLAC_TRUE;
}

static drflac_bool32 VibeCountedTell(void *user, drflac_int64 *at) {
    *at = (drflac_int64)((VibeCountedBytes *)user)->at;
    return DRFLAC_TRUE;
}

// A seek into a lost page places its silence there. It does not decode the
// stream from its start, which takes seconds in a long file.
- (void)testASeekIntoALostOggPageReadsOnlyNearIt {
    NSError *error = nil;
    const drflac_uint64 frames = 12000000;
    NSURL *native = VibeWriteFixture([self.fixtureDirectory URLByAppendingPathComponent:@"native.flac"], VibeToneBuffer(frames, 44100, 2, AVAudioPCMFormatInt16), &error);
    XCTAssertNotNil(native, @"%@", error);
    NSMutableData *bytes = [VibeOggFLAC([NSData dataWithContentsOfURL:native], 255, YES, @[]) mutableCopy];
    ((uint8_t *)bytes.mutableBytes)[bytes.length * 9 / 10] ^= 1;
    VibeCountedBytes source = {.bytes = bytes.bytes, .length = bytes.length};
    drflac *decoder = drflac_open(VibeCountedRead, VibeCountedSeek, VibeCountedTell, &source, NULL);
    XCTAssertTrue(decoder != NULL);
    if (!decoder) return;
    int silent = 0;
    for (drflac_uint64 frame = frames * 88 / 100; frame < frames * 92 / 100; frame += 4096) {
        int16_t samples[64 * 2];
        source.read = 0;
        XCTAssertTrue(drflac_seek_to_pcm_frame(decoder, frame));
        XCTAssertEqual(drflac_read_pcm_frames_s16(decoder, 64, samples), 64u);
        XCTAssertLessThan(source.read, bytes.length / 2, @"at %llu", frame);
        BOOL zero = YES;
        for (int i = 0; i < 64 * 2; i++) zero &= samples[i] == 0;
        silent += zero;
    }
    XCTAssertGreaterThan(silent, 0);
    drflac_close(decoder);
}

// A stream too large to hold: a real head, then pages made as they are read.
typedef struct {
    CFDataRef head, page;
    int64_t pageIndex, pages, pageBytes, at;
} VibeMadePages;

static const int64_t kVibeMadePageFrames = 16384;

static int64_t VibeMadePagesLength(const VibeMadePages *source) {
    return CFDataGetLength(source->head) + source->pages * source->pageBytes;
}

static size_t VibeMadeRead(void *user, void *out, size_t count) {
    VibeMadePages *source = user;
    size_t done = 0;
    while (done < count && source->at < VibeMadePagesLength(source)) {
        CFDataRef from = source->head;
        int64_t inside = source->at;
        if (inside >= CFDataGetLength(source->head)) {
            const int64_t index = (inside - CFDataGetLength(source->head)) / source->pageBytes;
            inside = (inside - CFDataGetLength(source->head)) % source->pageBytes;
            if (index != source->pageIndex) {
                if (source->page) CFRelease(source->page);
                NSMutableData *lacing = [NSMutableData dataWithLength:255];
                memset(lacing.mutableBytes, 255, 254); // the last segment is empty, so the page ends a packet
                source->page = CFBridgingRetain(VibeOggPageOfSegments(lacing, [NSMutableData dataWithLength:254 * 255], 0,
                                                                     (index + 1) * kVibeMadePageFrames, (uint32_t)index + 100));
                source->pageIndex = index;
            }
            from = source->page;
        }
        const size_t span = MIN(count - done, (size_t)(CFDataGetLength(from) - inside));
        memcpy((uint8_t *)out + done, CFDataGetBytePtr(from) + inside, span);
        done += span;
        source->at += (int64_t)span;
    }
    return done;
}

static drflac_bool32 VibeMadeSeek(void *user, int offset, drflac_seek_origin origin) {
    VibeMadePages *source = user;
    const int64_t to = offset + (origin == DRFLAC_SEEK_SET ? 0 : origin == DRFLAC_SEEK_CUR ? source->at : VibeMadePagesLength(source));
    if (to < 0 || to > VibeMadePagesLength(source)) return DRFLAC_FALSE;
    source->at = to;
    return DRFLAC_TRUE;
}

static drflac_bool32 VibeMadeTell(void *user, drflac_int64 *at) {
    *at = ((VibeMadePages *)user)->at;
    return DRFLAC_TRUE;
}

// A seek past 2 GB takes two steps, and the page it finds is placed where it
// is. An unstated length is then the last page's.
- (void)testAnOggFLACPastTwoGigabytesHasItsWholeLength {
    NSError *error = nil;
    NSURL *native = VibeWriteFixture([self.fixtureDirectory URLByAppendingPathComponent:@"native.flac"], VibeToneBuffer(8192, 44100, 2, AVAudioPCMFormatInt16), &error);
    XCTAssertNotNil(native, @"%@", error);
    NSData *head = VibeOggFLAC([NSData dataWithContentsOfURL:native], 255, NO, @[]);
    VibeMadePages source = {.head = (__bridge CFDataRef)head, .pageIndex = -1, .pageBytes = 27 + 255 + 254 * 255};
    for (NSNumber *gigabytes in @[@1, @3, @5]) {
        source.pages = gigabytes.longLongValue * (1LL << 30) / source.pageBytes;
        source.at = 0;
        drflac *decoder = drflac_open(VibeMadeRead, VibeMadeSeek, VibeMadeTell, &source, NULL);
        XCTAssertTrue(decoder != NULL);
        if (!decoder) continue;
        XCTAssertEqual(decoder->totalPCMFrameCount, (drflac_uint64)(source.pages * kVibeMadePageFrames), @"%@ GB", gigabytes);
        drflac_close(decoder);
    }
    if (source.page) CFRelease(source.page);
}

- (void)testLegacyWavPackInRIFFIsRefused {
    for (uint8_t version = 1; version <= 3; version++) {
        const uint8_t header[] = {'w', 'v', 'p', 'k', 28, 0, 0, 0, version, 0};
        NSMutableData *payload = [NSMutableData dataWithBytes:header length:sizeof header];
        [payload increaseLengthBy:54];
        NSString *name = [NSString stringWithFormat:@"legacy-%u.%@", (unsigned)version, version == 3 ? @"wav" : @"wv"];
        NSURL *url = VibeWriteWAV([self.fixtureDirectory URLByAppendingPathComponent:name], payload, 44100, 2, 16, 64);
        XCTAssertNotNil(url);
        NSError *error = nil;
        XCTAssertNil([[AudioFileHandle alloc] initForReading:url error:&error]);
        XCTAssertEqualObjects(error.domain, NSOSStatusErrorDomain);
        XCTAssertEqual(error.code, kAudioFileUnsupportedDataFormatError);
    }
}

- (void)testDTSInStereoPCMWAVIsRefused {
    // The same DTS core frame header in 14- and 16-bit words, in both byte orders.
    const uint8_t headers[][10] = {
        {0xff, 0x1f, 0x00, 0xe8, 0xf1, 0x07, 0xdf, 0xfc, 0x98, 0xfc},
        {0x1f, 0xff, 0xe8, 0x00, 0x07, 0xf1, 0xfc, 0xdf, 0xfc, 0x98},
        {0xfe, 0x7f, 0x01, 0x80, 0x7c, 0xfc, 0xf2, 0xdf, 0xc0, 0x62},
        {0x7f, 0xfe, 0x80, 0x01, 0xfc, 0x7c, 0xdf, 0xf2, 0x62, 0xc0},
    };
    for (NSUInteger i = 0; i < sizeof headers / sizeof headers[0]; i++) {
        NSMutableData *payload = [NSMutableData dataWithLength:4096];
        [payload replaceBytesInRange:NSMakeRange(0, sizeof headers[i]) withBytes:headers[i]];
        NSURL *url = VibeWriteWAV([self.fixtureDirectory URLByAppendingPathComponent:@"track.wav"],
                                  payload, 44100, 2, 16, (uint32_t)payload.length);
        XCTAssertNotNil(url);
        NSError *error = nil;
        XCTAssertNil([[AudioFileHandle alloc] initForReading:url error:&error], @"header %lu", (unsigned long)i);
        XCTAssertEqual(error.code, kAudioFileUnsupportedDataFormatError);
    }
}

- (void)testDTSMagicWithoutTheSyncExtensionStillPlaysAsPCM {
    const uint8_t samples[] = {0xff, 0x1f, 0x00, 0xe8, 0, 0, 0, 0, 0, 0, 0, 0};
    NSURL *url = VibeWriteWAV([self.fixtureDirectory URLByAppendingPathComponent:@"DTS.wav"],
                              [NSData dataWithBytes:samples length:sizeof samples], 44100, 2, 16, sizeof samples);
    XCTAssertEqual([self open:url].length, 3);
}

- (void)testMissingPathIsRefusedWithAPOSIXError {
    NSURL *url = [self.fixtureDirectory URLByAppendingPathComponent:@"missing.wav"];
    NSError *error = nil;
    XCTAssertNil([[AudioFileHandle alloc] initForReading:url error:&error]);
    XCTAssertEqualObjects(error.domain, NSPOSIXErrorDomain);
    XCTAssertFalse(url.isEmptyOrDirectory, @"unstattable is not empty: the open reports why");
}

- (void)testEmptyFileIsRefused {
    NSURL *url = [self.fixtureDirectory URLByAppendingPathComponent:@"empty.wav"];
    XCTAssertTrue([NSData.data writeToURL:url atomically:YES]);
    NSError *error = nil;
    XCTAssertNil([[AudioFileHandle alloc] initForReading:url error:&error]);
    XCTAssertEqualObjects(error.domain, NSOSStatusErrorDomain);
    XCTAssertTrue(url.isEmptyOrDirectory);
}

- (void)testDirectoryIsRefused {
    NSURL *url = [self.fixtureDirectory URLByAppendingPathComponent:@"folder" isDirectory:YES];
    NSError *error = nil;
    XCTAssertTrue([NSFileManager.defaultManager createDirectoryAtURL:url
                                          withIntermediateDirectories:NO
                                                           attributes:nil
                                                                error:&error], @"%@", error);
    XCTAssertNil([[AudioFileHandle alloc] initForReading:url error:&error]);
    XCTAssertTrue(url.isEmptyOrDirectory);
}

// A FIFO with no writer blocks a plain open forever; the handle must refuse
// it at once, or a queued open worker is stranded until a writer appears.
- (void)testAWriterlessFIFOIsRefusedWithoutBlocking {
    NSURL *url = [self.fixtureDirectory URLByAppendingPathComponent:@"pipe.wav"];
    XCTAssertEqual(mkfifo(url.fileSystemRepresentation, 0600), 0, @"mkfifo: %s", strerror(errno));
    XCTestExpectation *returned = [self expectationWithDescription:@"open returned"];
    __block NSError *error = nil;
    __block AudioFileHandle *handle = nil;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        handle = [[AudioFileHandle alloc] initForReading:url error:&error];
        [returned fulfill];
    });
    [self waitForExpectations:@[returned] timeout:VIBE_TEST_HANG_TIMEOUT];
    XCTAssertNil(handle);
    XCTAssertEqualObjects(error.domain, NSOSStatusErrorDomain);
}

- (void)testInvalidAudioIsRefused {
    NSURL *url = [self.fixtureDirectory URLByAppendingPathComponent:@"invalid.wav"];
    XCTAssertTrue([[@"not audio" dataUsingEncoding:NSUTF8StringEncoding] writeToURL:url atomically:YES]);
    NSError *error = nil;
    XCTAssertNil([[AudioFileHandle alloc] initForReading:url error:&error]);
    XCTAssertEqualObjects(error.domain, NSOSStatusErrorDomain);
}

- (void)testNonAudioNamedAsMP3IsRefused {
    NSURL *url = [self.fixtureDirectory URLByAppendingPathComponent:@"invalid.mp3"];
    XCTAssertTrue([[@"not audio" dataUsingEncoding:NSUTF8StringEncoding] writeToURL:url atomically:YES]);
    XCTAssertNil([[AudioFileHandle alloc] initForReading:url error:NULL]);
}

// An ID3v2 tag of `size` zero bytes, with a footer when `flags` say so, then
// `next`: the start of a second tag.
static NSData *VibeID3TagWithFlagsThen(uint8_t version, uint8_t flags, NSUInteger size, NSData *next) {
    const uint8_t header[10] = {'I', 'D', '3', version, 0, flags, 0, 0, (uint8_t)(size >> 7 & 0x7F), (uint8_t)(size & 0x7F)};
    NSMutableData *bytes = [NSMutableData dataWithBytes:header length:sizeof header];
    [bytes increaseLengthBy:size + (flags & 0x10 ? 10 : 0)];
    [bytes appendData:next];
    return bytes;
}

static NSData *VibeID3TagThen(NSUInteger size, NSData *next) {
    return VibeID3TagWithFlagsThen(4, 0, size, next);
}

// CoreAudio's MPEG reader never returns on a second tag whose header is cut
// short or has a version of 0xFF, whatever the extension (AudioFileHandle.m).
- (void)testAnID3TagThatWouldHangCoreAudioIsRefused {
    NSData *cut = [NSData dataWithBytes:"ID3" length:3];
    NSData *versionFF = [NSData dataWithBytes:"ID3\xFF\x00\x00\x00\x00\x00\x10" length:10];
    NSData *revisionFF = [NSData dataWithBytes:"ID3\x04\xFF\x00\x00\x00\x00\x10" length:10];
    // CoreAudio counts a footer in v2.3 too, though there 0x10 is the experimental bit.
    NSDictionary<NSString *, NSData *> *files = @{
        @"cut.mp3": VibeID3TagThen(474, cut),
        @"cut.wav": VibeID3TagThen(474, cut),
        @"version.mp3": VibeID3TagThen(100, versionFF),
        @"revision.mp3": VibeID3TagThen(100, revisionFF),
        @"footer-v24.mp3": VibeID3TagWithFlagsThen(4, 0x10, 100, cut),
        @"footer-v23.mp3": VibeID3TagWithFlagsThen(3, 0x10, 100, cut),
    };
    for (NSString *name in files) {
        NSURL *url = [self.fixtureDirectory URLByAppendingPathComponent:name];
        XCTAssertTrue([files[name] writeToURL:url atomically:YES]);
        XCTestExpectation *returned = [self expectationWithDescription:name];
        __block AudioFileHandle *handle = nil;
        __block NSError *error = nil;
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            handle = [[AudioFileHandle alloc] initParserForReading:url error:&error];
            [returned fulfill];
        });
        [self waitForExpectations:@[returned] timeout:VIBE_TEST_HANG_TIMEOUT];
        XCTAssertNil(handle, @"%@", name);
        XCTAssertEqualObjects(error.domain, NSOSStatusErrorDomain, @"%@", name);
    }
}

- (void)testAnMP3WithTwoID3TagsStillOpensInCoreAudio {
    NSURL *url = [self.fixtureDirectory URLByAppendingPathComponent:@"two-tags.mp3"];
    XCTAssertTrue([VibeID3TagThen(16, VibeTaggedMP3WithGap(0)) writeToURL:url atomically:YES]);
    NSError *error = nil;
    AudioFileHandle *handle = [[AudioFileHandle alloc] initParserForReading:url error:&error];
    XCTAssertNotNil(handle, @"%@", error);
    AudioStreamBasicDescription format = {0};
    UInt32 size = sizeof format;
    XCTAssertEqual(AudioFileGetProperty(handle.parser, kAudioFilePropertyDataFormat, &size, &format), noErr);
    XCTAssertEqual(format.mFormatID, kAudioFormatMPEGLayer3);
}

// CoreAudio's own open plays this file but sniffing alone refuses it, so the
// hinted parse comes first.
- (void)testMP3WithUndeclaredBytesAfterItsTagIsAccepted {
    NSURL *url = [self.fixtureDirectory URLByAppendingPathComponent:@"gap.mp3"];
    XCTAssertTrue([VibeTaggedMP3WithGap(1000) writeToURL:url atomically:YES]);
    AudioFileHandle *handle = [self open:url];
    XCTAssertEqual(handle.fileFormat.streamDescription->mFormatID, kAudioFormatMPEGLayer3);
    XCTAssertEqual(handle.length, (AVAudioFramePosition)40 * 1152);
    AVAudioPCMBuffer *buffer = [[AVAudioPCMBuffer alloc] initWithPCMFormat:handle.processingFormat
                                                             frameCapacity:(AVAudioFrameCount)handle.length + 1024];
    NSError *error = nil;
    XCTAssertTrue([handle readIntoBuffer:buffer error:&error], @"%@", error);
    XCTAssertEqual(buffer.frameLength, (AVAudioFrameCount)handle.length, @"the read runs to the declared end");
}

- (void)testALayerIFileIsDrMP3s {
    NSURL *url = [self.fixtureDirectory URLByAppendingPathComponent:@"silence.mp1"];
    XCTAssertTrue([VibeMP1OfSilence(200) writeToURL:url atomically:YES]);
    AudioFileHandle *handle = [self open:url];
    XCTAssertEqual(handle.fileFormat.streamDescription->mFormatID, kAudioFormatMPEGLayer1);
    XCTAssertEqualObjects(handle.decoderName, @"dr_mp3");
    XCTAssertEqual(handle.length, (AVAudioFramePosition)200 * 384);
    XCTAssertEqual(VibeDecodeFile(url).length, (NSUInteger)200 * 384 * 2 * sizeof(float));
}

// CoreAudio reads AU. Each coding is the WAV of the same samples, with or
// without a stated size, and a seek lands on the same ones.
- (void)testAnAUFileDecodesAsTheWAVOfItsSamples {
    const NSUInteger frames = 30000;
    NSMutableData *little = [NSMutableData dataWithLength:frames * 4], *big = [little mutableCopy];
    NSMutableData *floats = [NSMutableData dataWithLength:frames * 8];
    for (NSUInteger i = 0; i < frames * 2; i++) {
        int16_t sample = (int16_t)(i * 7919);
        ((int16_t *)little.mutableBytes)[i] = sample;
        ((uint16_t *)big.mutableBytes)[i] = CFSwapInt16HostToBig((uint16_t)sample);
        ((CFSwappedFloat32 *)floats.mutableBytes)[i] = CFConvertFloat32HostToSwapped(sample / 32768.0f);
    }
    NSData *expected = VibeDecodeFile(VibeWriteWAV([self.fixtureDirectory URLByAppendingPathComponent:@"same.wav"], little, 44100, 2, 16, 0));
    XCTAssertEqual(expected.length, frames * 2 * sizeof(float));
    for (NSString *name in @[@"pcm.au", @"pcm.snd", @"unstated.au", @"float.au"]) {
        BOOL isFloat = [name isEqualToString:@"float.au"];
        NSURL *url = [self.fixtureDirectory URLByAppendingPathComponent:name];
        NSData *file = VibeAUFile(isFloat ? floats : big, isFloat ? 6 : 3, ![name isEqualToString:@"unstated.au"]);
        XCTAssertTrue([file writeToURL:url atomically:YES]);
        AudioFileHandle *handle = [self open:url];
        XCTAssertEqual(handle.length, (AVAudioFramePosition)frames, @"%@", name);
        XCTAssertEqualObjects(VibeDecodeFile(url), expected, @"%@", name);
        AVAudioPCMBuffer *buffer = [[AVAudioPCMBuffer alloc] initWithPCMFormat:handle.processingFormat frameCapacity:500];
        XCTAssertTrue([handle seekToFrame:12345 error:NULL]);
        XCTAssertTrue([handle readIntoBuffer:buffer frameCount:500 error:NULL]);
        NSMutableData *read = [NSMutableData data];
        VibeAppendPCM(read, buffer);
        XCTAssertEqualObjects(read, [expected subdataWithRange:NSMakeRange(12345 * 8, 500 * 8)], @"%@", name);
    }
}

// `bytes` with zeros over `frames` 1,044-byte frames from frame `first`,
// starting 500 bytes into the frame before them, as a download leaves where
// a block never arrived.
static NSData *VibeMP3WithZeros(NSData *bytes, NSUInteger first, NSUInteger frames) {
    NSMutableData *holed = [bytes mutableCopy];
    [holed resetBytesInRange:NSMakeRange(first * 1044 - 544, frames * 1044)];
    return holed;
}

- (AVAudioFramePosition)framesReadToTheEndOf:(AudioFileHandle *)handle {
    AVAudioFramePosition start = handle.framePosition;
    NSError *error = nil;
    XCTAssertTrue(VibeReadToEnd(handle, [NSMutableData data], &error), @"%@", error);
    return handle.framePosition - start;
}

// VibeMP3WithInfoFrame's Info frame with a LAME tag after its two fields, naming `encoder` and a
// priming of `delay`, and with its CRC over the frame's first 86 bytes, broken when asked.
static NSData *VibeMP3WithLAMETag(const char *encoder, uint16_t delay, BOOL goodCRC) {
    NSMutableData *bytes = [VibeMP3WithInfoFrame(100, NO) mutableCopy];
    uint8_t *tag = (uint8_t *)bytes.mutableBytes + 52;
    memcpy(tag, encoder, MIN(strlen(encoder), (size_t)9));
    tag[21] = (uint8_t)(delay >> 4);
    tag[22] = (uint8_t)((delay & 0xF) << 4);
    uint16_t crc = 0;
    for (int i = 0; i < 86; i++) {
        crc ^= ((const uint8_t *)bytes.bytes)[i];
        for (int bit = 0; bit < 8; bit++) crc = crc & 1 ? (uint16_t)(crc >> 1 ^ 0xA001) : (uint16_t)(crc >> 1);
    }
    if (!goodCRC) crc ^= 0xFFFF;
    tag[34] = (uint8_t)(crc >> 8);
    tag[35] = (uint8_t)crc;
    return bytes;
}

- (AudioFileHandle *)openBytes:(NSData *)bytes named:(NSString *)name {
    NSURL *url = [self.fixtureDirectory URLByAppendingPathComponent:name];
    XCTAssertTrue([bytes writeToURL:url atomically:YES]);
    return [self open:url];
}

// The facts of where a file's time starts: what the decode drops before frame 0, and the MPEG
// header frame with the encoder its LAME tag names when the tag's CRC holds.
- (void)testAnMP3StatesItsLeadingFramesAndItsHeaderFrame {
    AudioFileHandle *lame = [self openBytes:VibeMP3WithLAMETag("LAME3.99r", 576, YES) named:@"lame.mp3"];
    XCTAssertEqual(lame.leadingFrames, 576 + 529, @"the tag's priming and the decoder's delay");
    XCTAssertEqual(lame.headerFrameLength, 1152u);
    XCTAssertEqualObjects(lame.headerFrameEncoder, @"LAME3.99r");
    XCTAssertEqual(lame.length, 100 * 1152 - 576, @"the decode drops the priming");

    AudioFileHandle *broken = [self openBytes:VibeMP3WithLAMETag("LAME3.99r", 576, NO) named:@"crc.mp3"];
    XCTAssertEqual(broken.leadingFrames, 576 + 529, @"the decode takes the priming whatever the CRC");
    XCTAssertEqual(broken.headerFrameLength, 1152u);
    XCTAssertNil(broken.headerFrameEncoder, @"a tag whose CRC fails names no encoder");

    AudioFileHandle *ffmpeg = [self openBytes:VibeMP3WithLAMETag("Lavc59.18", 576, YES) named:@"lavc.mp3"];
    XCTAssertEqualObjects(ffmpeg.headerFrameEncoder, @"Lavc59.18");

    AudioFileHandle *info = [self openBytes:VibeMP3WithInfoFrame(100, NO) named:@"info.mp3"];
    XCTAssertEqual(info.leadingFrames, 529, @"no tag states a priming");
    XCTAssertEqual(info.headerFrameLength, 1152u);
    XCTAssertNil(info.headerFrameEncoder);

    AudioFileHandle *bare = [self openBytes:VibeMP3WithoutVBRHeader(100, 48000, ^uint8_t(uint32_t frame) { return 9; })
                                      named:@"bare.mp3"];
    XCTAssertEqual(bare.leadingFrames, 529);
    XCTAssertEqual(bare.headerFrameLength, 0u, @"no header frame");
    XCTAssertNil(bare.headerFrameEncoder);
}

- (void)testPCMHasNoLeadingFramesAndAACHasItsPackets {
    NSError *error = nil;
    NSURL *wav = VibeWriteFixture([self.fixtureDirectory URLByAppendingPathComponent:@"tone.wav"],
                                  VibeToneBuffer(4410, 44100, 2, AVAudioPCMFormatInt16), &error);
    XCTAssertNotNil(wav, @"%@", error);
    AudioFileHandle *pcm = [self open:wav];
    XCTAssertEqual(pcm.leadingFrames, 0);
    XCTAssertEqual(pcm.headerFrameLength, 0u);

    NSURL *m4a = [self.fixtureDirectory URLByAppendingPathComponent:@"tone.m4a"];
    @autoreleasepool {
        AVAudioFile *file = [[AVAudioFile alloc] initForWriting:m4a
                                                       settings:@{AVFormatIDKey: @(kAudioFormatMPEG4AAC), AVSampleRateKey: @44100,
                                                                  AVNumberOfChannelsKey: @2}
                                                   commonFormat:AVAudioPCMFormatInt16 interleaved:YES error:&error];
        XCTAssertTrue([file writeFromBuffer:VibeToneBuffer(22050, 44100, 2, AVAudioPCMFormatInt16) error:&error], @"%@", error);
    }
    AudioFileHandle *aac = [self open:m4a];
    AudioFilePacketTableInfo table = {0};
    UInt32 size = sizeof(table);
    XCTAssertEqual(AudioFileGetProperty(aac.parser, kAudioFilePropertyPacketTableInfo, &size, &table), noErr);
    XCTAssertGreaterThan(table.mPrimingFrames, 0, @"Apple's encoder primes");
    XCTAssertEqual(aac.leadingFrames, table.mPrimingFrames, @"the packet table's priming, which the decode drops");
    XCTAssertEqual(aac.length, 22050);
    XCTAssertEqual(aac.headerFrameLength, 0u);
}

// A hole longer than the walk's span once ended the stream: a song with one
// played to the hole and stopped, under a length that counted every frame.
- (void)testAnMP3WithAHoleOfZerosPlaysThroughItAsSilence {
    NSData *whole = VibeMP3WithInfoFrame(1000, YES);
    NSURL *url = [self.fixtureDirectory URLByAppendingPathComponent:@"hole.mp3"];
    // 200 frames, 208,800 bytes, from the 100th frame after the Info frame.
    XCTAssertTrue([VibeMP3WithZeros(whole, 101, 200) writeToURL:url atomically:YES]);
    AudioFileHandle *handle = [self open:url];
    XCTAssertEqual(handle.length, (AVAudioFramePosition)1000 * 1152, @"the Info frame's count stands");
    XCTAssertEqual([self framesReadToTheEndOf:handle], handle.length, @"the reads cross the hole");

    // A seek into the hole, and one past it, read on to the end.
    for (NSNumber *packet in @[@150, @400]) {
        AVAudioFramePosition target = packet.longLongValue * 1152 + 7;
        NSError *error = nil;
        XCTAssertTrue([handle seekToFrame:target error:&error], @"%@", error);
        XCTAssertEqual([self framesReadToTheEndOf:handle], handle.length - target, @"from packet %@", packet);
    }
}

// With no count stated, the walk counts the packets damage took itself, so
// the frames after it keep their place in the song, whether the damage is a
// long hole or ten frames. Once, damage within the walk's span was passed
// over, and the stream ended that much short of a stated length.
- (void)testAnUncountedMP3CountsThePacketsDamageTook {
    [self assertUncountedMP3KeepsItsLengthNamed:@"hole.mp3" withZerosOverFrames:200];
    [self assertUncountedMP3KeepsItsLengthNamed:@"damage.mp3" withZerosOverFrames:10];
    [self assertUncountedMP3KeepsItsLengthNamed:@"one-frame.mp3" withZerosOverFrames:1];
}

- (void)assertUncountedMP3KeepsItsLengthNamed:(NSString *)name withZerosOverFrames:(NSUInteger)frames {
    NSData *whole = VibeMP3WithoutVBRHeader(1000, 44100, ^uint8_t(uint32_t frame) { return 14; });
    NSURL *url = [self.fixtureDirectory URLByAppendingPathComponent:name];
    XCTAssertTrue([VibeMP3WithZeros(whole, 100, frames) writeToURL:url atomically:YES]);
    AudioFileHandle *handle = [self open:url];
    XCTAssertEqual(handle.length, (AVAudioFramePosition)1000 * 1152, @"%@", name);
    XCTAssertEqual([self framesReadToTheEndOf:handle], handle.length, @"%@", name);
}

// Bytes between frames that held no audio add no silence: the tags two files
// joined keep there, each skipped by the length it states, and stray bytes
// short of half a frame. Zeros after the tags are damage as any are.
- (void)testTagsAndStrayBytesBetweenFramesAddNoSilence {
    NSData *half = VibeMP3WithoutVBRHeader(100, 44100, ^uint8_t(uint32_t frame) { return 14; });
    NSMutableData *id3v1 = [NSMutableData dataWithBytes:"TAG" length:3];
    [id3v1 increaseLengthBy:125];
    NSData *id3v2 = VibeID3v2Tag(3, 0, [NSMutableData dataWithLength:5000]);
    NSMutableData *ape = [NSMutableData dataWithBytes:"APETAGEX" length:8];
    [ape increaseLengthBy:24 + 3000];
    ((uint8_t *)ape.mutableBytes)[12] = 3000 & 0xFF;
    ((uint8_t *)ape.mutableBytes)[13] = 3000 >> 8;
    NSMutableData *joined = [id3v1 mutableCopy], *damaged = [id3v2 mutableCopy];
    [joined appendData:id3v2];
    [damaged increaseLengthBy:10 * 1044];
    NSDictionary<NSString *, NSArray *> *between = @{
        @"id3v2.mp3": @[id3v2, @200],
        @"id3v1-then-id3v2.mp3": @[joined, @200],
        @"ape.mp3": @[ape, @200],
        @"stray.mp3": @[[NSMutableData dataWithLength:400], @200],
        @"id3v2-then-zeros.mp3": @[damaged, @210],
    };
    for (NSString *name in between) {
        NSMutableData *bytes = [half mutableCopy];
        [bytes appendData:between[name][0]];
        [bytes appendData:half];
        NSURL *url = [self.fixtureDirectory URLByAppendingPathComponent:name];
        XCTAssertTrue([bytes writeToURL:url atomically:YES]);
        AudioFileHandle *handle = [self open:url];
        XCTAssertEqual(handle.length, (AVAudioFramePosition)[between[name][1] longLongValue] * 1152, @"%@", name);
        XCTAssertEqual([self framesReadToTheEndOf:handle], handle.length, @"%@", name);
    }
}

// Zeros that run to the file's end hold no frame to take up at, so the
// stream ends where they begin, as a file cut short does.
- (void)testAnMP3ThatEndsInZerosEndsWhereTheyBegin {
    NSMutableData *bytes = [VibeMP3WithoutVBRHeader(100, 44100, ^uint8_t(uint32_t frame) { return 14; }) mutableCopy];
    [bytes increaseLengthBy:300 * 1024];
    NSURL *url = [self.fixtureDirectory URLByAppendingPathComponent:@"zeros-after.mp3"];
    XCTAssertTrue([bytes writeToURL:url atomically:YES]);
    AudioFileHandle *handle = [self open:url];
    XCTAssertEqual(handle.length, (AVAudioFramePosition)100 * 1152);
    XCTAssertEqual([self framesReadToTheEndOf:handle], handle.length);
}

- (void)testMislabeledFileOpensByContent {
    NSURL *url = [self writePCMNamed:@"actually-a-wav.mp3" frames:2048 channels:2 rate:48000];
    AudioFileHandle *handle = [self open:url];
    XCTAssertEqual(handle.fileFormat.streamDescription->mFormatID, kAudioFormatLinearPCM);
    XCTAssertEqual(handle.length, (AVAudioFramePosition)2048);
}

- (void)testValidContainerWithNoAudioIsOpenedWithZeroLength {
    NSURL *url = [self writePCMNamed:@"zero-frames.wav" frames:0 channels:1 rate:44100];
    AudioFileHandle *handle = [self open:url];
    XCTAssertEqualObjects(handle.decoderName, @"dr_wav");
    XCTAssertEqual(handle.length, (AVAudioFramePosition)0);
    AVAudioPCMBuffer *buffer = [[AVAudioPCMBuffer alloc] initWithPCMFormat:handle.processingFormat frameCapacity:64];
    XCTAssertTrue([handle readIntoBuffer:buffer error:NULL]);
    XCTAssertEqual(buffer.frameLength, 0u);
}

// The shape of a partial download; CoreAudio's own reader reports the same.
- (void)testAnOverdeclaredWAVReportsTheFramesItHolds {
    NSMutableData *samples = [NSMutableData dataWithLength:3000 * 4];
    NSURL *url = VibeWriteWAV([self.fixtureDirectory URLByAppendingPathComponent:@"overdeclared.wav"], samples, 48000, 2, 16, 20000 * 4);
    AudioFileHandle *handle = [self open:url];
    XCTAssertEqual(handle.length, (AVAudioFramePosition)3000);
    AVAudioPCMBuffer *buffer = [[AVAudioPCMBuffer alloc] initWithPCMFormat:handle.processingFormat frameCapacity:8192];
    XCTAssertTrue([handle readIntoBuffer:buffer error:NULL]);
    XCTAssertEqual(buffer.frameLength, 3000u);
}

// The packet count CoreAudio derives answers 0 for a WAV of one or two
// frames; the byte count is the length.
- (void)testATwoFrameWAVHasLengthTwo {
    AudioFileHandle *handle = [self open:[self writePCMNamed:@"two.wav" frames:2 channels:2 rate:44100]];
    XCTAssertEqual(handle.length, (AVAudioFramePosition)2);
}

#pragma mark - Facts and reads

- (void)testFactsAndAFullReadOfAWrittenFile {
    NSURL *url = [self writePCMNamed:@"valid.wav" frames:5000 channels:2 rate:44100];
    AudioFileHandle *handle = [self open:url];
    XCTAssertEqualObjects(handle.url, url);
    XCTAssertEqual(handle.fileFormat.sampleRate, 44100.0);
    XCTAssertEqual(handle.fileFormat.channelCount, 2u);
    XCTAssertEqual(handle.fileFormat.streamDescription->mBitsPerChannel, 16u);
    XCTAssertEqual(handle.processingFormat.commonFormat, AVAudioPCMFormatFloat32);
    XCTAssertFalse(handle.processingFormat.isInterleaved);
    XCTAssertEqual(handle.processingFormat.sampleRate, 44100.0);
    XCTAssertEqual(handle.length, (AVAudioFramePosition)5000);
    XCTAssertEqual(handle.framePosition, (AVAudioFramePosition)0);

    // A read larger than the file comes up short, exactly at the end, and the
    // next read at the end is empty and not an error.
    AVAudioPCMBuffer *buffer = [[AVAudioPCMBuffer alloc] initWithPCMFormat:handle.processingFormat frameCapacity:8192];
    NSError *error = nil;
    XCTAssertTrue([handle readIntoBuffer:buffer frameCount:8192 error:&error], @"%@", error);
    XCTAssertEqual(buffer.frameLength, 5000u);
    XCTAssertEqual(handle.framePosition, (AVAudioFramePosition)5000);
    for (uint32_t frame = 0; frame < 5000; frame++) {
        for (uint32_t channel = 0; channel < 2; channel++) {
            float expected = VibeFixtureSample(frame, channel) / 32768.0f;
            if (buffer.floatChannelData[channel][frame] != expected) {
                XCTFail(@"frame %u channel %u: %g, expected %g", frame, channel, buffer.floatChannelData[channel][frame], expected);
                return;
            }
        }
    }
    XCTAssertTrue([handle readIntoBuffer:buffer frameCount:1024 error:&error], @"%@", error);
    XCTAssertEqual(buffer.frameLength, 0u);
}

- (void)testInterleavedProcessingFormatReadsFramesInOrder {
    NSURL *url = [self writePCMNamed:@"interleaved.wav" frames:300 channels:2 rate:48000];
    NSError *error = nil;
    AudioFileHandle *handle = [[AudioFileHandle alloc] initForReading:url interleaved:YES error:&error];
    XCTAssertNotNil(handle, @"%@", error);
    XCTAssertTrue(handle.processingFormat.isInterleaved);
    AVAudioPCMBuffer *buffer = [[AVAudioPCMBuffer alloc] initWithPCMFormat:handle.processingFormat frameCapacity:300];
    XCTAssertTrue([handle readIntoBuffer:buffer error:&error], @"%@", error);
    XCTAssertEqual(buffer.frameLength, 300u);
    for (uint32_t frame = 0; frame < 300; frame++) {
        XCTAssertEqual(buffer.floatChannelData[0][frame * 2], VibeFixtureSample(frame, 0) / 32768.0f);
        XCTAssertEqual(buffer.floatChannelData[0][frame * 2 + 1], VibeFixtureSample(frame, 1) / 32768.0f);
    }
}

- (void)testABufferOfAnotherFormatIsRefused {
    AudioFileHandle *handle = [self open:[self writePCMNamed:@"format.wav" frames:100 channels:2 rate:44100]];
    AVAudioFormat *other = [[AVAudioFormat alloc] initStandardFormatWithSampleRate:44100 channels:1];
    AVAudioPCMBuffer *buffer = [[AVAudioPCMBuffer alloc] initWithPCMFormat:other frameCapacity:64];
    NSError *error = nil;
    XCTAssertFalse([handle readIntoBuffer:buffer error:&error]);
    XCTAssertNotNil(error);
    XCTAssertEqual(buffer.frameLength, 0u);
}

- (void)testTheCursorSeeksInFileFrames {
    AudioFileHandle *handle = [self open:[self writePCMNamed:@"seek.wav" frames:4000 channels:1 rate:44100]];
    AVAudioPCMBuffer *buffer = [[AVAudioPCMBuffer alloc] initWithPCMFormat:handle.processingFormat frameCapacity:16];
    XCTAssertTrue([handle seekToFrame:1234 error:NULL]);
    XCTAssertEqual(handle.framePosition, (AVAudioFramePosition)1234);
    XCTAssertTrue([handle readIntoBuffer:buffer error:NULL]);
    XCTAssertEqual(buffer.frameLength, 16u);
    XCTAssertEqual(buffer.floatChannelData[0][0], VibeFixtureSample(1234, 0) / 32768.0f);
    XCTAssertEqual(handle.framePosition, (AVAudioFramePosition)1250);

    XCTAssertTrue([handle seekToFrame:3995 error:NULL]);
    XCTAssertTrue([handle readIntoBuffer:buffer error:NULL]);
    XCTAssertEqual(buffer.frameLength, 5u, @"a read across the end stops at it");
    XCTAssertEqual(buffer.floatChannelData[0][4], VibeFixtureSample(3999, 0) / 32768.0f);

    XCTAssertTrue([handle seekToFrame:9000 error:NULL]);
    XCTAssertTrue([handle readIntoBuffer:buffer error:NULL]);
    XCTAssertEqual(buffer.frameLength, 0u, @"past the end reads nothing");

    XCTAssertTrue([handle seekToFrame:-5 error:NULL]);
    XCTAssertEqual(handle.framePosition, (AVAudioFramePosition)0);
}

// A converter between more than two channels needs a layout, and the bus's
// mix map reads it.
- (void)testAWiderFileWithoutALayoutDecodesDiscreteChannels {
    AudioFileHandle *handle = [self open:[self writePCMNamed:@"quad.wav" frames:512 channels:4 rate:48000]];
    XCTAssertEqual(handle.processingFormat.channelCount, 4u);
    XCTAssertEqual(handle.processingFormat.channelLayout.layoutTag, kAudioChannelLayoutTag_DiscreteInOrder | 4);
    AVAudioPCMBuffer *buffer = [[AVAudioPCMBuffer alloc] initWithPCMFormat:handle.processingFormat frameCapacity:512];
    NSError *error = nil;
    XCTAssertTrue([handle readIntoBuffer:buffer error:&error], @"%@", error);
    XCTAssertEqual(buffer.frameLength, 512u);
    for (uint32_t channel = 0; channel < 4; channel++) {
        XCTAssertEqual(buffer.floatChannelData[channel][511], VibeFixtureSample(511, channel) / 32768.0f, @"channel %u", channel);
    }
}

#pragma mark - Ownership

// A descriptor leaked per refused open turns a library of partial downloads
// into an exhausted process.
- (void)testOpensAndRefusalsLeaveNoDescriptorBehind {
    NSURL *valid = [self writePCMNamed:@"owned.wav" frames:1024 channels:2 rate:44100];
    NSURL *invalid = [self.fixtureDirectory URLByAppendingPathComponent:@"refused.wav"];
    XCTAssertTrue([[@"still not audio" dataUsingEncoding:NSUTF8StringEncoding] writeToURL:invalid atomically:YES]);
    NSURL *empty = [self.fixtureDirectory URLByAppendingPathComponent:@"refused-empty.wav"];
    XCTAssertTrue([NSData.data writeToURL:empty atomically:YES]);
    // Warm CoreAudio's own caches so the baseline is the steady state.
    @autoreleasepool {
        (void)[[AudioFileHandle alloc] initForReading:valid error:NULL];
        (void)[[AudioFileHandle alloc] initForReading:invalid error:NULL];
    }
    int baseline = VibeOpenDescriptorCount();
    for (int i = 0; i < 40; i++) {
        @autoreleasepool {
            (void)[[AudioFileHandle alloc] initForReading:invalid error:NULL];
            (void)[[AudioFileHandle alloc] initForReading:empty error:NULL];
            (void)[[AudioFileHandle alloc] initParserForReading:invalid error:NULL];
            XCTAssertTrue([[AudioFileHandle alloc] initParserForReading:valid error:NULL].parser != NULL);
            AudioFileHandle *handle = [[AudioFileHandle alloc] initForReading:valid error:NULL];
            AVAudioPCMBuffer *buffer = [[AVAudioPCMBuffer alloc] initWithPCMFormat:handle.processingFormat frameCapacity:2048];
            (void)[handle readIntoBuffer:buffer error:NULL];
        }
    }
    XCTAssertEqual(VibeOpenDescriptorCount(), baseline);
}

// A close can wait on a share's server, and the player lets handles go where
// main waits. An interruptible open's release leaves the close to its queue.
- (void)testAnInterruptibleOpenClosesItsFileOnTheCloseQueue {
    NSURL *url = [self writePCMNamed:@"deferred.wav" frames:1024 channels:2 rate:44100];
    dispatch_queue_t closes = AudioFileHandle.debugCloseQueue;
    dispatch_suspend(closes);
    @autoreleasepool {
        XCTAssertNotNil([[AudioFileHandle alloc] initForReading:url interleaved:NO
                                                    interrupted:^BOOL { return NO; } error:NULL]);
    }
    XCTAssertEqual(VibeDescriptorsOpenOn(url), 1, @"released, and still open");
    dispatch_resume(closes);
    dispatch_sync(closes, ^{});
    XCTAssertEqual(VibeDescriptorsOpenOn(url), 0);
}

- (void)testAHandleOutlivesTheScopeThatOpenedIt {
    NSURL *url = [self writePCMNamed:@"kept.wav" frames:256 channels:1 rate:44100];
    AudioFileHandle *kept = nil;
    @autoreleasepool {
        kept = [self open:url];
    }
    XCTAssertTrue([NSFileManager.defaultManager removeItemAtURL:url error:NULL], @"the open file can be unlinked");
    AVAudioPCMBuffer *buffer = [[AVAudioPCMBuffer alloc] initWithPCMFormat:kept.processingFormat frameCapacity:256];
    XCTAssertTrue([kept readIntoBuffer:buffer error:NULL], @"the descriptor, not the path, is what is read");
    XCTAssertEqual(buffer.frameLength, 256u);
}

// dr_wav is offered only the containers it reads, so no other open pays its
// read and failed parse; within them it keeps the codings it decodes.
- (void)testDrWAVIsTriedOnlyOnItsOwnContainers {
    AVAudioFormat *processing = [[AVAudioFormat alloc] initStandardFormatWithSampleRate:44100 channels:2];
    AVAudioPCMBuffer *buffer = [[AVAudioPCMBuffer alloc] initWithPCMFormat:processing frameCapacity:4096];
    buffer.frameLength = 4096;
    for (AVAudioFrameCount f = 0; f < buffer.frameLength; f++) {
        buffer.floatChannelData[0][f] = VibeFixtureSample(f, 0) / 32768.0f;
        buffer.floatChannelData[1][f] = VibeFixtureSample(f, 1) / 32768.0f;
    }
    NSDictionary<NSString *, NSString *> *decoders = @{
        @"float.wav": @"dr_wav", @"float.w64": @"dr_wav", @"float.aif": @"dr_wav", @"float.caf": @"apple"};
    for (NSString *name in decoders) {
        NSError *error = nil;
        NSURL *url = VibeWriteFixture([self.fixtureDirectory URLByAppendingPathComponent:name], buffer, &error);
        XCTAssertNotNil(url, @"%@: %@", name, error);
        AudioFileHandle *reader = [self open:url];
        XCTAssertEqualObjects(reader.decoderName, decoders[name], @"%@", name);
        XCTAssertEqual(reader.length, 4096, @"%@", name);
    }
    NSMutableData *samples = [NSMutableData dataWithLength:4096 * 2 * 3];
    NSURL *sowt = VibeWriteSowtAIFF([self.fixtureDirectory URLByAppendingPathComponent:@"sowt.aif"], samples, 44100, 2, 24);
    XCTAssertEqualObjects([self open:sowt].decoderName, @"dr_wav", @"a sowt AIFF-C, which only dr_wav reads right");
}

- (void)testIMA4CountsWholePacketsExceptInBlockAlignedSoundData {
    // COMM claims one stereo packet. SSND holds three and, in the unaligned
    // file, the first eight bytes of a fourth packet before it is cut short.
    const char header[] =
        "FORM\0\0\0\0AIFCFVER\0\0\0\4\xA2\x80\x51\x40"
        "COMM\0\0\0\x18\0\2\0\0\0\1\0\x10\x40\x0e\xac\x44\0\0\0\0\0\0ima4\0\0"
        "SSND\0\0\0\0\0\0\0\0\0\0\0\0";
    enum { packetBytes = 68, packetFrames = 64, packets = 3, headerBytes = sizeof header - 1 };
    for (NSNumber *aligned in @[@NO, @YES]) {
        uint32_t blockSize = aligned.boolValue ? packets * packetBytes : 0;
        uint32_t offset = blockSize ? blockSize - headerBytes : 0;
        NSMutableData *aiff = [NSMutableData dataWithBytes:header length:headerBytes];
        [aiff increaseLengthBy:offset + packets * packetBytes + (blockSize ? 0 : 8)];
        uint32_t formSize = CFSwapInt32HostToBig(headerBytes - 8 + offset + (blockSize ? packets : packets + 1) * packetBytes);
        uint32_t sound[] = {CFSwapInt32HostToBig(8 + offset + (blockSize ? packets : packets + 1) * packetBytes),
                            CFSwapInt32HostToBig(offset), CFSwapInt32HostToBig(blockSize)};
        [aiff replaceBytesInRange:NSMakeRange(4, 4) withBytes:&formSize];
        [aiff replaceBytesInRange:NSMakeRange(headerBytes - sizeof sound, sizeof sound) withBytes:sound];
        NSURL *url = [self.fixtureDirectory URLByAppendingPathComponent:blockSize ? @"aligned.aifc" : @"truncated.aifc"];
        XCTAssertTrue([aiff writeToURL:url atomically:YES]);
        AudioFileHandle *reader = [self open:url];
        XCTAssertEqualObjects(reader.decoderName, @"dr_wav");
        XCTAssertEqual(reader.fileFormat.streamDescription->mFormatID, kAudioFormatAppleIMA4);
        AVAudioFramePosition expected = (blockSize ? 1 : packets) * packetFrames;
        XCTAssertEqual(reader.length, expected);
        XCTAssertTrue([reader seekToFrame:expected - 1 error:NULL]);
        AVAudioPCMBuffer *buffer = [[AVAudioPCMBuffer alloc] initWithPCMFormat:reader.processingFormat frameCapacity:2];
        XCTAssertTrue([reader readIntoBuffer:buffer error:NULL]);
        XCTAssertEqual(buffer.frameLength, 1u);
    }
}

// A QuickTime container (.qta, what Voice Memos exports) has no callback open
// in CoreAudio, so the handle opens it by URL. AVAudioFile cannot write one,
// hence the asset writer.
- (void)testQuickTimeContainerOpensThroughItsOwnReader {
    NSURL *url = [self.fixtureDirectory URLByAppendingPathComponent:@"memo.qta"];
    NSError *error = nil;
    AVAssetWriter *writer = [[AVAssetWriter alloc] initWithURL:url
                                                     fileType:AVFileTypeQuickTimeMovie
                                                        error:&error];
    XCTAssertNotNil(writer, @"%@", error);
    AVAssetWriterInput *input = [AVAssetWriterInput
            assetWriterInputWithMediaType:AVMediaTypeAudio
                           outputSettings:@{AVFormatIDKey: @(kAudioFormatMPEG4AAC),
                                            AVSampleRateKey: @44100,
                                            AVNumberOfChannelsKey: @1}];
    [writer addInput:input];
    XCTAssertTrue([writer startWriting], @"%@", writer.error);
    [writer startSessionAtSourceTime:kCMTimeZero];

    AVAudioFormat *format = [[AVAudioFormat alloc] initStandardFormatWithSampleRate:44100
                                                                          channels:1];
    AVAudioPCMBuffer *silence = [[AVAudioPCMBuffer alloc] initWithPCMFormat:format
                                                              frameCapacity:4096];
    silence.frameLength = 4096;
    memset(silence.floatChannelData[0], 0, sizeof(float) * silence.frameLength);
    CMFormatDescriptionRef description = NULL;
    XCTAssertEqual(CMAudioFormatDescriptionCreate(kCFAllocatorDefault, format.streamDescription,
                                                  0, NULL, 0, NULL, NULL, &description), noErr);
    CMSampleBufferRef sample = NULL;
    XCTAssertEqual(CMAudioSampleBufferCreateWithPacketDescriptions(
                           kCFAllocatorDefault, NULL, false, NULL, NULL, description,
                           silence.frameLength, kCMTimeZero, NULL, &sample), noErr);
    XCTAssertEqual(CMSampleBufferSetDataBufferFromAudioBufferList(
                           sample, kCFAllocatorDefault, kCFAllocatorDefault, 0,
                           silence.audioBufferList), noErr);
    while (!input.readyForMoreMediaData) {
        [NSThread sleepForTimeInterval:0.001];
    }
    XCTAssertTrue([input appendSampleBuffer:sample], @"%@", writer.error);
    CFRelease(sample);
    CFRelease(description);
    [input markAsFinished];
    XCTestExpectation *finished = [self expectationWithDescription:@"finishWriting"];
    [writer finishWritingWithCompletionHandler:^{ [finished fulfill]; }];
    [self waitForExpectations:@[finished] timeout:VIBE_TEST_HANG_TIMEOUT];
    XCTAssertEqual(writer.status, AVAssetWriterStatusCompleted, @"%@", writer.error);

    AudioFileHandle *handle = [self open:url];
    XCTAssertEqual(handle.fileFormat.streamDescription->mFormatID, kAudioFormatMPEG4AAC);
    XCTAssertGreaterThan(handle.length, 0);
    AVAudioPCMBuffer *buffer = [[AVAudioPCMBuffer alloc] initWithPCMFormat:handle.processingFormat
                                                             frameCapacity:(AVAudioFrameCount)handle.length + 1024];
    XCTAssertTrue([handle readIntoBuffer:buffer error:&error], @"%@", error);
    XCTAssertEqual(buffer.frameLength, (AVAudioFrameCount)handle.length);
    handle = nil;
    // The QuickTime reader keeps two descriptors of its own from its first
    // load in a process; what must not grow is the count per open.
    int baseline = VibeOpenDescriptorCount();
    for (int i = 0; i < 10; i++) {
        @autoreleasepool {
            (void)[[AudioFileHandle alloc] initForReading:url error:NULL];
        }
    }
    XCTAssertEqual(VibeOpenDescriptorCount(), baseline, @"the container's own reader returns its descriptor");
}

// Apple's MPEG decoders output Int16 only on arm64, so an MP3 or MP2 decode is
// already on the 16-bit grid and any integer depth or float carries it exactly;
// their x86_64 build also outputs float32, as the AAC decoder does on both,
// which 16 bits would round. docs/audio-quality.md's findings for Apple's MPEG
// decoder rest on this.
- (void)testAppleMPEGDecodersOutputInt16OnlyOnArm64AndAACOutputsFloat {
#if defined(__arm64__)
    NSNumber *mpegFloat = @NO;
#else
    NSNumber *mpegFloat = @YES;
#endif
    NSDictionary<NSNumber *, NSNumber *> *floatOffered = @{
        @(kAudioFormatMPEGLayer3): mpegFloat, @(kAudioFormatMPEGLayer2): mpegFloat, @(kAudioFormatMPEG4AAC): @YES,
    };
    for (NSNumber *format in floatOffered) {
        AudioComponentDescription description = { kAudioDecoderComponentType, format.unsignedIntValue, kAudioUnitManufacturer_Apple, 0, 0 };
        AudioComponent component = AudioComponentFindNext(NULL, &description);
        XCTAssertTrue(component != NULL, @"no Apple decoder for %@", format);
        AudioCodec codec = NULL;
        XCTAssertEqual(AudioComponentInstanceNew(component, &codec), noErr);
        UInt32 size = 0;
        Boolean writable = false;
        XCTAssertEqual(AudioCodecGetPropertyInfo(codec, kAudioCodecPropertySupportedOutputFormats, &size, &writable), noErr);
        NSMutableData *list = [NSMutableData dataWithLength:size];
        XCTAssertEqual(AudioCodecGetProperty(codec, kAudioCodecPropertySupportedOutputFormats, &size, list.mutableBytes), noErr);
        const AudioStreamBasicDescription *outputs = list.bytes;
        BOOL anyFloat = NO, anyInt16 = NO;
        for (NSUInteger i = 0; i < size / sizeof(AudioStreamBasicDescription); i++) {
            anyFloat |= (outputs[i].mFormatFlags & kAudioFormatFlagIsFloat) != 0;
            anyInt16 |= !(outputs[i].mFormatFlags & kAudioFormatFlagIsFloat) && outputs[i].mBitsPerChannel == 16;
        }
        XCTAssertEqual(anyFloat, floatOffered[format].boolValue, @"decoder %@ float output", format);
        XCTAssertTrue(anyInt16, @"decoder %@ Int16 output", format);
        AudioComponentInstanceDispose(codec);
    }
}

@end
