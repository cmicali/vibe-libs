//
//  AudioVarispeedTests.m
//  vibe-libs
//
//  The pitch stage on its own, through its C API, against a sawtooth ramp:
//  each source frame's value is its position in a period of 65536 frames,
//  exact in float32, and the converter passes a ramp through, since its
//  kernel passes DC and is symmetric. So every output frame reads back as
//  the stage's position, to about 0.004 of a frame, and a skipped or repeated
//  frame anywhere shows. AudioPlayerRenderPitchTests measures quality and
//  the edges through the real render.
//

#import <XCTest/XCTest.h>
#import "AudioVarispeed.h"
#include <stdatomic.h>

static const uint32_t kPeriod = 65536;
static const double kStep = 1.0 / kPeriod;   // a frame's rise
static const uint32_t kMaxFrames = 4096;
// Values either side of the ramp's wrap that are not read. The converter
// rings on the full-scale step there, up to about 9% of it either side
// (Gibbs), so a frame near the wrap can read as a position up to about 6000
// frames from it.
static const double kWrapGuard = 8000;

// The source: the ramp from the frame counter at `context`.
static OSStatus VibeTestRampInput(void *context, const AudioTimeStamp *stamp, UInt32 frames,
                                  AudioBufferList *into) CA_REALTIME_API {
    uint64_t *next = context;
    for (UInt32 c = 0; c < into->mNumberBuffers; c++) {
        float *out = into->mBuffers[c].mData;
        for (UInt32 n = 0; n < frames; n++) {
            out[n] = (float)((double)((*next + n) % kPeriod) * kStep) + (into->mNumberBuffers == 6 ? c * 0.125f : 0);
        }
    }
    *next += frames;
    return noErr;
}

// A stereo song on a 5.1 bus: the ramp on the front pair, on the middle pair
// only until frame 30000, and silence on the last pair. The context names the
// frame counter and the first channel the buffers stand for.
typedef struct {
    uint64_t next;
    uint32_t firstChannel;
} VibeTestPairsSource;

static OSStatus VibeTestPairsInput(void *context, const AudioTimeStamp *stamp, UInt32 frames,
                                   AudioBufferList *into) CA_REALTIME_API {
    VibeTestPairsSource *source = context;
    for (UInt32 b = 0; b < into->mNumberBuffers; b++) {
        uint32_t c = source->firstChannel + b;
        float *out = into->mBuffers[b].mData;
        for (UInt32 n = 0; n < frames; n++) {
            uint64_t at = source->next + n;
            float ramp = (float)((double)(at % kPeriod) * kStep);
            out[n] = c < 2 ? ramp : c < 4 && at < 30000 ? ramp + 0.25f : 0;
        }
    }
    source->next += frames;
    return noErr;
}

// One frame's step from the last, in frames, across the ramp's wrap; NAN when
// either frame is too near the wrap to read.
static double VibeTestStep(double previous, double current) {
    if (previous < kWrapGuard || previous > kPeriod - kWrapGuard || current < kWrapGuard || current > kPeriod - kWrapGuard) {
        return NAN;
    }
    double step = current - previous;
    return step < -(double)kPeriod / 2 ? step + kPeriod : step;
}

@interface AudioVarispeedTests : XCTestCase
@end

@implementation AudioVarispeedTests

