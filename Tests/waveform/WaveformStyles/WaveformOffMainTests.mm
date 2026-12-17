//
//  WaveformOffMainTests.mm
//  vibe-libs
//
//  The morph's injected clock, and pictures drawn off main: a burst lands
//  only its last picture, a renderer swapped out drops its own, and a resize
//  keeps the picture before it, unstretched, until the new one lands.
//

#import <XCTest/XCTest.h>

#import "AudioWaveform.h"
#import "WaveformTestSupport.h"
#import "WaveformMorphEngine.h"
#import "WaveformRendererRegistry.h"
#import "ThreeBandWaveformRenderer.h"

#include <array>
#include <cmath>
#include <vector>

// A clock the test steps by hand.
@interface ManualMorphClock : NSObject <WaveformMorphClock>
@property (nonatomic) BOOL canTick;
@property (nonatomic, readonly) BOOL running;
@property (nonatomic) NSUInteger starts;
@property (nonatomic) NSUInteger stops;
- (void)tick;
@end

@implementation ManualMorphClock {
    void (^_tick)(void);
}

- (instancetype)init {
    if ((self = [super init])) {
        _canTick = YES;
    }
    return self;
}

- (BOOL)running {
    return _tick != nil;
}

- (void)startWithTick:(void (^)(void))tick {
    _starts++;
    _tick = [tick copy];
}

- (void)stop {
    _stops++;
    _tick = nil;
}

- (void)tick {
    if (_tick) {
        _tick();
    }
}

@end

@interface WaveformOffMainTests : XCTestCase
@end

@implementation WaveformOffMainTests

static WaveformMorphEngine *VibeCountingEngine(NSUInteger *rebuilds) {
    return [[WaveformMorphEngine alloc] initWithVScale:^CGFloat(CGFloat height) { return height; }
                                               rebuild:^{ (*rebuilds)++; }];
}

static void (^VibeRamp(float top))(std::vector<float> &) {
    return ^(std::vector<float> &samples) {
        for (size_t i = 0; i < samples.size(); i++) samples[i] = top * (float)(i + 1) / samples.size();
    };
}

#pragma mark - The clock

// The ease runs on the clock it is given, not a timer, and stops it once
// settled.
- (void)testTheEaseRunsOnTheInjectedClock {
    NSUInteger rebuilds = 0;
    WaveformMorphEngine *morph = VibeCountingEngine(&rebuilds);
    ManualMorphClock *clock = [ManualMorphClock new];
    morph.clock = clock;
    [morph updateTargetForSize:CGSizeMake(600, 80) window:CGRectZero identity:(__bridge const void *)self
                         count:60 fill:VibeRamp(1)];
    XCTAssertFalse(morph.isSettled);
    XCTAssertTrue(clock.running);
    XCTAssertEqual(clock.starts, 1u);
    // No timer drives it: a run of the loop moves nothing.
    std::vector<float> before = [morph displayedSamples];
    [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.1]];
    XCTAssertTrue([morph displayedSamples] == before);
    // A frame's ease moves the bars toward their target.
    [clock tick];
    XCTAssertGreaterThan([morph displayedSamples].back(), before.back());
    // Ticks eventually land the exact target, and stop the clock.
    for (int i = 0; i < 400 && !morph.isSettled; i++) {
        [NSThread sleepForTimeInterval:0.002];
        [clock tick];
    }
    XCTAssertTrue(morph.isSettled);
    XCTAssertFalse(clock.running);
    XCTAssertEqual(clock.stops, 1u);
    XCTAssertEqualWithAccuracy([morph displayedSamples].back(), 1.0f, 1e-6);
}

// A clock that cannot tick, as a view off screen has, lands every change at
// once, in one rebuild.
- (void)testAPausedClockLandsEveryChangeAtOnce {
    NSUInteger rebuilds = 0;
    WaveformMorphEngine *morph = VibeCountingEngine(&rebuilds);
    ManualMorphClock *clock = [ManualMorphClock new];
    clock.canTick = NO;
    morph.clock = clock;
    [morph updateTargetForSize:CGSizeMake(600, 80) window:CGRectZero identity:(__bridge const void *)self
                         count:60 fill:VibeRamp(1)];
    XCTAssertTrue(morph.isSettled);
    XCTAssertEqual(clock.starts, 0u);
    XCTAssertEqual(rebuilds, 1u);
    XCTAssertEqualWithAccuracy([morph displayedSamples].back(), 1.0f, 1e-6);
    [morph invalidateTarget];
    [morph updateTargetForSize:CGSizeMake(600, 80) window:CGRectZero identity:(__bridge const void *)self
                         count:60 fill:VibeRamp(0.5f)];
    XCTAssertTrue(morph.isSettled, @"A gain change lands too");
    XCTAssertEqualWithAccuracy([morph displayedSamples].back(), 0.5f, 1e-6);
    rebuilds = 0;
    [morph dipDisplayedSamplesFromFraction:0 toFraction:0.5];
    XCTAssertTrue(morph.isSettled, @"No one would see the sweep's notch");
    XCTAssertEqual(rebuilds, 0u);
}

