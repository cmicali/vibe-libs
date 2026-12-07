//
//  VibeLoudnessCompensationTests.m
//  vibe-libs
//

#import <XCTest/XCTest.h>
#import "VibeLoudnessCompensation.h"
#include <math.h>
#include <stdatomic.h>
#include <time.h>

@interface VibeLoudnessCompensationTests : XCTestCase
@end

@implementation VibeLoudnessCompensationTests

#pragma mark - The oracle: ISO 226:2003, from the test's own copy of its table

enum { kISOCount = 29 };
static const double kHz[kISOCount] = {
    20, 25, 31.5, 40, 50, 63, 80, 100, 125, 160, 200, 250, 315, 400, 500, 630, 800, 1000, 1250, 1600,
    2000, 2500, 3150, 4000, 5000, 6300, 8000, 10000, 12500,
};
static const double kAf[kISOCount] = {
    0.532, 0.506, 0.480, 0.455, 0.432, 0.409, 0.387, 0.367, 0.349, 0.330, 0.315, 0.301, 0.288, 0.276, 0.267,
    0.259, 0.253, 0.250, 0.246, 0.244, 0.243, 0.243, 0.243, 0.242, 0.242, 0.245, 0.254, 0.271, 0.301,
};
static const double kLu[kISOCount] = {
    -31.6, -27.2, -23.0, -19.1, -15.9, -13.0, -10.3, -8.1, -6.2, -4.5, -3.1, -2.0, -1.1, -0.4, 0.0,
    0.3, 0.5, 0.0, -2.7, -4.1, -1.0, 1.7, 2.5, 1.2, -2.1, -7.1, -11.2, -10.7, -3.1,
};
static const double kTf[kISOCount] = {
    78.5, 68.7, 59.5, 51.1, 44.0, 37.5, 31.5, 26.5, 22.1, 17.9, 14.4, 11.4, 8.6, 6.2, 4.4,
    3.0, 2.2, 2.4, 3.5, 1.7, -1.3, -4.2, -6.0, -5.4, -1.5, 6.0, 12.6, 13.9, 12.3,
};

static double Lp(int i, double phon) {
    double af = 4.47e-3 * (pow(10, 0.025 * phon) - 1.15) + pow(0.4 * pow(10, (kTf[i] + kLu[i]) / 10 - 9), kAf[i]);
    return 10 / kAf[i] * log10(af) - kLu[i] + 94;
}

// The boost at the standard's frequency `i`, `attenuation` under 83 phon,
// matched at 1 kHz (index 17).
static double ISO(int i, double attenuation) {
    return (Lp(i, 83 - attenuation) - Lp(17, 83 - attenuation)) - (Lp(i, 83) - Lp(17, 83));
}

// Held under the cap.
static double Expected(int i, double attenuation) {
    return fmin(ISO(i, attenuation), fmin(12, attenuation));
}

#pragma mark - Measuring the stage

// The stage's impulse response at `attenuation`, once its fade from neutral is over.
static NSData *Impulse(double attenuation, double rate, uint32_t length) {
    VibeLoudnessCompensation *stage = VibeLoudnessCompensationCreate(1, rate);
    VibeLoudnessCompensationSetAttenuation(stage, attenuation);
    float silence[512] = {0};
    float *buffer = silence;
    // Silence through the fade leaves the filters at rest.
    for (int i = 0; i < 8; i++) {
        memset(silence, 0, sizeof(silence));
        VibeLoudnessCompensationRender(stage, &buffer, 512);
    }
    NSMutableData *response = [NSMutableData dataWithLength:length * sizeof(float)];
    float *samples = response.mutableBytes;
    samples[0] = 0.125f; // Stay below peak protection at every boost.
    for (uint32_t offset = 0; offset < length; offset += 512) {
        float *slice = samples + offset;
        VibeLoudnessCompensationRender(stage, &slice, MIN(512u, length - offset));
    }
    VibeLoudnessCompensationFree(stage);
    for (uint32_t i = 0; i < length; i++) samples[i] *= 8;
    return response;
}

