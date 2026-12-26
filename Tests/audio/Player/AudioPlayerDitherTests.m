//
//  AudioPlayerDitherTests.m
//
//  The whole player on the frame-driven pump, with dither and loudness
//  compensation hosted on its master bus. The output's depth and the device's
//  volume come from the debug seam, since the pump has no device.
//

#import "AudioPlayerCodedTestCase.h"
#import "AudioPlayer+Diagnostics.h"
#import "CoreAudioUtil.h"
#import "VibeLoudnessCompensation.h"
#import "VibeListeningBiquad.h"
#import <objc/runtime.h>
#import <stdatomic.h>

@interface AudioPlayer (OutputFactsTest)
- (void)watchOutputFactsOnQueue:(AudioDeviceID)device;
- (void)stopWatchingOutputFactsOnQueue;
@end

@interface AudioPlayerDitherTests : AudioPlayerCodedTestCase
@end

@implementation AudioPlayerDitherTests

- (void)startSurroundPlayer {
    AVAudioFormat *format = VibeSurroundFormat(kCodedRate);
    _player = [[AudioPlayer alloc] initForManualRendering:format enableFX:YES automatic:NO delegate:self];
    [self settleUntil:^BOOL { return [self count:@"init"] == 1; }];
}

- (void)testSixSpeakersKeepTheirSamplesAcrossFileOrders {
    [self startSurroundPlayer];
    [_player debugSetOutputBits:24 deviceVolumeDecibels:0];
    for (NSNumber *tag in @[@(kAudioChannelLayoutTag_MPEG_5_1_A), @(kAudioChannelLayoutTag_MPEG_5_1_B)]) {
        AVAudioFormat *format = [[AVAudioFormat alloc] initStandardFormatWithSampleRate:kCodedRate
                channelLayout:[AVAudioChannelLayout layoutWithLayoutTag:tag.unsignedIntValue]];
        AVAudioPCMBuffer *input = [[AVAudioPCMBuffer alloc] initWithPCMFormat:format frameCapacity:16384];
        input.frameLength = input.frameCapacity;
        unsigned orderB[] = {0, 1, 4, 5, 2, 3};
        for (unsigned c = 0; c < 6; c++) {
            unsigned speaker = tag.unsignedIntValue == kAudioChannelLayoutTag_MPEG_5_1_A ? c : orderB[c];
            for (unsigned f = 0; f < input.frameLength; f++) {
                input.floatChannelData[c][f] = f % 6 == speaker ? 0.25f : 0;
            }
        }
        NSURL *url = [_temporary URLByAppendingPathComponent:[tag.stringValue stringByAppendingString:@".aif"]];
        NSError *error = nil;
        XCTAssertNotNil(VibeWriteFixture(url, input, &error), @"%@", error);
        [self playTrack:[VibeTestTrack withURL:url]];
        AVAudioPCMBuffer *out = [_player debugRenderFrames:8192 error:&error];
        XCTAssertEqual(out.format.channelCount, 6u, @"%@", error);
        for (unsigned f = 4096; f < out.frameLength; f++) {
            for (unsigned c = 0; c < 6; c++) {
                if (out.floatChannelData[c][f] != (f % 6 == c ? 0.25f : 0)) {
                    XCTFail(@"%@ speaker %u frame %u played %g", tag, c, f, out.floatChannelData[c][f]);
                    return;
                }
            }
        }
    }
}

- (void)testSevenOneFoldsRearSpeakersIntoTheirSurrounds {
    AVAudioFormat *bus = VibeSurroundFormat(kCodedRate);
    AVAudioFormat *source = [[AVAudioFormat alloc] initStandardFormatWithSampleRate:kCodedRate
            channelLayout:[AVAudioChannelLayout layoutWithLayoutTag:kAudioChannelLayoutTag_MPEG_7_1_C]];
    BOOL routes = YES;
    NSData *map = VibeMixMap(source, bus, &routes);
    XCTAssertFalse(routes);
    const float *matrix = map.bytes;
    for (UInt32 i = 0; i < 8; i++) {
        for (UInt32 j = 0; j < 6; j++) {
            float gain = i < 6 ? (i == j) : (i == j + 2 ? M_SQRT1_2 : 0);
            XCTAssertEqualWithAccuracy(matrix[i * 6 + j], gain, 1e-6, @"%u to %u", i, j);
        }
    }
}

// A speaker that 5.1 lacks joins its neighbors, whichever way a file states
// it. The first surround pair plays at full level, and a second pair and the
// back center at -3 dB, as FFmpeg's rematrix has them.
- (void)testSpeakersBeyondFivePointOneFoldIntoTheSurrounds {
    AVAudioFormat *bus = VibeSurroundFormat(kCodedRate);
    enum { L = 1, R = 2, C = 4, LFE = 8, RearL = 0x10, RearR = 0x20, Back = 0x100, SideL = 0x200, SideR = 0x400 };
    const uint32_t rear = RearL | RearR, side = SideL | SideR;
    void (^check)(AVAudioChannelLayout *, NSArray<NSNumber *> *, NSString *) =
            ^(AVAudioChannelLayout *layout, NSArray<NSNumber *> *speakers, NSString *name) {
        AVAudioFormat *source = [[AVAudioFormat alloc] initStandardFormatWithSampleRate:kCodedRate channelLayout:layout];
        XCTAssertEqual(source.channelCount, speakers.count, @"%@", name);
        BOOL routes = YES, sides = [speakers containsObject:@(SideL)];
        const float *matrix = VibeMixMap(source, bus, &routes).bytes;
        XCTAssertFalse(routes, @"%@", name);
        for (UInt32 i = 0; i < source.channelCount; i++) {
            uint32_t speaker = speakers[i].unsignedIntValue;
            float rearGain = sides ? M_SQRT1_2 : 1;
            float gains[6] = {speaker == L, speaker == R, speaker == C, speaker == LFE,
                speaker == SideL ? 1 : speaker == RearL ? rearGain : speaker == Back ? M_SQRT1_2 : 0,
                speaker == SideR ? 1 : speaker == RearR ? rearGain : speaker == Back ? M_SQRT1_2 : 0};
            for (UInt32 j = 0; j < 6; j++) {
                XCTAssertEqualWithAccuracy(matrix[i * 6 + j], gains[j], 1e-3, @"%@ %u to %u", name, i, j);
            }
        }
    };
    NSUInteger masks = 0;
    for (NSNumber *middle in @[@0, @(C), @(LFE), @(C | LFE)]) {
        for (NSNumber *around in @[@(Back), @(rear | Back), @(side | Back), @(rear | side), @(rear | side | Back)]) {
            uint32_t mask = L | R | middle.unsignedIntValue | around.unsignedIntValue;
            NSMutableArray *speakers = [NSMutableArray array];
            for (uint32_t bit = 1; bit <= SideR; bit <<= 1) {
                if (mask & bit) [speakers addObject:@(bit)];
            }
            AudioChannelLayout layout = {.mChannelLayoutTag = kAudioChannelLayoutTag_UseChannelBitmap, .mChannelBitmap = mask};
            check([[AVAudioChannelLayout alloc] initWithLayout:&layout], speakers, [NSString stringWithFormat:@"bits 0x%x", mask]);
            masks++;
        }
    }
    XCTAssertEqual(masks, 20u);
    // A tag calls the side pair the surrounds.
    NSDictionary<NSNumber *, NSArray *> *tags = @{
        @(kAudioChannelLayoutTag_MPEG_4_0_A): @[@(L), @(R), @(C), @(Back)],
        @(kAudioChannelLayoutTag_AAC_6_0): @[@(C), @(L), @(R), @(SideL), @(SideR), @(Back)],
        @(kAudioChannelLayoutTag_AAC_6_1): @[@(C), @(L), @(R), @(SideL), @(SideR), @(Back), @(LFE)],
        @(kAudioChannelLayoutTag_MPEG_6_1_A): @[@(L), @(R), @(C), @(LFE), @(SideL), @(SideR), @(Back)],
        @(kAudioChannelLayoutTag_WAVE_6_1): @[@(L), @(R), @(C), @(LFE), @(Back), @(SideL), @(SideR)],
        @(kAudioChannelLayoutTag_AAC_7_0): @[@(C), @(L), @(R), @(SideL), @(SideR), @(RearL), @(RearR)],
        // Its only pair is labeled rear, and is the surrounds.
        @(kAudioChannelLayoutTag_DTS_6_0_C): @[@(C), @(Back), @(L), @(R), @(RearL), @(RearR)],
    };
    for (NSNumber *tag in tags) {
        check([AVAudioChannelLayout layoutWithLayoutTag:tag.unsignedIntValue], tags[tag], [NSString stringWithFormat:@"tag %@", tag]);
    }
}

