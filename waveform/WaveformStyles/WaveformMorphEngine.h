//
//  WaveformMorphEngine.h
//  vibe-libs
//

#import <QuartzCore/QuartzCore.h>
#import <Foundation/Foundation.h>

#include <vector>

NS_ASSUME_NONNULL_BEGIN

// The ease's frame clock: a mac view's display link, so the bars ease at the
// screen's rate and stop with the view. Without one the engine ticks a 60 Hz
// NSTimer, as the iOS scrubber, a renderer with no view, and the tests need.
@protocol WaveformMorphClock <NSObject>
// NO while no one can see the frames, as for a view off screen or occluded.
// The engine then lands every change at once, in one rebuild.
@property (nonatomic, readonly) BOOL canTick;
// Calls tick on main once a frame until stop.
- (void)startWithTick:(void (^)(void))tick;
- (void)stop;
@end

// The morph engine both renderer families share: the sample vectors, the
// ease and the retarget decision tree. Renderers keep only the fill and the
// geometry. Do not duplicate it per family. C++: .mm importers only.
//
// An exponential approach (~0.2s), so a new target mid-morph bends the motion
// rather than restarting it.
@interface WaveformMorphEngine : NSObject

// vscale maps view height to pixels per sample unit, for the frame-skip
// heuristic. rebuild redraws the caller's layers from displayedSamples;
// capture the renderer weakly in it.
- (instancetype)initWithVScale:(CGFloat (^)(CGFloat height))vscale
                       rebuild:(void (^)(void))rebuild;

// updateWaveform:'s one target entry point. window is the stretch of size
// the picture covers, in the caller's own units, compare-only: size and
// window are the geometry. identity is the waveform pointer (NULL: the
// collapsed all-zero target), compare-only: it cannot false-match because
// the view retains the old waveform while a new one is allocated. relaid says
// the samples now stand for other frames: a renderer whose samples are a
// step's columns over a window says so when either changes.
//
// Same identity and count, not relaid, skip the fill; only a geometry change
// rebuilds, which a scroll of the window is. Otherwise fill() runs synchronously on a reused buffer. Then:
// rebuild instantly on a geometry change. A nil/non-nil flip with unchanged
// samples also rebuilds: silent tracks need hairlines. Changed content eases.
// A settled waveform's layout or count change installs at once. One that
// eases carries the displayed samples over first: through remap, which
// rewrites them for the new layout beside the new target, or without one, by
// nearest bar.
- (void)updateTargetForSize:(CGSize)size
                     window:(CGRect)window
                   identity:(const void * _Nullable)identity
                     relaid:(BOOL)relaid
                      count:(NSUInteger)count
                       fill:(void (^)(std::vector<float> &target))fill
                      remap:(void (^ _Nullable)(std::vector<float> &displayed,
                                                const std::vector<float> &target))remap;

// The same with one fixed layout and no remap.
- (void)updateTargetForSize:(CGSize)size
                     window:(CGRect)window
                   identity:(const void * _Nullable)identity
                      count:(NSUInteger)count
                       fill:(void (^)(std::vector<float> &target))fill;

// The frame clock; nil ticks at 60 Hz. TRAP: a clock that pauses must have
// its owner call settleImmediately, or the ease waits for frames that never
// come.
@property (nonatomic, strong, nullable) id<WaveformMorphClock> clock;

// For a target input outside the identity (normalize, gain): the next update
// refills rather than taking the fast path.
- (void)invalidateTarget;

// Samples per drawn bar: 1 by default, 2 for the Detailed family's [min, max]
// pairs. The dip rounds outward to it.
@property (nonatomic) NSUInteger samplesPerBar;

// Zeroes the displayed samples in the span and eases them back to the
// unchanged target. No-op without a waveform. The fractions are of the
// samples, for a layout that spans the track once.
- (void)dipDisplayedSamplesFromFraction:(double)from toFraction:(double)to;
// The same over [first, end) ranges of the samples.
- (void)dipDisplayedSampleRanges:(const std::vector<std::pair<size_t, size_t>> &)ranges;

// For a change the fast path cannot see, like a backing-scale flip.
- (void)rebuildNow;

// Lands on the target in one rebuild. Use for unseen renderers to avoid
// repeatedly rebuilding a full-view path.
- (void)settleImmediately;

// For the rebuild callback. Detailed pixel-rounds only when settled: mid-morph
// it would quantize the motion into visible steps.
- (const std::vector<float> &)displayedSamples;
@property (nonatomic, readonly) CGSize size;
// 1 with a waveform (silent and unloaded bins draw a hairline), 0 without
// (collapsed bars vanish). The Detailed family reads it. 3-Band and Spectrum
// keep the hairline always, since an empty view that has settled keeps no
// samples.
@property (nonatomic, readonly) CGFloat barMinHeight;
@property (nonatomic, readonly, getter=isSettled) BOOL settled;

@end

NS_ASSUME_NONNULL_END
