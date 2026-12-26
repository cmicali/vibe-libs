#import "../AudioVoiceBusTestCase.h"
#import "AudioFileFixtures.h"
#import "DSFFixtures.h"
#import "OutputFormatRules.h"
#import "VibePlayableFLAC.h"
#import "VibeTestTrack.h"

@interface VibePlayableFLACTests : AudioVoiceBusTestCase
@end

@implementation VibePlayableFLACTests

- (NSData *)samplesAt:(NSURL *)url format:(AudioFormatID)codec rate:(double)rate bits:(unsigned)bits {
    NSError *error = nil;
    AudioFileHandle *file = [self open:url];
    AudioStreamBasicDescription format = *file.fileFormat.streamDescription;
    XCTAssertEqual(format.mFormatID, codec);
    XCTAssertEqual(format.mSampleRate, rate);
    XCTAssertEqual(format.mChannelsPerFrame, 2u);
    XCTAssertEqual(VibeSourceBitDepth(format), bits);
    NSMutableData *samples = [NSMutableData data];
    XCTAssertTrue(VibeReadToEnd(file, samples, &error), @"%@", error);
    XCTAssertEqual(samples.length, (NSUInteger)file.length * 2 * sizeof(float));
    return samples;
}

- (NSData *)convert:(VibeTestTrack *)track previous:(VibeTestTrack *)previous next:(VibeTestTrack *)next
              start:(int64_t)start rate:(double)rate bits:(unsigned)bits {
    NSURL *url = [_temporary URLByAppendingPathComponent:[NSUUID.UUID.UUIDString stringByAppendingString:@".flac"]];
    NSError *error = nil;
    XCTAssertTrue(VibeEncodePlayableFLAC(track, previous, next, start, rate, bits, url, nil, &error), @"%@", error);
    return [self samplesAt:url format:kAudioFormatFLAC rate:rate bits:bits];
}

- (void)testSixteenBitCueWindowIsAnExactCopyWithoutGain {
    NSURL *url = VibeWriteNoiseWAV([_temporary URLByAppendingPathComponent:@"image.wav"], 2, 93);
    VibeTestTrack *track = [[VibeTestTrack alloc] initWithURL:url cueStart:25 cueEnd:100 fileGain:0.25f];
    NSData *cut = [self convert:track previous:nil next:nil start:14700 rate:44100 bits:16];
    NSData *source = VibeDecodeFile(url);
    XCTAssertNotNil(source);
    XCTAssertEqualObjects(cut, [source subdataWithRange:NSMakeRange(14700 * 8, 44100 * 8)]);
}

- (void)testAOneCDFrameCueCutKeepsItsWholeMonoSampleInBothChannels {
    int16_t sample = -12345;
    NSMutableData *pcm = [NSMutableData dataWithLength:8192 * sizeof(sample)];
    for (NSUInteger f = 0; f < 8192; f++) ((int16_t *)pcm.mutableBytes)[f] = sample;
    NSURL *url = VibeWriteWAV([_temporary URLByAppendingPathComponent:@"mono.wav"], pcm, 44100, 1, 16, (uint32_t)pcm.length);
    VibeTestTrack *track = [[VibeTestTrack alloc] initWithURL:url cueStart:2 cueEnd:3];
    NSData *cut = [self convert:track previous:nil next:nil start:1176 rate:44100 bits:16];
    XCTAssertEqualObjects(cut, [self constant:sample / 32768.0f frames:588 channels:2]);
}

- (void)testSixteenBitDitherAfterWiderSamples {
    NSData *zeros = [NSMutableData dataWithLength:24000 * 3];
    NSURL *url = VibeWriteWAV([_temporary URLByAppendingPathComponent:@"silence.wav"], zeros, 48000, 1, 24, (uint32_t)zeros.length);
    NSData *copy = [self convert:[VibeTestTrack withURL:url] previous:nil next:nil start:0 rate:48000 bits:16];
    const float *samples = copy.bytes;
    NSUInteger changed = 0;
    XCTAssertEqual(copy.length, 48000 * sizeof(float));
    float peak = 0;
    for (NSUInteger i = 0; i < copy.length / sizeof(float); i++) {
        if (samples[i] != 0) changed++;
        peak = fmaxf(peak, fabsf(samples[i]));
    }
    XCTAssertEqual(peak, 1.0f / 32768);
    // Rounding TPDF around zero leaves one quarter of the samples nonzero.
    XCTAssertGreaterThan(changed, 11000u);
    XCTAssertLessThan(changed, 13000u);
}