// What each container's reader calls the speakers must not change the mix.
- (void)testSurroundFilesMixTheSameFromEveryContainer {
    AVAudioFormat *bus = VibeSurroundFormat(kCodedRate);
    AudioChannelLayout bits = {.mChannelLayoutTag = kAudioChannelLayoutTag_UseChannelBitmap, .mChannelBitmap = 0x63F};
    NSDictionary<NSString *, AVAudioChannelLayout *> *layouts = @{
        @"5.1": [AVAudioChannelLayout layoutWithLayoutTag:kAudioChannelLayoutTag_WAVE_5_1_B],
        @"7.1": [AVAudioChannelLayout layoutWithLayoutTag:kAudioChannelLayoutTag_WAVE_7_1],
        @"7.1-bits": [[AVAudioChannelLayout alloc] initWithLayout:&bits],
    };
    for (NSString *name in layouts) {
        AVAudioFormat *format = [[AVAudioFormat alloc] initWithCommonFormat:AVAudioPCMFormatInt16 sampleRate:kCodedRate interleaved:YES
                channelLayout:layouts[name]];
        // Apple's FLAC writer leaves no valid file for less than one 4,608-frame block.
        AVAudioPCMBuffer *input = [[AVAudioPCMBuffer alloc] initWithPCMFormat:format frameCapacity:8192];
        input.frameLength = input.frameCapacity;
        for (UInt32 i = 0; i < input.frameLength * format.channelCount; i++) {
            input.int16ChannelData[0][i] = (int16_t)(1000 * (i % format.channelCount + 1));
        }
        for (NSString *extension in @[@"wav", @"w64", @"flac", @"aif", @"caf"]) {
            // Apple's FLAC writer drops two channels when given the bits. The
            // file it writes from the tag states the same mask.
            if (layouts[name].layoutTag == kAudioChannelLayoutTag_UseChannelBitmap && [extension isEqualToString:@"flac"]) continue;
            NSURL *url = [_temporary URLByAppendingPathComponent:[NSString stringWithFormat:@"%@.%@", name, extension]];
            NSError *error = nil;
            XCTAssertNotNil(VibeWriteFixture(url, input, &error), @"%@", error);
            AudioFileHandle *file = [[AudioFileHandle alloc] initForReading:url error:&error];
            XCTAssertEqual(file.processingFormat.channelCount, format.channelCount, @"%@ %@", extension, error);
            if (file.processingFormat.channelCount != format.channelCount) continue;
            // Every channel reads back in its place, and still does once a seek
            // after an interrupted read has restarted the decoder.
            AVAudioPCMBuffer *read = [[AVAudioPCMBuffer alloc] initWithPCMFormat:file.processingFormat frameCapacity:1024];
            for (NSNumber *restarted in @[@NO, @YES]) {
                if (restarted.boolValue) {
                    [file setValue:[NSError errorWithDomain:NSOSStatusErrorDomain code:'intr' userInfo:nil] forKey:@"waitError"];
                    XCTAssertTrue([file seekToFrame:2048 error:&error], @"%@ %@", url.lastPathComponent, error);
                }
                XCTAssertTrue([file readIntoBuffer:read error:&error], @"%@ %@", url.lastPathComponent, error);
                for (UInt32 i = 0; i < format.channelCount; i++) {
                    XCTAssertEqualWithAccuracy(read.floatChannelData[i][500], 1000 * (i + 1) / 32768.0f, 1e-6,
                                               @"%@ channel %u, restarted %@", url.lastPathComponent, i, restarted);
                }
            }
            BOOL routes = NO;
            const float *matrix = VibeMixMap(file.processingFormat, bus, &routes).bytes;
            XCTAssertEqual(routes, format.channelCount == 6, @"%@", url.lastPathComponent);
            for (UInt32 i = 0; i < format.channelCount; i++) {
                for (UInt32 j = 0; j < 6; j++) {
                    // A 7.1 file's rear pair is 4 and 5, and its side pair 6 and 7.
                    float gain = i >= 6 ? i == j + 2 : i != j ? 0 : i >= 4 && format.channelCount == 8 ? M_SQRT1_2 : 1;
                    XCTAssertEqualWithAccuracy(matrix[i * 6 + j], gain, 1e-6, @"%@ %u to %u", url.lastPathComponent, i, j);
                }
            }
        }
    }
}

