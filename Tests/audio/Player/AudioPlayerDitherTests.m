//
//  AudioPlayerDitherTests.m
//
//  The whole player on the frame-driven pump, with dither and loudness
//  compensation hosted on its master bus. The output's depth and the device's
//  volume come from the debug seam, since the pump has no device.
//

#import "AudioPlayerCodedTestCase.h"
#import "AudioPlayer+Diagnostics.h"

@interface AudioPlayerDitherTests : AudioPlayerCodedTestCase
@end

@implementation AudioPlayerDitherTests

- (void)makePlayerWithBitPerfect:(BOOL)bitPerfect {
    [self makePlayer];
    [_player setBitPerfectOutput:bitPerfect exclusiveOutput:NO enableFX:NO allowAnyDevice:NO];
    [_player runSyncOnQueue:^{}];
}

- (NSUInteger)firstIndexAfter:(NSUInteger)frames {
    return (frames + 255) / 256 * 256; // the first whole slice the declick has left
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
    _player.loudnessCompensation = YES;
    [self playTrack:[VibeTestTrack withURL:_files[1]]];
    [self render:8192];
    [self assertFile:1 gain:1 from:kCodedDeclickFrames count:8192 - kCodedDeclickFrames
             atIndex:kCodedDeclickFrames in:@"full volume"];
    NSDictionary *counts = _player.debugRenderCounts;
    XCTAssertEqualObjects(counts[@"loudnessCompensation"], @NO);
    XCTAssertEqualObjects(counts[@"loudnessCompensationBassBoost"], @0);
}

// The level heard sums the fader's cube law in dB and the device's volume.
// Bit-perfect output leaves the stage out and keeps the setting.
- (void)testTheAttenuationSumsBothVolumesAndBitPerfectLeavesItOut {
    [self makePlayerWithBitPerfect:YES];
    _player.loudnessCompensation = YES;
    _player.volume = 0.5f;
    [_player debugSetOutputBits:24 deviceVolumeDecibels:-10];
    [self playTrack:[VibeTestTrack withURL:_files[1]]];
    [self render:4096];
    NSDictionary *counts = _player.debugRenderCounts;
    XCTAssertEqualObjects(counts[@"loudnessCompensation"], @NO, @"bit-perfect output hosted the stage");
    XCTAssertTrue(_player.loudnessCompensation, @"the setting is kept for later");

    [_player setBitPerfectOutput:NO exclusiveOutput:NO enableFX:NO allowAnyDevice:NO];
    [_player runSyncOnQueue:^{}];
    counts = _player.debugRenderCounts;
    XCTAssertEqualObjects(counts[@"loudnessCompensation"], @YES);
    XCTAssertEqualWithAccuracy([counts[@"loudnessCompensationAttenuation"] doubleValue], -60 * log10(0.5) + 10, 1e-9);
    XCTAssertGreaterThan([counts[@"loudnessCompensationBassBoost"] doubleValue], 5);

    _player.loudnessCompensation = NO;
    [_player runSyncOnQueue:^{}];
    counts = _player.debugRenderCounts;
    XCTAssertEqualObjects(counts[@"loudnessCompensationAttenuation"], @0, @"off is no attenuation");
    XCTAssertEqualObjects(counts[@"loudnessCompensationBassBoost"], @0);
}

// A volume change crossfades the filters, so the output moves no faster
// than the signal and the volume's own one-slice ramp do. An unfaded change
// of the bass boost would jump by a large part of the signal.
- (void)testAVolumeChangeDoesNotClick {
    [self makePlayerWithBitPerfect:NO];
    _player.loudnessCompensation = YES;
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

#pragma mark - The audio path report

// The stages in the order the render runs them: loudness compensation after
// loudness, then the meter, and dither last before the output.
- (void)testTheAudioPathNamesTheChainInOrder {
    [self makePlayerWithBitPerfect:NO];
    _player.dither = YES;
    _player.loudnessCompensation = YES;
    _player.volume = 0.5f;
    [_player debugSetOutputBits:16 deviceVolumeDecibels:0];
    [self playTrack:[VibeTestTrack withURL:_files[1]]];
    [self render:4096];
    NSMutableArray<NSString *> *names = [NSMutableArray array];
    NSDictionary *compensation = nil, *dither = nil;
    for (NSDictionary *stage in _player.audioPathSnapshot) {
        [names addObject:stage[@"stage"]];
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