// A seeded random schedule of pitches, zero among them, and slice sizes from
// 1 to 4096, with every replaced table retired at once. A slice the converter
// renders moves each frame between 0.82 and 1.18 frames on. Any other slice,
// zero pitch or a replay, is the source exactly, one frame at a time. The
// frame where the converter joins follows the last direct one, and the one
// where it leaves follows the converter's next position.
- (void)checkRandomScheduleWithChannels:(uint32_t)channels seed:(uint32_t)seed {
    __block uint32_t state = seed;
    uint32_t (^random)(uint32_t) = ^uint32_t(uint32_t bound) {
        state = state * 1664525u + 1013904223u;
        return (state >> 8) % bound;
    };
    VibeVarispeed *stage = VibeVarispeedCreate(channels, kMaxFrames);
    float *left = calloc(channels * kMaxFrames, sizeof(float));
    VibeStereoBufferList out = { channels, {{0}} };
    for (uint32_t c = 0; c < channels; c++) {
        out.mBuffers[c] = (AudioBuffer){1, 0, left + c * kMaxFrames};
    }
    AudioTimeStamp stamp = {0};
    uint64_t source = 0, frames = 0;
    double previous = NAN;
    BOOL previousConverted = NO, everConverted = NO;
    NSUInteger slices = 0, failures = 0;
    while (frames < 600000 && failures < 5) {
        if (random(100) < 15) {
            uint32_t pick = random(10);
            double percent = pick < 3 ? 0 : pick == 3 ? 16 : pick == 4 ? -16 : pick == 5 ? 0.1 * ((int)random(3) - 1)
                                                                                         : ((double)random(3201) - 1600) / 100;
            VibeVarispeedTable *replaced = NULL;
            XCTAssertTrue(VibeVarispeedSetPitch(stage, percent, &replaced));
            if (replaced) {
                VibeVarispeedRetire(stage, replaced);
            }
        }
        UInt32 count = 1 + random(random(4) ? 600 : kMaxFrames);
        BOOL converted = VibeVarispeedEngaged(stage) && VibeVarispeedWanted(stage);
        for (uint32_t c = 0; c < channels; c++) out.mBuffers[c].mDataByteSize = count * (UInt32)sizeof(float);
        XCTAssertEqual(VibeVarispeedRender(stage, VibeTestRampInput, &source, &stamp, count, (AudioBufferList *)&out), noErr);
        for (uint32_t c = 1; c < channels; c++) {
            float *samples = out.mBuffers[c].mData;
            float offset = channels == 6 ? c * 0.125f : 0;
            for (UInt32 n = 0; n < count; n++) {
                if (!(fabsf(samples[n] - left[n] - offset) < 0.00001f)) {
                    XCTFail(@"channel %u lost its offset at frame %u", c, n);
                    break;
                }
            }
        }
        for (UInt32 n = 0; n < count && failures < 5; n++) {
            double position = left[n] / kStep, step = VibeTestStep(previous, position);
            if (!isfinite(left[n])) {
                XCTFail(@"slice %lu frame %u: not finite", (unsigned long)slices, n);
                failures++;
                continue;
            }
            if (!converted && position != round(position)) {
                XCTFail(@"slice %lu frame %u: a direct frame is not the source's: %.4f", (unsigned long)slices, n, position);
                failures++;
            }
            if (!isnan(step)) {
                BOOL edge = n == 0 && converted != previousConverted;
                double low = converted ? 0.82 : 1, high = converted ? 1.18 : 1;
                if (edge) {
                    // Joining: the frame after the last direct one. Leaving:
                    // the converter's next position, rounded.
                    low = converted ? 0.95 : 0.3;
                    high = converted ? 1.05 : 1.7;
                }
                if (step < low - 1e-9 || step > high + 1e-9) {
                    XCTFail(@"slice %lu frame %u (%@%@): stepped %.4f frames", (unsigned long)slices, n,
                            converted ? @"converted" : @"direct", edge ? @", an edge" : @"", step);
                    failures++;
                }
            }
            previous = position;
        }
        previousConverted = converted;
        everConverted |= converted;
        frames += count;
        slices++;
    }
    free(left);
    XCTAssertTrue(everConverted, @"the schedule never engaged the converter");
    XCTAssertGreaterThan(VibeVarispeedRenders(stage), 0ull);
    VibeVarispeedFree(stage);
}

- (void)testARandomScheduleSkipsAndRepeatsNoFrame {
    for (uint32_t seed = 1; seed <= 4; seed++) {
        [self checkRandomScheduleWithChannels:2 seed:seed * 7919];
    }
}

- (void)testPitchKeepsAllSixChannelsInStep {
    [self checkRandomScheduleWithChannels:6 seed:12345];
}