- (void)assertSamples:(NSData *)actual withinOneStepOf:(NSData *)expected {
    XCTAssertEqual(actual.length, expected.length);
    if (actual.length != expected.length) return;
    const float *a = actual.bytes, *b = expected.bytes;
    float worst = 0;
    for (NSUInteger i = 0; i < expected.length / sizeof(float); i++) {
        worst = fmaxf(worst, fabsf(a[i] - b[i]));
    }
    XCTAssertLessThanOrEqual(worst, 1.0f / 8388608);
}

- (void)checkAlbum:(NSArray<VibeTestTrack *> *)tracks offsets:(NSArray<NSNumber *> *)offsets
              rate:(unsigned)rate image:(NSURL *)image {
    AudioFileHandle *source = [self open:image];
    AVAudioPCMBuffer *input = [[AVAudioPCMBuffer alloc] initWithPCMFormat:source.processingFormat
                                                           frameCapacity:(uint32_t)source.length];
    XCTAssertTrue([source readIntoBuffer:input error:NULL]);
    NSMutableData *whole = [NSMutableData data];
    VibeAppendPCM(whole, VibeReferenceResample(input, rate));
    NSMutableData *joined = [NSMutableData data];
    for (NSUInteger i = 0; i < tracks.count; i++) {
        XCTAssertEqual(joined.length / 8, (NSUInteger)llround(offsets[i].doubleValue * rate / 96000));
        [joined appendData:[self convert:tracks[i] previous:i ? tracks[i - 1] : nil
                                   next:i + 1 < tracks.count ? tracks[i + 1] : nil
                                  start:offsets[i].longLongValue rate:rate bits:24]];
    }
    [self assertSamples:joined withinOneStepOf:whole];
}

- (void)testSeparateFilesShareTheAlbumsPhaseAndLength {
    NSData *source = [self noiseFrames:98013 channels:2 seed:8];
    NSURL *image = [self writePCM:source rate:96000 channels:2 name:@"album.wav"];
    NSArray *cuts = @[@0, @32001, @64010, @98013];
    NSMutableArray *tracks = [NSMutableArray array];
    for (NSUInteger i = 1; i < cuts.count; i++) {
        NSUInteger start = [cuts[i - 1] unsignedIntegerValue], end = [cuts[i] unsignedIntegerValue];
        NSData *part = [source subdataWithRange:NSMakeRange(start * 8, (end - start) * 8)];
        NSURL *url = [self writePCM:part rate:96000 channels:2 name:[NSString stringWithFormat:@"%@.wav", cuts[i]]];
        [tracks addObject:[VibeTestTrack withURL:url]];
    }
    [self checkAlbum:tracks offsets:cuts rate:48000 image:image];
    [self checkAlbum:tracks offsets:cuts rate:44100 image:image];
}

- (void)testCueWindowsReadAcrossTheCut {
    NSURL *image = [self writePCM:[self noiseFrames:96000 channels:2 seed:85] rate:96000 channels:2 name:@"album.wav"];
    NSArray *tracks = @[[[VibeTestTrack alloc] initWithURL:image cueStart:0 cueEnd:28],
                        [[VibeTestTrack alloc] initWithURL:image cueStart:28 cueEnd:50],
                        [[VibeTestTrack alloc] initWithURL:image cueStart:50 cueEnd:0]];
    [self checkAlbum:tracks offsets:@[@0, @35840, @64000] rate:48000 image:image];
}

- (void)checkStereoBus:(NSURL *)url rate:(double)rate {
    [self makeBusAtRate:rate channels:2];
    AudioFileHandle *file = [self open:url];
    VibeVoiceID voice = [self startFile:file fileGain:1];
    NSData *audio = [self renderUntilEnded:voice blockSize:512 limit:300000];
    NSUInteger frames = (NSUInteger)llround(file.length * rate / file.processingFormat.sampleRate);
    VibeTestTrack *item = [VibeTestTrack withURL:url fileGain:0.5f dsdFileGain:2];
    NSData *copy = [self convert:item previous:nil next:nil start:0 rate:rate bits:24];
    [self assertSamples:copy withinOneStepOf:[audio subdataWithRange:NSMakeRange(0, frames * 8)]];
}

- (void)testSurroundMatchesTheDryStereoBus {
    AVAudioPCMBuffer *audio = [[AVAudioPCMBuffer alloc] initWithPCMFormat:VibeSurroundFormat(96000) frameCapacity:32000];
    audio.frameLength = audio.frameCapacity;
    for (unsigned c = 0; c < 6; c++) {
        for (unsigned f = 0; f < audio.frameLength; f++) audio.floatChannelData[c][f] = f % 6 == c ? 0.25f : 0;
    }
    [self checkStereoBus:[self writeBuffer:audio name:@"surround.aif"] rate:48000];
}