- (void)testPartialSpeakerLayoutsAndStereoFolds {
    AVAudioFormat *bus = VibeSurroundFormat(kCodedRate);
    NSDictionary *cases = @{
        @(kAudioChannelLayoutTag_Quadraphonic): @[@0,@1,@4,@5],
        @(kAudioChannelLayoutTag_MPEG_5_0_B): @[@0,@1,@4,@5,@2],
        @(kAudioChannelLayoutTag_WAVE_4_0_B): @[@0,@1,@4,@5],
        @(kAudioChannelLayoutTag_WAVE_5_0_B): @[@0,@1,@2,@4,@5],
        @(kAudioChannelLayoutTag_WAVE_5_1_B): @[@0,@1,@2,@3,@4,@5],
        @(kAudioChannelLayoutTag_DiscreteInOrder | 8): @[],
        @(kAudioChannelLayoutTag_DiscreteInOrder | 6): @[],
    };
    for (NSNumber *tag in cases) {
        AVAudioFormat *source = [[AVAudioFormat alloc] initStandardFormatWithSampleRate:kCodedRate
                channelLayout:[AVAudioChannelLayout layoutWithLayoutTag:tag.unsignedIntValue]];
        NSArray *order = cases[tag];
        BOOL routes = NO;
        NSData *map = VibeMixMap(source, bus, &routes);
        XCTAssertEqual(routes, order.count > 0, @"%@", tag);
        const float *matrix = map.bytes;
        for (UInt32 i = 0; i < source.channelCount; i++) {
            for (UInt32 j = 0; j < 6; j++) {
                if (!routes && j < 2) {
                    if (source.channelCount == 8) XCTAssertEqual(matrix[i * 6 + j], i == j);
                    continue;
                }
                BOOL used = routes && j == [order[i] unsignedIntValue];
                XCTAssertEqual(matrix[i * 6 + j], used ? 1 : 0, @"%@ %u to %u", tag, i, j);
            }
        }
    }
    XCTAssertNil([CoreAudioUtil surroundSourceOrder:NULL channels:6]);
}

- (void)checkSurroundBoundaries:(BOOL)bitPerfect {
    [self startSurroundPlayer];
    [_player setBitPerfectOutput:bitPerfect exclusiveOutput:NO enableFX:NO allowAnyDevice:YES];
    AVAudioFormat *format = VibeSurroundFormat(kCodedRate);
    AVAudioPCMBuffer *buffer = [[AVAudioPCMBuffer alloc] initWithPCMFormat:format frameCapacity:kCodedFrames];
    buffer.frameLength = kCodedFrames;
    NSURL *file = [_temporary URLByAppendingPathComponent:@"boundary.aif"];
    XCTAssertNotNil(VibeWriteFixture(file, buffer, NULL));
    NSArray *files = @[_files[1], file, _files[2]];
    for (NSUInteger i = 0; i < 2; i++) {
        [self playTrack:[VibeTestTrack withURL:files[i]]];
        [_player prefetchTrack:[VibeTestTrack withURL:files[i + 1]]];
        [self settleUntil:^BOOL { return [self onQueue:@"prefetchedFile"] != nil; }];
        XCTAssertEqual(_player.gaplessArmed, !bitPerfect);
        [_player prefetchTrack:nil];
        [_player runSyncOnQueue:^{}];
    }
}

- (void)testStereoAndSurroundSpliceOnTheSharedBus { [self checkSurroundBoundaries:NO]; }
- (void)testBitPerfectSettlesBothWidthChanges { [self checkSurroundBoundaries:YES]; }

- (void)testStereoUsesOnlyTheFrontPairOnSurround {
    [self startSurroundPlayer];
    [self playTrack:[VibeTestTrack withURL:_files[1]]];
    NSError *error = nil;
    AVAudioPCMBuffer *out = [_player debugRenderFrames:4096 error:&error];
    XCTAssertEqual(out.format.channelCount, 6u, @"%@", error);
    XCTAssertEqual(out.floatChannelData[0][2048], VibeCodedSample(1, 2048));
    XCTAssertEqual(out.floatChannelData[1][2048], -VibeCodedSample(1, 2048));
    for (unsigned c = 2; c < 6; c++) {
        XCTAssertEqual(memcmp(out.floatChannelData[c], (float[4096]){0}, 4096 * sizeof(float)), 0);
    }
}

- (void)makePlayerWithBitPerfect:(BOOL)bitPerfect {
    [self makePlayer];
    [_player setBitPerfectOutput:bitPerfect exclusiveOutput:NO enableFX:NO allowAnyDevice:NO];
    [_player runSyncOnQueue:^{}];
}

- (NSUInteger)firstIndexAfter:(NSUInteger)frames {
    return (frames + 255) / 256 * 256; // the first whole slice the declick has left
}

- (void)testClosingTheMeterRemovesAStageUsedOnlyForMetering {
    [self makePlayerWithBitPerfect:NO];
    [self playTrack:[VibeTestTrack withURL:_files[1]]];
    for (NSNumber *enabled in @[@NO, @YES, @NO, @YES]) {
        _player.outputMeterEnabled = enabled.boolValue;
        [self render:4096];
        XCTAssertEqual(_player.outputLevels.peak > 0, enabled.boolValue);
        XCTAssertFalse(_player.soundEffectsProcessing);
        NSArray *stages = [_player.audioPathSnapshot filteredArrayUsingPredicate:
            [NSPredicate predicateWithFormat:@"stage == %@", @"listening"]];
        XCTAssertEqualObjects(stages.firstObject[@"present"], enabled);
    }
}

- (void)testSwitchingOnFlatEQWithTheMeterOpenLeavesEverySampleAlone {
    for (NSNumber *bits in @[@16, @24]) {
        [self makePlayerWithBitPerfect:NO];
        _player.dither = YES;
        [_player debugSetOutputBits:bits.unsignedIntValue deviceVolumeDecibels:0];
        [self playTrack:[VibeTestTrack withURL:_files[1]]];
        [self render:4096];
        NSNumber *renders = _player.debugRenderCounts[@"ditherRenders"];
        _player.outputMeterEnabled = YES;
        VibeMutableListeningSettings *flat = [VibeListeningSettings.neutralSettings mutableCopy];
        flat.eqEnabled = YES;
        flat.bands = @[[VibeEQBand bandWithType:VibeEQBandTypeLowShelf frequency:160 gainDB:0 q:0.7],
                       [VibeEQBand bandWithType:VibeEQBandTypePeak frequency:1000 gainDB:0 q:0.7],
                       [VibeEQBand bandWithType:VibeEQBandTypeHighShelf frequency:4000 gainDB:0 q:0.7]];
        _player.listening = flat;
        [self render:4096];
        XCTAssertGreaterThan(_player.outputLevels.peak, 0);
        XCTAssertFalse(_player.soundEffectsProcessing);
        XCTAssertEqualObjects(_player.debugRenderCounts[@"ditherRenders"], renders);
        [self assertFile:1 gain:1 from:4096 count:4096 atIndex:4096 in:bits.stringValue];
    }
}