// A clock that pauses mid-ease: its owner settles the morph, which stops
// the clock and lands the target.
- (void)testSettlingWhenTheClockPausesLandsTheTarget {
    NSUInteger rebuilds = 0;
    WaveformMorphEngine *morph = VibeCountingEngine(&rebuilds);
    ManualMorphClock *clock = [ManualMorphClock new];
    morph.clock = clock;
    [morph updateTargetForSize:CGSizeMake(600, 80) window:CGRectZero identity:(__bridge const void *)self
                         count:60 fill:VibeRamp(1)];
    [clock tick];
    XCTAssertFalse(morph.isSettled);
    clock.canTick = NO;
    [morph settleImmediately];
    XCTAssertTrue(morph.isSettled);
    XCTAssertFalse(clock.running);
    XCTAssertEqualWithAccuracy([morph displayedSamples].back(), 1.0f, 1e-6);
    // A later change lands at once while the clock is paused.
    [morph invalidateTarget];
    [morph updateTargetForSize:CGSizeMake(600, 80) window:CGRectZero identity:(__bridge const void *)self
                         count:60 fill:VibeRamp(0.25f)];
    XCTAssertTrue(morph.isSettled);
    XCTAssertEqual(clock.starts, 1u);
}

// A clock swapped in mid-ease takes the ease over.
- (void)testAClockSwappedMidEaseTakesItOver {
    NSUInteger rebuilds = 0;
    WaveformMorphEngine *morph = VibeCountingEngine(&rebuilds);
    ManualMorphClock *first = [ManualMorphClock new], *second = [ManualMorphClock new];
    morph.clock = first;
    [morph updateTargetForSize:CGSizeMake(600, 80) window:CGRectZero identity:(__bridge const void *)self
                         count:60 fill:VibeRamp(1)];
    morph.clock = second;
    XCTAssertFalse(first.running);
    XCTAssertTrue(second.running);
    XCTAssertFalse(morph.isSettled);
}

// A renderer forwards its clock to its morph.
- (void)testARendererEasesOnItsClock {
    auto waveform = VibeTestSteadyWaveform(4096, {-0.5f, 0.5f, 0.1f});
    WaveformRenderer *renderer = [self rendererForStyle:@"detailed" bounds:CGRectMake(0, 0, 400, 60) scale:2];
    ManualMorphClock *clock = [ManualMorphClock new];
    renderer.morphClock = clock;
    XCTAssertEqual(renderer.morphClock, clock);
    [renderer updateWaveform:CGRectMake(0, 0, 400, 60) progress:0 waveform:waveform.get()];
    XCTAssertFalse(renderer.isSettled);
    XCTAssertTrue(clock.running);
    [renderer settleMorphImmediately];
    XCTAssertTrue(renderer.isSettled);
    XCTAssertFalse(clock.running);
}

#pragma mark - Pictures drawn off main

- (WaveformRenderer *)rendererForStyle:(NSString *)identifier bounds:(CGRect)bounds scale:(CGFloat)scale {
    CALayer *host = [CALayer layer];
    host.contentsScale = scale;
    host.bounds = bounds;
    WaveformRenderer *renderer = [WaveformRendererRegistry rendererForResolvedIdentifier:identifier layer:host
                                                                                  bounds:bounds isDark:YES];
    renderer.normalizesLevels = YES;
    return renderer;
}

static CALayer *VibePictureLayer(WaveformRenderer *renderer) {
    return [renderer isKindOfClass:ThreeBandWaveformRenderer.class] ? [renderer valueForKey:@"_picture"]
                                                                      : [renderer valueForKey:@"_barMask"];
}

static NSData *VibeBytesOf(CALayer *layer) {
    CGImageRef image = (__bridge CGImageRef)layer.contents;
    return image ? CFBridgingRelease(CGDataProviderCopyData(CGImageGetDataProvider(image))) : nil;
}