// Each pair of a six-channel stage plays what a stereo stage plays from that
// pair alone, frame for frame. So a pair skipped once it falls silent loses
// none of its tail.
- (void)testSilentPairsMatchAStereoStage {
    VibeVarispeed *surround = VibeVarispeedCreate(6, kMaxFrames);
    VibeVarispeed *pairs[3];
    VibeTestPairsSource sources[4] = {{0, 0}, {0, 0}, {0, 2}, {0, 4}};
    for (int p = 0; p < 3; p++) pairs[p] = VibeVarispeedCreate(2, kMaxFrames);
    VibeVarispeed *stages[4] = {surround, pairs[0], pairs[1], pairs[2]};
    for (int s = 0; s < 4; s++) {
        VibeVarispeedTable *replaced = NULL;
        XCTAssertTrue(VibeVarispeedSetPitch(stages[s], 5, &replaced));
        if (replaced) VibeVarispeedRetire(stages[s], replaced);
    }
    const UInt32 slice = 512;
    float *wide = calloc(6 * slice, sizeof(float)), *narrow = calloc(2 * slice, sizeof(float));
    VibeStereoBufferList wideOut = { 6, {{0}} }, narrowOut = { 2, {{0}} };
    for (uint32_t c = 0; c < 6; c++) wideOut.mBuffers[c] = (AudioBuffer){1, slice * (UInt32)sizeof(float), wide + c * slice};
    for (uint32_t c = 0; c < 2; c++) narrowOut.mBuffers[c] = (AudioBuffer){1, slice * (UInt32)sizeof(float), narrow + c * slice};
    AudioTimeStamp stamp = {0};
    BOOL heard = NO;
    for (uint64_t done = 0; done < 60000; done += slice) {
        XCTAssertEqual(VibeVarispeedRender(surround, VibeTestPairsInput, &sources[0], &stamp, slice, (AudioBufferList *)&wideOut), noErr);
        for (int p = 0; p < 3; p++) {
            XCTAssertEqual(VibeVarispeedRender(pairs[p], VibeTestPairsInput, &sources[p + 1], &stamp, slice,
                                               (AudioBufferList *)&narrowOut), noErr);
            for (uint32_t c = 0; c < 2; c++) {
                if (memcmp(wide + (2 * p + c) * slice, narrow + c * slice, slice * sizeof(float)) != 0) {
                    for (UInt32 n = 0; n < slice; n++) {
                        if (wide[(2 * p + c) * slice + n] != narrow[c * slice + n]) {
                            XCTFail(@"channel %u differs at frame %llu", 2 * p + c, done + n);
                            break;
                        }
                    }
                }
            }
            if (p == 1 && VibeVarispeedEngaged(surround)) {
                for (UInt32 n = 0; n < slice; n++) heard |= narrow[n] != 0;
            }
        }
    }
    XCTAssertTrue(VibeVarispeedEngaged(surround));
    XCTAssertTrue(heard, @"the middle pair played through the converter");
    for (UInt32 n = 0; n < slice; n++) {
        XCTAssertEqual(wide[2 * slice + n], 0.0f, @"the middle pair ends silent");
        XCTAssertEqual(wide[4 * slice + n], 0.0f);
    }
    free(wide);
    free(narrow);
    for (int s = 0; s < 4; s++) VibeVarispeedFree(stages[s]);
}

- (void)testARandomScheduleSkipsAndRepeatsNoFrameInMono {
    [self checkRandomScheduleWithChannels:1 seed:104729];
}