- (void)testTheClipWarningFollowsTheVolumeRampBeforeDither {
    [self makePlayerWithBitPerfect:NO];
    _player.volume = 0.5f;
    [self playTrack:[VibeTestTrack withURL:_files[1]]];
    [self render:4096];
    _player.outputMeterEnabled = YES;
    [self render:1024];
    XCTAssertGreaterThan(_player.outputLevels.peak, 0);
    XCTAssertFalse(_player.soundEffectsProcessing);
    // The slowly rising file starts at 0.125. The shelf takes it over
    // full scale, but the half-volume fader divides it by eight.
    VibeMutableListeningSettings *s = [VibeListeningSettings.neutralSettings mutableCopy];
    s.eqEnabled = YES;
    s.preampAutomatic = NO;
    s.bands = @[[VibeEQBand bandWithType:VibeEQBandTypeLowShelf frequency:1000 gainDB:20 q:0.7]];
    _player.listening = s;
    [self render:8192];
    XCTAssertFalse(_player.listeningClipping);
    XCTAssertEqualWithAccuracy(_player.outputLevels.peak, VibeCodedSample(1, 13311) * 10 / 8, 0.003);
    XCTAssertEqual(_player.outputLevels.gainReductionDB, 0);
    _player.outputMeterEnabled = NO;
    _player.volume = 1;
    [self render:8192];
    XCTAssertTrue(_player.listeningClipping);
    XCTAssertEqual(_player.outputLevels.peak, 0);
}

#pragma mark - Dither

// A file played as it is reaches the output bit for bit, dither on: the
// declick's slices are rounded, and every slice after is the file's.
- (void)testAFilePlayedAsItIsStaysBitIdentical {
    for (NSNumber *bits in @[@16, @24]) {
        NSString *when = [NSString stringWithFormat:@"%@ bits", bits];
        [self makePlayerWithBitPerfect:NO];
        _player.dither = YES;
        [_player debugSetOutputBits:bits.unsignedIntValue deviceVolumeDecibels:0];
        [self playTrack:[VibeTestTrack withURL:_files[1]]];
        [self render:8192];
        NSUInteger first = [self firstIndexAfter:kCodedDeclickFrames];
        [self assertFile:1 gain:1 from:(uint32_t)first count:8192 - first atIndex:first in:when];
        NSDictionary *counts = _player.debugRenderCounts;
        XCTAssertEqualObjects(counts[@"dither"], @YES, @"%@", when);
        XCTAssertEqualObjects(counts[@"ditherOutputBits"], bits, @"%@", when);
        XCTAssertEqualObjects(counts[@"ditherBits"], @0, @"%@: an untouched slice reports no depth", when);
        XCTAssertGreaterThan([counts[@"ditherRenders"] unsignedLongLongValue], 0u, @"%@: the declick wasn't dithered", when);
    }
}

// A volume below full changes the samples, so they land on the output's grid,
// within a rounding and a draw of the volume's product. That holds under
// bit-perfect output too.
- (void)testAVolumeBelowFullIsDitheredEvenUnderBitPerfect {
    for (NSNumber *bitPerfect in @[@NO, @YES]) {
        NSString *when = bitPerfect.boolValue ? @"bit-perfect" : @"ordinary";
        [self makePlayerWithBitPerfect:bitPerfect.boolValue];
        _player.dither = YES;
        _player.volume = 0.5f; // a gain of 1/8
        [_player debugSetOutputBits:16 deviceVolumeDecibels:0];
        [self playTrack:[VibeTestTrack withURL:_files[1]]];
        [self render:8192];
        NSUInteger first = [self firstIndexAfter:kCodedDeclickFrames];
        double scale = 32768;
        double worst = 0;
        NSUInteger moved = 0;
        for (NSUInteger i = first; i < 8192; i++) {
            const float *frame = [self frame:i];
            double expected = 0.125 * VibeCodedSample(1, (uint32_t)i);
            double lsbs = frame[0] * scale;
            XCTAssertEqual(lsbs, round(lsbs), @"%@: frame %lu is off the 16-bit grid", when, (unsigned long)i);
            if (lsbs != round(lsbs)) return;
            worst = MAX(worst, fabs(lsbs - expected * scale));
            moved += lsbs != round(expected * scale);
        }
        XCTAssertLessThanOrEqual(worst, 1.5, @"%@: a rounding and one draw at most", when);
        XCTAssertGreaterThan(moved, 0u, @"%@: the noise never moved a sample", when);
        XCTAssertEqualObjects(_player.debugRenderCounts[@"ditherBits"], @16, @"%@", when);
        XCTAssertFalse(_player.soundEffectsProcessing, @"the fader and dither are output stages");
    }
}

// A float output, or 32 bits, passes through: the volume's product is the
// output, sample for sample.
- (void)testFloatAnd32BitOutputsPassThrough {
    for (NSNumber *bits in @[@0, @32]) {
        NSString *when = [NSString stringWithFormat:@"%@ bits", bits];
        [self makePlayerWithBitPerfect:NO];
        _player.dither = YES;
        _player.volume = 0.5f;
        [_player debugSetOutputBits:bits.unsignedIntValue deviceVolumeDecibels:0];
        [self playTrack:[VibeTestTrack withURL:_files[1]]];
        [self render:4096];
        NSUInteger first = [self firstIndexAfter:kCodedDeclickFrames];
        [self assertFile:1 gain:0.125f from:(uint32_t)first count:4096 - first atIndex:first in:when];
        XCTAssertEqualObjects(_player.debugRenderCounts[@"ditherBits"], @0, @"%@", when);
    }
}

#pragma mark - Loudness compensation

// At full volume the stage is never built, and the file plays exactly.
- (void)testCompensationAtFullVolumeLeavesTheFileExact {
    [self makePlayerWithBitPerfect:NO];
    _player.loudnessCompensationStrength = 1;
    [self playTrack:[VibeTestTrack withURL:_files[1]]];
    [self render:8192];
    [self assertFile:1 gain:1 from:kCodedDeclickFrames count:8192 - kCodedDeclickFrames
             atIndex:kCodedDeclickFrames in:@"full volume"];
    NSDictionary *counts = _player.debugRenderCounts;
    XCTAssertEqualObjects(counts[@"loudnessCompensation"], @NO);
    XCTAssertEqualObjects(counts[@"loudnessCompensationBassBoost"], @0);
    XCTAssertFalse(_player.soundEffectsProcessing);
    [_player debugSetOutputBits:0 deviceVolumeDecibels:-20];
    XCTAssertFalse(_player.soundEffectsProcessing, @"publishing a boost has not rendered it yet");
    [self render:2048];
    XCTAssertTrue(_player.soundEffectsProcessing);
    XCTAssertGreaterThan([_player.debugRenderCounts[@"loudnessCompensationBassBoost"] doubleValue], 0);
}