static double ResponseDB(NSData *impulse, double frequency, double rate) {
    const float *h = impulse.bytes;
    NSUInteger length = impulse.length / sizeof(float);
    double re = 0, im = 0, w = 2 * M_PI * frequency / rate;
    for (NSUInteger n = 0; n < length; n++) {
        re += h[n] * cos(w * n);
        im -= h[n] * sin(w * n);
    }
    return 10 * log10(re * re + im * im);
}

- (void)testTheMathMatchesTheStandard {
    for (NSNumber *a in @[@10, @20, @30, @40, @60]) {
        for (int i = 0; i < kISOCount; i++) {
            XCTAssertEqualWithAccuracy(VibeLoudnessCompensationISOBoostDB(kHz[i], a.doubleValue), ISO(i, a.doubleValue), 1e-9);
            XCTAssertEqualWithAccuracy(VibeLoudnessCompensationTargetDB(kHz[i], a.doubleValue), Expected(i, a.doubleValue), 1e-9);
        }
        XCTAssertEqualWithAccuracy(VibeLoudnessCompensationISOBoostDB(1000, a.doubleValue), 0, 1e-9, @"matched at 1 kHz");
    }
    XCTAssertEqual(VibeLoudnessCompensationTargetDB(50, 0), 0);
    XCTAssertEqual(VibeLoudnessCompensationTargetDB(50, -6), 0);
    XCTAssertEqual(VibeLoudnessCompensationTargetDB(50, NAN), 0);
    XCTAssertEqual(VibeLoudnessCompensationTargetDB(50, INFINITY), 0);
    XCTAssertEqual(VibeLoudnessCompensationTargetDB(50, 90), VibeLoudnessCompensationTargetDB(50, 83), @"zero phon");
}

// The standard's frequencies, the log midpoints between them, and 16 kHz,
// which holds 12.5 kHz's boost.
- (void)testTheStageIsWithinOneAndAHalfDBOfTheStandard {
    for (NSNumber *rate in @[@8000, @11025, @12000, @16000, @22050, @24000, @25000, @44100, @48000, @192000, @384000]) {
        for (NSNumber *a in @[@10, @20, @30, @40, @60, @77, @83]) {
            NSData *impulse = Impulse(a.doubleValue, rate.doubleValue, 65536);
            for (int i = 0; i < kISOCount; i++) {
                if (kHz[i] > rate.doubleValue / 2) break;
                double measured = ResponseDB(impulse, kHz[i], rate.doubleValue);
                XCTAssertEqualWithAccuracy(measured, Expected(i, a.doubleValue), 1.5,
                                           @"%@ Hz, %@ dB down, at %.0f Hz", rate, a, kHz[i]);
                if (i + 1 < kISOCount && sqrt(kHz[i] * kHz[i + 1]) < rate.doubleValue / 2) {
                    double between = sqrt(kHz[i] * kHz[i + 1]);
                    double expected = fmin((ISO(i, a.doubleValue) + ISO(i + 1, a.doubleValue)) / 2,
                                           fmin(12, a.doubleValue));
                    XCTAssertEqualWithAccuracy(ResponseDB(impulse, between, rate.doubleValue), expected, 1.5,
                                               @"%@ Hz, %@ dB down, at %.0f Hz", rate, a, between);
                }
            }
            if (rate.doubleValue >= 32000) XCTAssertEqualWithAccuracy(ResponseDB(impulse, 16000, rate.doubleValue), Expected(kISOCount - 1, a.doubleValue), 1.5,
                                       @"%@ Hz, %@ dB down, at 16 kHz", rate, a);
            // The stage plays the response the math reports.
            XCTAssertEqualWithAccuracy(ResponseDB(impulse, 1000, rate.doubleValue), 0, 0.0001);
            for (NSNumber *hz in @[@20, @50, @315, @1000, @4000, @12500]) {
                if (hz.doubleValue > rate.doubleValue / 2) continue;
                XCTAssertEqualWithAccuracy(ResponseDB(impulse, hz.doubleValue, rate.doubleValue),
                                           VibeLoudnessCompensationResponseDB(hz.doubleValue, a.doubleValue, rate.doubleValue),
                                           0.0001);
            }
        }
    }
}