static std::unique_ptr<AudioWaveform> VibeSwellWaveform(void) {
    std::vector<VibeTestBin> bins(8192);
    std::vector<std::array<float, wavecore::kBandCount>> bands(bins.size());
    for (size_t i = 0; i < bins.size(); i++) {
        float level = 0.1f + 0.8f * (float)std::fabs(std::sin(i * 0.013));
        bins[i] = {-level, level, level * level / 2};
        bands[i] = {level * level / 4, level * level / 8, level * level / 16};
    }
    return VibeTestWaveform(bins, bands);
}

static NSArray<NSString *> *VibeOffMainStyles(void) {
    return @[@"detailed", @"oversampling_detailed_x4", @"wiggle_centered", @"basic", @"three_band", @"spectrum"];
}

// The picture drawn off main is, byte for byte, the one main draws, and it
// lands only on main.
- (void)testAPictureDrawnOffMainMatchesOneDrawnOnMain {
    auto waveform = VibeSwellWaveform();
    CGRect bounds = CGRectMake(0, 0, 500, 60);
    for (NSString *style in VibeOffMainStyles()) {
        WaveformRenderer *onMain = [self rendererForStyle:style bounds:bounds scale:2];
        [onMain updateWaveform:bounds progress:0.3 waveform:waveform.get()];
        [onMain settleMorphImmediately];
        WaveformRenderer *offMain = [self rendererForStyle:style bounds:bounds scale:2];
        offMain.rastersOffMain = YES;
        [offMain updateWaveform:bounds progress:0.3 waveform:waveform.get()];
        [offMain settleMorphImmediately];
        XCTAssertTrue(offMain.hasPendingPicture, @"%@", style);
        [offMain finishPendingPicture];
        XCTAssertFalse(offMain.hasPendingPicture, @"%@", style);
        NSData *expected = VibeBytesOf(VibePictureLayer(onMain));
        XCTAssertNotNil(expected, @"%@", style);
        XCTAssertEqualObjects(VibeBytesOf(VibePictureLayer(offMain)), expected, @"%@", style);
        XCTAssertTrue(CGRectEqualToRect(VibePictureLayer(offMain).frame, VibePictureLayer(onMain).frame), @"%@", style);
    }
}

// A burst of pictures lands only the last: each one main asked for before
// it is dropped, drawn or not. Its last is the exact target.
- (void)testABurstLandsOnlyItsLastPicture {
    auto waveform = VibeSwellWaveform();
    CGRect bounds = CGRectMake(0, 0, 500, 60);
    for (NSString *style in @[@"detailed", @"three_band"]) {
        WaveformRenderer *renderer = [self rendererForStyle:style bounds:bounds scale:2];
        renderer.rastersOffMain = YES;
        renderer.morphClock = [ManualMorphClock new];
        [renderer updateWaveform:bounds progress:0 waveform:waveform.get()];
        for (int i = 0; i < 5; i++) {
            [(ManualMorphClock *)renderer.morphClock tick];
        }
        renderer.gainDB = -6;
        [renderer updateWaveform:bounds progress:0 waveform:waveform.get()];
        [renderer settleMorphImmediately];
        // Each picture lands from a block on main; run them all.
        while (renderer.hasPendingPicture) {
            [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.01]];
        }
        WaveformRenderer *settled = [self rendererForStyle:style bounds:bounds scale:2];
        settled.gainDB = -6;
        [settled updateWaveform:bounds progress:0 waveform:waveform.get()];
        [settled settleMorphImmediately];
        XCTAssertEqualObjects(VibeBytesOf(VibePictureLayer(renderer)), VibeBytesOf(VibePictureLayer(settled)),
                              @"%@", style);
        // A stale picture still in flight never lands over it.
        [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.05]];
        XCTAssertEqualObjects(VibeBytesOf(VibePictureLayer(renderer)), VibeBytesOf(VibePictureLayer(settled)),
                              @"%@", style);
    }
}