// The level heard sums the fader's cube law in dB and the device's volume.
// Bit-perfect output leaves the stage out and keeps the setting.
- (void)testTheAttenuationSumsBothVolumesAndBitPerfectLeavesItOut {
    [self makePlayerWithBitPerfect:YES];
    _player.loudnessCompensationStrength = 1;
    _player.volume = 0.5f;
    [_player debugSetOutputBits:24 deviceVolumeDecibels:-10];
    [self playTrack:[VibeTestTrack withURL:_files[1]]];
    [self render:4096];
    NSDictionary *counts = _player.debugRenderCounts;
    XCTAssertEqualObjects(counts[@"loudnessCompensation"], @NO, @"bit-perfect output hosted the stage");
    XCTAssertEqual(_player.loudnessCompensationStrength, 1, @"the setting is kept for later");

    [_player setBitPerfectOutput:NO exclusiveOutput:NO enableFX:NO allowAnyDevice:NO];
    [_player runSyncOnQueue:^{}];
    [self render:1024];
    counts = _player.debugRenderCounts;
    XCTAssertEqualObjects(counts[@"loudnessCompensation"], @YES);
    XCTAssertEqualWithAccuracy([counts[@"loudnessCompensationAttenuation"] doubleValue], -60 * log10(0.5) + 10, 1e-9);
    XCTAssertGreaterThan([counts[@"loudnessCompensationBassBoost"] doubleValue], 5);

    _player.loudnessCompensationStrength = 0;
    [_player runSyncOnQueue:^{}];
    counts = _player.debugRenderCounts;
    XCTAssertEqualObjects(counts[@"loudnessCompensationAttenuation"], @0, @"off is no attenuation");
    [self render:1024];
    XCTAssertEqualObjects(_player.debugRenderCounts[@"loudnessCompensationBassBoost"], @0);
}

// A volume change crossfades the filters, so the output moves no faster
// than the signal and the volume's own one-slice ramp do. An unfaded change
// of the bass boost would jump by a large part of the signal.
- (void)testAVolumeChangeDoesNotClick {
    [self makePlayerWithBitPerfect:NO];
    _player.loudnessCompensationStrength = 1;
    _player.volume = 0.6f;
    [self playTrack:[VibeTestTrack withURL:_files[1]]];
    [self render:4800];
    for (NSNumber *volume in @[@0.3f, @0.45f, @0.2f, @0.6f]) {
        _player.volume = volume.floatValue;
        [_player runSyncOnQueue:^{}];
        [self render:2400];
    }
    double worst = 0;
    for (NSUInteger i = 1; i < self.capturedFrames; i++) {
        worst = MAX(worst, fabs((double)[self frame:i][0] - [self frame:i - 1][0]));
    }
    XCTAssertLessThan(worst, 0.003, @"a step of %g", worst);
}

- (NSURL *)toneAtRate:(double)rate withBadSample:(BOOL)bad {
    AVAudioFormat *format = [[AVAudioFormat alloc] initStandardFormatWithSampleRate:rate channels:2];
    AVAudioFrameCount frames = (AVAudioFrameCount)rate * 2;
    AVAudioPCMBuffer *buffer = [[AVAudioPCMBuffer alloc] initWithPCMFormat:format frameCapacity:frames];
    buffer.frameLength = frames;
    for (uint32_t i = 0; i < frames; i++) {
        float tone = 0.89125f * sin(2 * M_PI * 50 * i / rate);
        buffer.floatChannelData[0][i] = bad ? (i == 24000 ? NAN : 0) : tone;
        buffer.floatChannelData[1][i] = tone;
    }
    NSURL *url = [_temporary URLByAppendingPathComponent:[NSUUID.UUID.UUIDString stringByAppendingString:@".wav"]];
    XCTAssertNotNil(VibeWriteFixture(url, buffer, NULL));
    return url;
}

- (void)checkPeakWithDeviceCut:(double)deviceCut initialVolume:(float)volume returnToFull:(BOOL)returnToFull {
    NSURL *url = [self toneAtRate:48000 withBadSample:NO];
    for (NSNumber *depth in @[@0, @16, @24]) {
        [self makePlayerWithBitPerfect:NO];
        _player.dither = YES;
        _player.loudnessCompensationStrength = 1;
        _player.volume = volume;
        [_player debugSetOutputBits:depth.unsignedIntValue deviceVolumeDecibels:deviceCut];
        [self playTrack:[VibeTestTrack withURL:url]];
        [self render:3072 block:128];
        if (returnToFull) _player.volume = 1;
        [self render:8192 block:128];
        double peak = 0;
        NSUInteger rails = 0;
        for (NSUInteger i = 3072; i < self.capturedFrames; i++) {
            for (int c = 0; c < 2; c++) {
                double value = [self frame:i][c];
                XCTAssertTrue(isfinite(value));
                peak = fmax(peak, fabs(value));
                rails += fabs(value) >= 1 - 1.0 / 32768;
            }
        }
        XCTAssertGreaterThan(peak, 0.7, @"the tone played");
        XCTAssertLessThanOrEqual(peak, 1, @"depth %@", depth);
        XCTAssertEqual(rails, 0u, @"depth %@", depth);
    }
}

- (void)testDeviceAttenuationProtectsTheOutputAtFullVolume {
    [self checkPeakWithDeviceCut:-20 initialVolume:1 returnToFull:NO];
}

- (void)testFastReturnToFullVolumeProtectsTheRelease {
    [self checkPeakWithDeviceCut:0 initialVolume:0.35f returnToFull:YES];
}

- (void)testSharedAppAndDeviceCutProtectsTheOutput {
    [self checkPeakWithDeviceCut:-14 initialVolume:pow(10, -6.0 / 60) returnToFull:NO];
}

// The left channel carries the mix. The right isolates the same 1 kHz tone,
// so short windows measure the linked gain without leakage from the kick.
- (NSURL *)bassTrack:(double)bassAmplitude kick:(BOOL)kick {
    const double rate = 48000;
    AVAudioFormat *format = [[AVAudioFormat alloc] initStandardFormatWithSampleRate:rate channels:2];
    AVAudioPCMBuffer *buffer = [[AVAudioPCMBuffer alloc] initWithPCMFormat:format frameCapacity:96000];
    buffer.frameLength = buffer.frameCapacity;
    for (NSUInteger i = 0; i < buffer.frameLength; i++) {
        double t = i / rate;
        double bass = kick ? exp(-fmod(t, 0.5) / 0.06) * sin(2 * M_PI * 55 * t) : sin(2 * M_PI * 50 * t);
        float mid = 0.05 * sin(2 * M_PI * 1000 * t);
        buffer.floatChannelData[0][i] = mid + bassAmplitude * bass;
        buffer.floatChannelData[1][i] = mid;
    }
    NSURL *url = [_temporary URLByAppendingPathComponent:[NSUUID.UUID.UUIDString stringByAppendingString:@".wav"]];
    XCTAssertNotNil(VibeWriteFixture(url, buffer, NULL));
    return url;
}