// The pitch moved from another thread while the render runs, the way the
// player queue moves it: a replaced table is retired only once the render is
// seen outside the stage. Every frame steps on between 0.3 and 1.7 frames,
// so nothing is skipped, repeated or torn whatever lands mid-slice. Settled
// at zero after, the stage is the source exactly. Run it under the thread
// sanitizer when the stage's threading changes.
- (void)testPitchChangesFromAnotherThreadKeepTheStreamWhole {
    VibeVarispeed *stage = VibeVarispeedCreate(2, kMaxFrames);
    __block _Atomic int inside = 0, done = 0;
    dispatch_semaphore_t finished = dispatch_semaphore_create(0);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        uint32_t state = 31337;
        while (!atomic_load(&done)) {
            state = state * 1664525u + 1013904223u;
            double percent = (state >> 8) % 5 == 0 ? 0 : ((double)((state >> 12) % 3201) - 1600) / 100;
            VibeVarispeedTable *replaced = NULL;
            VibeVarispeedSetPitch(stage, percent, &replaced);
            if (replaced) {
                while (atomic_load(&inside)) {
                }
                VibeVarispeedRetire(stage, replaced);
            }
            usleep(50 + (state >> 20) % 200);
        }
        dispatch_semaphore_signal(finished);
    });
    float left[kMaxFrames], right[kMaxFrames];
    VibeStereoBufferList out = { 2, {{ 1, (UInt32)sizeof(left), left }, { 1, (UInt32)sizeof(right), right }} };
    AudioTimeStamp stamp = {0};
    uint64_t source = 0;
    double previous = NAN;
    uint32_t state = 4242;
    NSUInteger failures = 0;
    for (NSUInteger slice = 0; slice < 20000 && failures < 5; slice++) {
        state = state * 1664525u + 1013904223u;
        UInt32 count = 1 + (state >> 8) % 1024;
        out.mBuffers[0].mDataByteSize = out.mBuffers[1].mDataByteSize = count * (UInt32)sizeof(float);
        atomic_store(&inside, 1);
        VibeVarispeedRender(stage, VibeTestRampInput, &source, &stamp, count, (AudioBufferList *)&out);
        atomic_store(&inside, 0);
        for (UInt32 n = 0; n < count && failures < 5; n++) {
            double position = left[n] / kStep, step = VibeTestStep(previous, position);
            if (!isfinite(left[n]) || left[n] != right[n] || (!isnan(step) && (step < 0.3 || step > 1.7))) {
                XCTFail(@"slice %lu frame %u: %.4f after %.4f", (unsigned long)slice, n, position, previous);
                failures++;
            }
            previous = position;
        }
    }
    atomic_store(&done, 1);
    XCTAssertEqual(dispatch_semaphore_wait(finished, dispatch_time(DISPATCH_TIME_NOW, VIBE_TEST_HANG_TIMEOUT * NSEC_PER_SEC)), 0);
    VibeVarispeedTable *replaced = NULL;
    VibeVarispeedSetPitch(stage, 0, &replaced);
    for (int settle = 0; settle < 4; settle++) {
        VibeVarispeedRender(stage, VibeTestRampInput, &source, &stamp, kMaxFrames, (AudioBufferList *)&out);
    }
    for (UInt32 n = 0; n < kMaxFrames; n++) {
        double position = left[n] / kStep;
        if (position != round(position) || (n && VibeTestStep(left[n - 1] / kStep, position) != 1 &&
                                            !isnan(VibeTestStep(left[n - 1] / kStep, position)))) {
            XCTFail(@"settled at zero, frame %u is not the source's: %.4f", n, position);
            break;
        }
    }
    VibeVarispeedFree(stage);
}

- (void)testZeroPitchIsTheSourceAtEverySliceSize {
    VibeVarispeed *stage = VibeVarispeedCreate(2, kMaxFrames);
    float left[kMaxFrames], right[kMaxFrames];
    VibeStereoBufferList out = { 2, {{ 1, (UInt32)sizeof(left), left }, { 1, (UInt32)sizeof(right), right }} };
    AudioTimeStamp stamp = {0};
    uint64_t source = 0;
    for (UInt32 count = 1; count <= kMaxFrames; count = count < 64 ? count + 1 : count * 2 - 1) {
        uint64_t first = source;
        out.mBuffers[0].mDataByteSize = out.mBuffers[1].mDataByteSize = count * (UInt32)sizeof(float);
        VibeVarispeedRender(stage, VibeTestRampInput, &source, &stamp, count, (AudioBufferList *)&out);
        for (UInt32 n = 0; n < count; n++) {
            float expected = (float)((double)((first + n) % kPeriod) * kStep);
            if (left[n] != expected || right[n] != expected) {
                XCTFail(@"a slice of %u: frame %u is not the source's", count, n);
                break;
            }
        }
    }
    XCTAssertEqual(VibeVarispeedHistoryWrites(stage), 0ull);
    XCTAssertEqual(VibeVarispeedRenders(stage), 0ull);
    VibeVarispeedFree(stage);
}

@end