- (void)testDSDMatchesTheDryStereoBus {
    NSURL *url = [_temporary URLByAppendingPathComponent:@"tone.dsf"];
    NSData *dsd = VibeDSFFile(2, 1, NO, 2822400 / 2, VibeDSFSine(500, 0.5), nil);
    XCTAssertTrue([dsd writeToURL:url atomically:NO]);
    [self checkStereoBus:url rate:44100];
}

- (void)testDSDNeighborsShareBothFilters {
    NSURL *a = [_temporary URLByAppendingPathComponent:@"a.dsf"];
    NSURL *b = [_temporary URLByAppendingPathComponent:@"b.dsf"];
    XCTAssertTrue([VibeDSFFile(2, 1, NO, 2822400 / 2, VibeDSFSine(521, 0.5), nil) writeToURL:a atomically:NO]);
    XCTAssertTrue([VibeDSFFile(2, 1, YES, 2822400 / 2, VibeDSFSine(757, 0.5), nil) writeToURL:b atomically:NO]);
    [self makeBusAtRate:44100 channels:2];
    AudioFileHandle *first = [self open:a];
    VibeVoiceID voice = [self startFile:first fileGain:1];
    XCTAssertTrue([_bus queueSuccessor:[self open:b] startFrame:0 endFrame:0 fileGain:1 forVoice:voice]);
    NSData *audio = [self renderUntilEnded:voice blockSize:512 limit:300000];
    VibeTestTrack *left = [VibeTestTrack withURL:a], *right = [VibeTestTrack withURL:b];
    NSMutableData *joined = [NSMutableData data];
    [joined appendData:[self convert:left previous:nil next:right start:0 rate:44100 bits:24]];
    [joined appendData:[self convert:right previous:left next:nil start:first.length rate:44100 bits:24]];
    [self assertSamples:joined withinOneStepOf:[audio subdataWithRange:NSMakeRange(0, 44100 * 8)]];
}

- (void)testWAVUsesTheSameCutAndResampler {
    NSURL *url = VibeWriteNoiseWAV([_temporary URLByAppendingPathComponent:@"source.wav"], 2, 52);
    VibeTestTrack *track = [[VibeTestTrack alloc] initWithURL:url cueStart:25 cueEnd:100];
    for (NSNumber *depth in @[@16, @24]) {
        NSURL *out = [_temporary URLByAppendingPathComponent:[depth.stringValue stringByAppendingPathExtension:@"wav"]];
        unsigned bits = depth.unsignedIntValue;
        double rate = bits == 16 ? 44100 : 48000;
        NSError *error = nil;
        XCTAssertTrue(VibeEncodePlayableWAV(track, nil, nil, 14700, rate, bits, out, nil, &error), @"%@", error);
        NSData *wave = [self samplesAt:out format:kAudioFormatLinearPCM rate:rate bits:bits];
        NSData *flac = [self convert:track previous:nil next:nil start:14700 rate:rate bits:bits];
        if (bits == 16) XCTAssertEqualObjects(wave, flac);
        else [self assertSamples:wave withinOneStepOf:flac];
    }
}

- (void)testCancellationErrorsAndPublication {
    VibeTestTrack *track = [VibeTestTrack withURL:VibeWriteNoiseWAV([_temporary URLByAppendingPathComponent:@"input.wav"], 2, 11)];
    NSURL *output = [_temporary URLByAppendingPathComponent:@"result.flac"];
    __block NSUInteger calls = 0;
    NSError *error = nil;
    XCTAssertFalse(VibeEncodePlayableFLAC(track, nil, nil, 0, 32000, 16, output, ^BOOL{ return ++calls == 4; }, &error));
    XCTAssertEqual(error.code, NSUserCancelledError);
    XCTAssertEqual([NSFileManager.defaultManager contentsOfDirectoryAtPath:_temporary.path error:NULL].count, 1u);
    XCTAssertFalse(VibeEncodePlayableFLAC(track, nil, nil, 0, 48000, 20, output, nil, &error));
    XCTAssertFalse([NSFileManager.defaultManager fileExistsAtPath:output.path]);
    NSData *marker = [@"original" dataUsingEncoding:NSUTF8StringEncoding];
    XCTAssertTrue([marker writeToURL:output atomically:NO]);
    XCTAssertFalse(VibeEncodePlayableFLAC(track, nil, nil, 0, 44100, 16, output, nil, &error));
    XCTAssertEqualObjects([NSData dataWithContentsOfURL:output], marker);
}
@end