- (void)playBassAtLowAppVolume:(double)bassAmplitude kick:(BOOL)kick {
    NSURL *url = [self bassTrack:bassAmplitude kick:kick];
    [self makePlayerWithBitPerfect:NO];
    _player.loudnessCompensationStrength = 1;
    _player.volume = pow(10, -20.0 / 60);
    [_player debugSetOutputBits:0 deviceVolumeDecibels:0];
    [self playTrack:[VibeTestTrack withURL:url]];
    [self render:96000 block:512];
}

- (double)levelAtHz:(double)hz channel:(int)channel start:(NSUInteger)start count:(NSUInteger)count {
    double real = 0, imag = 0;
    for (NSUInteger i = 0; i < count; i++) {
        double phase = 2 * M_PI * hz * i / 48000;
        double sample = [self frame:start + i][channel];
        real += sample * cos(phase);
        imag += sample * sin(phase);
    }
    return 20 * log10(2 * hypot(real, imag) / count);
}

- (void)testRaisingAppVolumeWithDeviceCutDoesNotLimitOrDuckTheTone {
    [self makePlayerWithBitPerfect:NO];
    _player.loudnessCompensationStrength = 1;
    _player.volume = 0.5f;
    [_player debugSetOutputBits:0 deviceVolumeDecibels:-40];
    [self playTrack:[VibeTestTrack withURL:[self bassTrack:0.9 kick:NO]]];
    [self render:24000];
    NSUInteger start = self.capturedFrames;
    _player.volume = 1;
    [_player runSyncOnQueue:^{}];
    [self render:14400 block:64];

    // The protector takes the first excessive peak straight to its ceiling.
    double peak = 0;
    for (NSUInteger i = start; i < self.capturedFrames; i++) peak = fmax(peak, fabs([self frame:i][0]));
    double settled = [self levelAtHz:1000 channel:1 start:start + 9600 count:4800];
    double lowest = settled;
    for (NSUInteger i = start + 480; i < start + 9600; i += 480) {
        lowest = fmin(lowest, [self levelAtHz:1000 channel:1 start:i count:480]);
    }
    XCTAssertLessThan(peak, 0.99989);
    XCTAssertEqualWithAccuracy(settled, 20 * log10(0.05) - 11.93, 0.1);
    XCTAssertGreaterThanOrEqual(lowest - settled, -0.1, @"settled %g dBFS", settled);

    // Hold the queue for three slices in either direction. The render must
    // keep the old gain until it receives the corresponding filters.
    for (NSNumber *volume in @[@0.5f, @1.0f]) {
        start = self.capturedFrames;
        double before = [self levelAtHz:1000 channel:1 start:start - 480 count:480];
        [_player runSyncOnQueue:^{
            self->_player.volume = volume.floatValue;
            [self render:192 block:64];
        }];
        XCTAssertEqualWithAccuracy([self levelAtHz:1000 channel:1 start:start count:192], before, 0.01);
        [self render:9600 block:64];
        double end = [self levelAtHz:1000 channel:1 start:self.capturedFrames - 480 count:480];
        XCTAssertEqualWithAccuracy(end, volume.floatValue == 1 ? settled : 20 * log10(0.05 * 0.125), 0.01);
        for (NSUInteger i = start + 192 + 64; i < start + 4800; i += 240) {
            XCTAssertEqualWithAccuracy([self levelAtHz:1000 channel:1 start:i count:240], end, 0.1);
        }
    }
}

- (void)testAppAttenuationKeepsTheFullBassBoostAndMidrangeLevel {
    [self playBassAtLowAppVolume:0 kick:NO];
    double reference = [self levelAtHz:1000 channel:0 start:48000 count:48000];
    XCTAssertEqualWithAccuracy(reference, 20 * log10(0.05) - 20, 0.1);
    [self playBassAtLowAppVolume:0.9 kick:NO];
    XCTAssertEqualWithAccuracy([self levelAtHz:1000 channel:0 start:48000 count:48000], reference, 0.1);
    double bassGain = [self levelAtHz:50 channel:0 start:48000 count:48000] - 20 * log10(0.9) + 20;
    XCTAssertEqualWithAccuracy(bassGain, VibeLoudnessCompensationResponseDB(50, 20, 48000), 0.1);
}

- (void)testBassKicksAtLowAppVolumeLeaveTheMidrangeSteady {
    [self playBassAtLowAppVolume:0.9 kick:YES];
    for (NSUInteger i = 48000; i < 96000; i += 480) {
        XCTAssertEqualWithAccuracy([self levelAtHz:1000 channel:1 start:i count:480], 20 * log10(0.05) - 20,
                                   0.1, @"window starting at frame %lu", i);
    }
}

- (void)testAChangedVolumeWhilePausedReportsTheNewCurve {
    [self makePlayerWithBitPerfect:NO];
    _player.loudnessCompensationStrength = 1;
    _player.volume = 0.5f;
    [self playTrack:[VibeTestTrack withURL:_files[1]]];
    [self render:2048];
    [_player pause];
    [self render:2048];
    _player.volume = 0.25f;
    double newCut = -60 * log10(0.25);
    XCTAssertEqualWithAccuracy([_player.debugRenderCounts[@"loudnessCompensationBassBoost"] doubleValue],
                               VibeLoudnessCompensationResponseDB(50, newCut, 48000), 0.001);
}

- (void)testOneNonfiniteChannelRecoversWithoutMutingItsNeighbour {
    NSURL *url = [self toneAtRate:48000 withBadSample:YES];
    for (NSNumber *on in @[@YES, @NO]) {
        [self makePlayerWithBitPerfect:NO];
        _player.dither = YES;
        _player.loudnessCompensationStrength = on.boolValue ? 1 : 0;
        _player.volume = 0.1f;
        [_player debugSetOutputBits:16 deviceVolumeDecibels:0];
        [self playTrack:[VibeTestTrack withURL:url]];
        [self render:48000];
        double badPeak = 0, goodPeak = 0;
        for (NSUInteger i = 24000; i < self.capturedFrames; i++) {
            const float *frame = [self frame:i];
            XCTAssertTrue(isfinite(frame[0]) && isfinite(frame[1]));
            badPeak = fmax(badPeak, fabs(frame[0]));
            goodPeak = fmax(goodPeak, fabs(frame[1]));
        }
        XCTAssertLessThanOrEqual(badPeak, 1.0 / 32768);
        XCTAssertGreaterThan(goodPeak, 0.0005);
    }
}