- (void)testTheBoostNeverPassesTheCap {
    for (double a = 1; a <= 83; a += 3) {
        NSData *response = Impulse(a, 48000, 8192);
        double cap = fmin(12, a);
        double highest = -INFINITY;
        for (int j = 0; j < 400; j++) {
            double frequency = j ? 5 * pow(4800, (j - 1) / 398.0) : 0;
            highest = fmax(highest, ResponseDB(response, frequency, 48000));
        }
        XCTAssertLessThanOrEqual(highest, cap + 0.00001, @"%.0f dB down", a);
    }
    NSData *impulse = Impulse(40, 48000, 32768);
    for (int j = 0; j < 100; j++) {
        double frequency = 20 * pow(800, j / 99.0);
        XCTAssertLessThanOrEqual(ResponseDB(impulse, frequency, 48000), 12.01, @"at %.0f Hz", frequency);
    }
}

static NSMutableData *Noise(uint32_t frames, uint32_t seed) {
    NSMutableData *data = [NSMutableData dataWithLength:frames * sizeof(float)];
    float *samples = data.mutableBytes;
    srand48(seed);
    for (uint32_t f = 0; f < frames; f++) {
        samples[f] = 0.125f * (float)(drand48() - 0.5);
    }
    return data;
}

static void RenderStereo(VibeLoudnessCompensation *stage, NSMutableData *left, NSMutableData *right, uint32_t slice) {
    uint32_t frames = (uint32_t)(left.length / sizeof(float));
    for (uint32_t offset = 0; offset < frames; offset += slice) {
        float *buffers[2] = {(float *)left.mutableBytes + offset, (float *)right.mutableBytes + offset};
        VibeLoudnessCompensationRender(stage, buffers, MIN(slice, frames - offset));
    }
}

- (void)testNoAttenuationIsBitPerfect {
    VibeLoudnessCompensation *stage = VibeLoudnessCompensationCreate(2, 48000);
    NSMutableData *left = Noise(48000, 1), *right = Noise(48000, 2);
    NSData *leftBefore = [left copy];
    RenderStereo(stage, left, right, 512);
    XCTAssertEqualObjects(left, leftBefore, @"a new stage");
    XCTAssertFalse(VibeLoudnessCompensationEngaged(stage));
    XCTAssertEqual(VibeLoudnessCompensationRenders(stage), 0u);
    XCTAssertEqual(VibeLoudnessCompensationBassBoostDB(stage), 0);

    VibeLoudnessCompensationSetAttenuation(stage, 0);
    RenderStereo(stage, left, right, 512);
    XCTAssertEqualObjects(left, leftBefore, @"no attenuation published");

    // Down, then back up to full: after the 10 ms fade, the input again.
    VibeLoudnessCompensationSetAttenuation(stage, 30);
    left = Noise(4800, 3);
    right = Noise(4800, 4);
    RenderStereo(stage, left, right, 512);
    XCTAssertTrue(VibeLoudnessCompensationEngaged(stage));
    XCTAssertGreaterThan(VibeLoudnessCompensationBassBoostDB(stage), 5);
    VibeLoudnessCompensationSetAttenuation(stage, 0);
    XCTAssertEqual(VibeLoudnessCompensationBassBoostDB(stage), 0);
    left = Noise(480, 5);
    right = Noise(480, 6);
    RenderStereo(stage, left, right, 480);
    XCTAssertTrue(VibeLoudnessCompensationEngaged(stage), @"the slice the fade ended in changed samples");
    uint64_t renders = VibeLoudnessCompensationRenders(stage);
    left = Noise(48000, 7);
    right = Noise(48000, 8);
    leftBefore = [left copy];
    NSData *rightBefore = [right copy];
    RenderStereo(stage, left, right, 512);
    XCTAssertEqualObjects(left, leftBefore, @"back at full volume");
    XCTAssertEqualObjects(right, rightBefore, @"back at full volume");
    XCTAssertFalse(VibeLoudnessCompensationEngaged(stage));
    XCTAssertEqual(VibeLoudnessCompensationRenders(stage), renders, @"it rendered at rest");
    VibeLoudnessCompensationFree(stage);
}