// A renderer swapped out mid-raster goes at once, and its picture lands
// nowhere.
- (void)testASwappedOutRendererDropsItsPicture {
    auto waveform = VibeSwellWaveform();
    CGRect bounds = CGRectMake(0, 0, 500, 60);
    CALayer *host = [CALayer layer];
    host.bounds = bounds;
    __weak WaveformRenderer *gone = nil;
    @autoreleasepool {
        WaveformRenderer *renderer = [WaveformRendererRegistry rendererForResolvedIdentifier:@"spectrum" layer:host
                                                                                      bounds:bounds isDark:YES];
        renderer.rastersOffMain = YES;
        [renderer updateWaveform:bounds progress:0 waveform:waveform.get()];
        [renderer settleMorphImmediately];
        XCTAssertTrue(renderer.hasPendingPicture);
        gone = renderer;
    }
    XCTAssertNil(gone, @"The queue holds no renderer");
    XCTAssertEqual(host.sublayers.count, 0u);
    [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.1]];
    XCTAssertEqual(host.sublayers.count, 0u);
}

// A clear drops the picture in flight, and lands nothing to draw.
- (void)testAClearAfterAPictureLandsNothing {
    auto waveform = VibeSwellWaveform();
    CGRect bounds = CGRectMake(0, 0, 500, 60);
    for (NSString *style in @[@"detailed", @"three_band"]) {
        WaveformRenderer *renderer = [self rendererForStyle:style bounds:bounds scale:2];
        renderer.rastersOffMain = YES;
        [renderer updateWaveform:bounds progress:0 waveform:waveform.get()];
        [renderer settleMorphImmediately];
        [renderer updateWaveform:bounds progress:0 waveform:nil];
        [renderer settleMorphImmediately];
        [renderer finishPendingPicture];
        XCTAssertNil(VibePictureLayer(renderer).contents, @"%@", style);
    }
}

// A resize draws off main. Until the new picture lands the old one keeps
// its frame and scale, so it is never stretched; then frame, scale, and
// contents change together.
- (void)testAResizeKeepsThePictureBeforeItUntilTheNewOneLands {
    auto waveform = VibeSwellWaveform();
    for (NSString *style in @[@"detailed", @"wiggle_centered", @"three_band", @"spectrum"]) {
        CGRect bounds = CGRectMake(0, 0, 400, 60);
        WaveformRenderer *renderer = [self rendererForStyle:style bounds:bounds scale:2];
        renderer.rastersOffMain = YES;
        [renderer updateWaveform:bounds progress:0.5 waveform:waveform.get()];
        [renderer settleMorphImmediately];
        [renderer finishPendingPicture];
        CALayer *picture = VibePictureLayer(renderer);
        NSData *before = VibeBytesOf(picture);
        CGRect frameBefore = picture.frame;
        XCTAssertEqualWithAccuracy(frameBefore.size.width, 400, 0.5, @"%@", style);
        CGRect wider = CGRectMake(0, 0, 600, 60);
        renderer.parentLayer.bounds = wider;
        [renderer updateWaveform:wider progress:0.5 waveform:waveform.get()];
        XCTAssertTrue(renderer.isSettled, @"%@: a settled resize does not ease", style);
        XCTAssertTrue(renderer.hasPendingPicture, @"%@", style);
        XCTAssertTrue(CGRectEqualToRect(picture.frame, frameBefore), @"%@: the old picture holds its frame", style);
        XCTAssertEqualObjects(VibeBytesOf(picture), before, @"%@", style);
        [renderer finishPendingPicture];
        XCTAssertEqualWithAccuracy(picture.frame.size.width, 600, 0.5, @"%@", style);
        XCTAssertEqual(picture.contentsScale, 2, @"%@", style);
        CGImageRef image = (__bridge CGImageRef)picture.contents;
        XCTAssertEqual(CGImageGetWidth(image), 1200u, @"%@: the picture fills its frame at its scale", style);
    }
}

// Turning it off lands the picture in flight, and main draws again.
- (void)testTurningItOffLandsThePictureInFlight {
    auto waveform = VibeSwellWaveform();
    CGRect bounds = CGRectMake(0, 0, 500, 60);
    WaveformRenderer *renderer = [self rendererForStyle:@"detailed" bounds:bounds scale:2];
    renderer.rastersOffMain = YES;
    [renderer updateWaveform:bounds progress:0 waveform:waveform.get()];
    [renderer settleMorphImmediately];
    renderer.rastersOffMain = NO;
    XCTAssertFalse(renderer.hasPendingPicture);
    XCTAssertNotNil(VibePictureLayer(renderer).contents);
    CGRect wider = CGRectMake(0, 0, 700, 60);
    [renderer updateWaveform:wider progress:0 waveform:waveform.get()];
    XCTAssertEqualWithAccuracy(VibePictureLayer(renderer).frame.size.width, 700, 0.5, @"Main draws at once");
}

@end