- (void)testIdleEffectsAndTheFirstPitchHistorySlicePlayTheFileExactly {
    [self makePlayerWithBitPerfect:NO];
    [_player setBitPerfectOutput:NO exclusiveOutput:NO enableFX:YES allowAnyDevice:NO];
    _player.dither = YES;
    [_player debugSetOutputBits:16 deviceVolumeDecibels:0];
    [self playTrack:[VibeTestTrack withURL:_files[1]]];
    [self render:4096];
    [self assertFile:1 gain:1 from:1024 count:3072 atIndex:1024 in:@"idle FX"];
    _player.pitch = 5;
    [_player runSyncOnQueue:^{}];
    [self render:512 block:512];
    [self assertFile:1 gain:1 from:4096 count:512 atIndex:4096 in:@"pitch history"];
    [self render:512 block:512];
    XCTAssertEqualObjects(_player.debugRenderCounts[@"ditherBits"], @16);
}

- (void)testLoudnessWarmupAndItsLastWetSliceReportWhatPlayed {
    [self makePlayerWithBitPerfect:NO];
    _player.dither = YES;
    [_player debugSetOutputBits:16 deviceVolumeDecibels:0];
    [self playTrack:[VibeTestTrack withURL:_files[1]]];
    [self render:2048];
    _player.loudnessEqualization = YES;
    [self render:256];
    XCTAssertEqualObjects(_player.debugRenderCounts[@"ditherBits"], @0, @"dry warm-up");
    [self render:8192];
    XCTAssertEqualObjects(_player.debugRenderCounts[@"ditherBits"], @16);
    _player.loudnessEqualization = NO;
    [self render:4096 block:4096];
    XCTAssertEqualObjects(_player.debugRenderCounts[@"ditherBits"], @16, @"the fade ended inside this call");
    [self render:256];
    XCTAssertEqualObjects(_player.debugRenderCounts[@"ditherBits"], @0);
}

- (void)testListeningFadeToNeutralStillDithersItsLastSlice {
    [self makePlayerWithBitPerfect:NO];
    _player.dither = YES;
    [_player debugSetOutputBits:16 deviceVolumeDecibels:0];
    [self playTrack:[VibeTestTrack withURL:_files[1]]];
    VibeMutableListeningSettings *settings = [VibeListeningSettings.neutralSettings mutableCopy];
    settings.swapChannels = YES;
    _player.listening = [settings copy];
    [self render:4096];
    _player.listening = VibeListeningSettings.neutralSettings;
    [self render:4096 block:4096];
    XCTAssertEqualObjects(_player.debugRenderCounts[@"ditherBits"], @16);
    [self render:256];
    XCTAssertEqualObjects(_player.debugRenderCounts[@"ditherBits"], @0);
}

- (void)testVolumeBurstQueuesOneRefreshAndAppliesTheLastValue {
    [self makePlayerWithBitPerfect:NO];
    _player.loudnessCompensationStrength = 1;
    [self playTrack:[VibeTestTrack withURL:_files[1]]];
    Method method = class_getInstanceMethod(AudioPlayer.class, @selector(applyLoudnessCompensationOnQueue));
    IMP original = method_getImplementation(method);
    __block NSUInteger calls = 0;
    IMP counting = imp_implementationWithBlock(^(AudioPlayer *player) {
        if (player == self->_player) calls++;
        ((void (*)(id, SEL))original)(player, @selector(applyLoudnessCompensationOnQueue));
    });
    method_setImplementation(method, counting);
    @try {
        [_player runSyncOnQueue:^{
            for (int i = 1; i <= 1000; i++) self->_player.volume = 1 - 0.5f * i / 1000;
        }];
        [_player runSyncOnQueue:^{}];
        XCTAssertEqual(calls, 1u);
        XCTAssertEqualWithAccuracy([_player.debugRenderCounts[@"loudnessCompensationAttenuation"] doubleValue],
                                   -60 * log10(0.5), 1e-8);
    } @finally {
        method_setImplementation(method, original);
        imp_removeBlock(counting);
    }
}

- (void)testBindingReadsAfterSubscriptionAndClearsFactsWhileADeviceIsPending {
    [self makePlayerWithBitPerfect:NO];
    _player.dither = YES;
    _player.loudnessCompensationStrength = 1;
    [self playTrack:[VibeTestTrack withURL:_files[1]]];
    __block _Atomic UInt32 depth = 16;
    dispatch_semaphore_t release = dispatch_semaphore_create(0);
    Method methods[] = {
        class_getClassMethod(CoreAudioUtil.class, @selector(readOutputStream:physicalFormat:availableFormats:count:forDeviceID:)),
        class_getClassMethod(CoreAudioUtil.class, @selector(readOutputVolumeDecibels:forDeviceID:)),
        class_getClassMethod(CoreAudioUtil.class, @selector(addPhysicalFormatListener:queue:forStream:)),
        class_getClassMethod(CoreAudioUtil.class, @selector(removePhysicalFormatListener:queue:forStream:)),
        class_getClassMethod(CoreAudioUtil.class, @selector(addOutputLevelListener:queue:forDeviceID:)),
        class_getClassMethod(CoreAudioUtil.class, @selector(removeOutputLevelListener:queue:forDeviceID:)),
    };
    BOOL (^listener)(id, AudioObjectPropertyListenerBlock, dispatch_queue_t, UInt32) =
            ^BOOL(id cls, AudioObjectPropertyListenerBlock block, dispatch_queue_t queue, UInt32 device) { return YES; };
    IMP mocks[] = {
        imp_implementationWithBlock(^BOOL(id cls, AudioStreamID *stream, AudioStreamBasicDescription *format,
                                          AudioStreamRangedDescription **available, UInt32 *count, AudioDeviceID device) {
            if (device == 2 && atomic_load(&depth) == 24) {
                dispatch_semaphore_wait(release, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC));
                atomic_store(&depth, 32);
            }
            *stream = device + 100;
            *format = (AudioStreamBasicDescription){.mFormatID = kAudioFormatLinearPCM, .mBitsPerChannel = atomic_load(&depth)};
            return YES;
        }),
        imp_implementationWithBlock(^BOOL(id cls, Float32 *volume, AudioDeviceID device) {
            *volume = device == 1 ? -20 : 3;
            return YES;
        }),
        imp_implementationWithBlock(^BOOL(id cls, AudioObjectPropertyListenerBlock block, dispatch_queue_t queue, UInt32 stream) {
            if (stream == 101) atomic_store(&depth, 24);
            return YES;
        }),
        imp_implementationWithBlock(listener), imp_implementationWithBlock(listener), imp_implementationWithBlock(listener),
    };
    IMP originals[6];
    for (int i = 0; i < 6; i++) originals[i] = method_setImplementation(methods[i], mocks[i]);
    @try {
        [_player runSyncOnQueue:^{ [self->_player watchOutputFactsOnQueue:1]; }];
        [self settleUntil:^BOOL { return [self->_player.debugRenderCounts[@"ditherOutputBits"] intValue] == 24; }];
        NSDictionary *counts = _player.debugRenderCounts;
        double headroom = [counts[@"loudnessCompensationHeadroom"] doubleValue];
        XCTAssertGreaterThan(headroom, 10);
        XCTAssertEqualWithAccuracy([counts[@"loudnessCompensationAttenuation"] doubleValue], 20 + headroom, 1e-8);
        [_player runSyncOnQueue:^{
            [self->_player stopWatchingOutputFactsOnQueue];
            [self->_player watchOutputFactsOnQueue:2];
        }];
        XCTAssertEqualObjects(_player.debugRenderCounts[@"ditherOutputBits"], @0);
        XCTAssertEqualObjects(_player.debugRenderCounts[@"loudnessCompensationAttenuation"], @0);
        dispatch_semaphore_signal(release);
        [self settleUntil:^BOOL { return [self->_player.debugRenderCounts[@"ditherOutputBits"] intValue] == 32; }];
        _player.volume = 0.5f;
        XCTAssertEqualWithAccuracy([_player.debugRenderCounts[@"loudnessCompensationAttenuation"] doubleValue],
                                   -60 * log10(0.5), 1e-8);
    } @finally {
        dispatch_semaphore_signal(release);
        [_player runSyncOnQueue:^{ [self->_player stopWatchingOutputFactsOnQueue]; }];
        for (int i = 0; i < 6; i++) {
            method_setImplementation(methods[i], originals[i]);
            imp_removeBlock(mocks[i]);
        }
    }
}