- (void)testItReportsTheBassBoostItPlays {
    VibeLoudnessCompensation *stage = VibeLoudnessCompensationCreate(2, 44100);
    for (NSNumber *a in @[@10, @20, @40]) {
        VibeLoudnessCompensationSetAttenuation(stage, a.doubleValue);
        XCTAssertEqualWithAccuracy(VibeLoudnessCompensationBassBoostDB(stage),
                                   VibeLoudnessCompensationResponseDB(50, a.doubleValue, 44100), 1e-9);
        XCTAssertEqualWithAccuracy(VibeLoudnessCompensationAttenuationDB(stage), a.doubleValue, 0);
    }
    VibeLoudnessCompensationSetAttenuation(stage, 75);
    XCTAssertEqual(VibeLoudnessCompensationAttenuationDB(stage), 75, @"follows the level below 23 phon");
    VibeLoudnessCompensationFree(stage);
}

// A fader dragged from full volume to 40 dB down over a second, an edit
// every 5 ms: the tone's sample-to-sample step never passes what the
// settled tone at the deepest boost has.
- (void)testAVolumeRampMakesNoClick {
    const double rate = 48000, hz = 211;
    const float amplitude = 0.25f;
    VibeLoudnessCompensation *stage = VibeLoudnessCompensationCreate(1, rate);
    enum { kFrames = 72000, kSlice = 240 };
    NSMutableData *data = [NSMutableData dataWithLength:kFrames * sizeof(float)];
    float *samples = data.mutableBytes;
    for (int f = 0; f < kFrames; f++) {
        samples[f] = amplitude * (float)sin(2 * M_PI * hz * f / rate);
    }
    for (int offset = 0; offset < kFrames; offset += kSlice) {
        double a = fmin(40, 40.0 * offset / 48000);
        VibeLoudnessCompensationSetAttenuation(stage, a);
        float *slice = samples + offset;
        VibeLoudnessCompensationRender(stage, &slice, kSlice);
    }
    double gain = pow(10, VibeLoudnessCompensationResponseDB(hz, 40, rate) / 20);
    double settledStep = 2 * amplitude * gain * sin(M_PI * hz / rate);
    float step = 0;
    for (int f = 1; f < kFrames; f++) {
        step = fmaxf(step, fabsf(samples[f] - samples[f - 1]));
    }
    XCTAssertLessThanOrEqual(step, settledStep * 1.02, @"a click");
    // And the end plays the boost.
    double sum = 0;
    for (int f = kFrames - 9600; f < kFrames; f++) sum += samples[f] * samples[f];
    XCTAssertEqualWithAccuracy(sqrt(2 * sum / 9600), amplitude * gain, amplitude * gain * 0.01);
    VibeLoudnessCompensationFree(stage);
}

- (void)testPeakReductionIsLinkedAndReleasesToExactUnity {
    VibeLoudnessCompensation *stage = VibeLoudnessCompensationCreate(2, 48000);
    VibeLoudnessCompensationSetAttenuation(stage, 20);
    float left[128], right[128], *planes[] = {left, right};
    double peak = 0;
    for (int block = 0; block < 150; block++) {
        if (block == 50) VibeLoudnessCompensationSetAttenuation(stage, 0);
        for (int i = 0; i < 128; i++) {
            left[i] = 0.9f * sin((block * 128 + i) * 2 * M_PI * 50 / 48000);
            right[i] = 0.5f * left[i];
        }
        float original = left[127];
        VibeLoudnessCompensationRender(stage, planes, 128);
        VibeLoudnessCompensationProtectOutput(stage, planes, 128);
        for (int i = 0; i < 128; i++) {
            peak = fmax(peak, fabs(left[i]));
            XCTAssertEqual(right[i], 0.5f * left[i]);
        }
        if (block == 149) XCTAssertEqual(left[127], original);
    }
    XCTAssertGreaterThan(peak, 0.99);
    XCTAssertLessThanOrEqual(peak, 1);
    XCTAssertFalse(VibeLoudnessCompensationEngaged(stage));
    VibeLoudnessCompensationFree(stage);
}