- (void)testMuteClearsTheDepthAndPreservesExactSilence {
    [self makePlayerWithBitPerfect:NO];
    _player.dither = YES;
    _player.volume = 0.5f;
    [_player debugSetOutputBits:24 deviceVolumeDecibels:0];
    [self playTrack:[VibeTestTrack withURL:_files[1]]];
    [self render:2048];
    XCTAssertEqualObjects(_player.debugRenderCounts[@"ditherBits"], @24);
    _player.volume = 0;
    [self render:512];
    XCTAssertEqualObjects(_player.debugRenderCounts[@"ditherBits"], @0);
    for (NSUInteger i = 2304; i < 2560; i++) {
        XCTAssertEqual([self frame:i][0], 0);
        XCTAssertEqual([self frame:i][1], 0);
    }
}

- (void)testSpliceDithersOnlyTheConvertedFileIncludingItsBoundarySlice {
    // An odd block size puts the splice in the middle of a callback.
    NSURL *converted = [self toneAtRate:44100 withBadSample:NO];
    NSURL *direct = [self writeFile:1 frames:96000];
    for (NSNumber *firstDirect in @[@YES, @NO]) {
        [self makePlayerWithBitPerfect:NO];
        _player.dither = YES;
        [_player debugSetOutputBits:16 deviceVolumeDecibels:0];
        [self playTrack:[VibeTestTrack withURL:firstDirect.boolValue ? direct : converted]];
        [self queueTrack:[VibeTestTrack withURL:firstDirect.boolValue ? converted : direct]];
        [self render:102000 block:509];
        for (NSUInteger i = 1000; i < self.capturedFrames; i++) {
            float sample = [self frame:i][0];
            BOOL directFrame = (i < 96000) == firstDirect.boolValue;
            if (directFrame) {
                float original = VibeCodedSample(1, (uint32_t)(i % 96000));
                if (sample != original) { XCTFail(@"direct frame %lu changed", i); break; }
            } else if (roundf(sample * 32768) != sample * 32768) {
                XCTFail(@"converted frame %lu missed dither", i);
                break;
            }
        }
    }
}

#pragma mark - The audio path report

// The stages in the order the render runs them: loudness compensation after
// loudness, then the meter, and dither last before the output.
- (void)testTheAudioPathNamesTheChainInOrder {
    [self makePlayerWithBitPerfect:NO];
    VibeMutableListeningSettings *settings = [VibeListeningSettings.neutralSettings mutableCopy];
    settings.eqEnabled = YES;
    settings.eqOptions = VibeEQAdaptiveQ | VibeEQNaturalTreble;
    settings.bands = @[[VibeEQBand bandWithType:VibeEQBandTypePeak frequency:12000 gainDB:6 q:1]];
    _player.listening = settings;
    _player.dither = YES;
    _player.loudnessCompensationStrength = 1;
    _player.volume = 0.5f;
    [_player debugSetOutputBits:16 deviceVolumeDecibels:0];
    [self playTrack:[VibeTestTrack withURL:_files[1]]];
    [self render:4096];
    NSMutableArray<NSString *> *names = [NSMutableArray array];
    NSDictionary *compensation = nil, *dither = nil;
    for (NSDictionary *stage in _player.audioPathSnapshot) {
        [names addObject:stage[@"stage"]];
        BOOL isEQ = [stage[@"stage"] isEqual:@"listening"];
        if (isEQ || [stage[@"stage"] isEqual:@"loudnessCompensation"]) {
            NSArray<NSNumber *> *curve = stage[@"responseDB"];
            XCTAssertEqual(curve.count, 65u);
            double rate = [stage[@"sampleRate"] doubleValue];
            for (NSUInteger i = 0; i < curve.count; i += 8) {
                double hz = 20 * pow(fmin(20000, rate / 2) / 20, i / 64.0);
                VibeListeningBiquad filter = VibeEQFilter(VibeEQBandTypePeak, 12000, 6, 1, rate, settings.eqOptions);
                double expected = isEQ ? VibeListeningBiquadResponseDB(filter, hz, rate)
                    : VibeLoudnessCompensationResponseDB(hz, [stage[@"attenuationDB"] doubleValue], rate);
                XCTAssertEqualWithAccuracy(curve[i].doubleValue, expected, 0.0001, @"%@ at %.0f Hz", stage[@"stage"], hz);
            }
        }
        if ([stage[@"stage"] isEqual:@"loudnessCompensation"]) compensation = stage;
        if ([stage[@"stage"] isEqual:@"dither"]) dither = stage;
    }
    NSArray *chain = @[@"varispeed", @"fx", @"listening", @"loudness", @"loudnessCompensation", @"meter", @"dither", @"output"];
    NSUInteger last = 0;
    for (NSString *name in chain) {
        NSUInteger index = [names indexOfObject:name];
        XCTAssertNotEqual(index, NSNotFound, @"%@ is missing from %@", name, names);
        XCTAssertGreaterThanOrEqual(index, last, @"%@ is out of order in %@", name, names);
        last = index;
    }
    XCTAssertEqualObjects(compensation[@"present"], @YES);
    XCTAssertGreaterThan([compensation[@"bassBoostDB"] doubleValue], 5);
    XCTAssertEqualObjects(dither[@"bits"], @16);
    XCTAssertEqualObjects(dither[@"outputBits"], @16);
}

@end