- (void)testConcurrentPublicationsAndRenderRetirement {
    VibeLoudnessCompensation *stage = VibeLoudnessCompensationCreate(2, 48000);
    __block _Atomic BOOL done = NO;
    dispatch_group_t group = dispatch_group_create();
    dispatch_group_async(group, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        float left[128] = {0}, right[128] = {0};
        float *buffers[] = { left, right };
        do {
            VibeLoudnessCompensationRender(stage, buffers, 128);
        } while (!atomic_load(&done));
    });
    for (int i = 0; i < 900; i++) XCTAssertTrue(VibeLoudnessCompensationSetAttenuation(stage, i % 84));
    atomic_store(&done, YES);
    dispatch_group_wait(group, DISPATCH_TIME_FOREVER);
    XCTAssertGreaterThan(VibeLoudnessCompensationRenders(stage), 0u);
    VibeLoudnessCompensationFree(stage);
}

- (void)testWorstFitAcrossTheFullAttenuationSweep {
    // Per-thread CPU time excludes scheduling stalls on a busy build machine.
    // Instrumented builds have higher cost. The release comparison uses wall time.
    // A fit takes about 2 ms on Apple silicon. A hosted CI Mac once took 14.3 ms.
    uint64_t budgetMS = 40;
#if __has_feature(address_sanitizer) || __has_feature(thread_sanitizer)
    budgetMS = 300;
#endif
    for (NSNumber *rate in @[@44100, @96000, @192000]) {
        VibeLoudnessCompensation *stage = VibeLoudnessCompensationCreate(2, rate.doubleValue);
        uint64_t worst = 0;
        for (int step = 1; step <= 332; step++) {
            uint64_t start = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID);
            BOOL published = VibeLoudnessCompensationSetAttenuation(stage, step * 0.25);
            uint64_t elapsed = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - start;
            worst = MAX(worst, elapsed);
            XCTAssertTrue(published);
        }
        XCTAssertLessThan(worst, budgetMS * NSEC_PER_MSEC, @"%@ Hz, worst fit %.3f ms", rate, worst / 1e6);
        VibeLoudnessCompensationFree(stage);
    }
}

- (void)testEveryChannelPlaysTheSame {
    NSData *mono = Impulse(25, 48000, 4096);
    VibeLoudnessCompensation *stage = VibeLoudnessCompensationCreate(8, 48000);
    XCTAssertEqual(VibeLoudnessCompensationChannels(stage), 8u);
    XCTAssertEqual(VibeLoudnessCompensationSampleRate(stage), 48000);
    VibeLoudnessCompensationSetAttenuation(stage, 25);
    float *buffers[8];
    NSMutableArray *datas = [NSMutableArray array];
    for (int c = 0; c < 8; c++) {
        NSMutableData *data = [NSMutableData dataWithLength:(4096 + 4096) * sizeof(float)];
        [datas addObject:data];
        buffers[c] = data.mutableBytes;
        buffers[c][4096] = 0.125f;
    }
    for (uint32_t offset = 0; offset < 8192; offset += 512) {
        float *slice[8];
        for (int c = 0; c < 8; c++) slice[c] = buffers[c] + offset;
        VibeLoudnessCompensationRender(stage, slice, 512);
    }
    for (int c = 0; c < 8; c++) {
        for (int i = 4096; i < 8192; i++) buffers[c][i] *= 8;
        XCTAssertEqual(memcmp(buffers[c] + 4096, mono.bytes, 4096 * sizeof(float)), 0, @"channel %d", c);
    }
    XCTAssertTrue(VibeLoudnessCompensationCreate(0, 48000) == NULL);
    XCTAssertTrue(VibeLoudnessCompensationCreate(9, 48000) == NULL);
    XCTAssertTrue(VibeLoudnessCompensationCreate(2, 4000) == NULL);
    VibeLoudnessCompensationFree(stage);
}

@end
