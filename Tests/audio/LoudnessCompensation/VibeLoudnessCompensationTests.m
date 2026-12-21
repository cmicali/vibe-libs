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

#pragma mark - The oracle: ISO 226:2023, from the test's own copy of its table

enum { kISOCount = 29 };
static const double kHz[kISOCount] = {
    20, 25, 31.5, 40, 50, 63, 80, 100, 125, 160, 200, 250, 315, 400, 500, 630, 800, 1000, 1250, 1600,
    2000, 2500, 3150, 4000, 5000, 6300, 8000, 10000, 12500,
};
static const double kAf[kISOCount] = {
    0.635, 0.602, 0.569, 0.537, 0.509, 0.482, 0.456, 0.433, 0.412, 0.391, 0.373, 0.357, 0.343, 0.330, 0.320,
    0.311, 0.303, 0.300, 0.295, 0.292, 0.290, 0.290, 0.289, 0.289, 0.289, 0.293, 0.303, 0.323, 0.354,
};
static const double kLu[kISOCount] = {
    -31.5, -27.2, -23.1, -19.3, -16.1, -13.1, -10.4, -8.2, -6.3, -4.6, -3.2, -2.1, -1.2, -0.5, 0.0,
    0.4, 0.5, 0.0, -2.7, -4.2, -1.2, 1.4, 2.3, 1.0, -2.3, -7.2, -11.2, -10.9, -3.5,
};
static const double kTf[kISOCount] = {
    78.1, 68.7, 59.5, 51.1, 44.0, 37.5, 31.5, 26.5, 22.1, 17.9, 14.4, 11.4, 8.6, 6.2, 4.4,
    3.0, 2.2, 2.4, 3.5, 1.7, -1.3, -4.2, -6.0, -5.4, -1.5, 6.0, 12.6, 13.9, 12.3,
};

static double Lp(int i, double phon) {
    // Use the pressure ratio and the reference tone in the general form of Formula (1).
    double ratio = 20e-6;
    double reference = pow(10, kAf[17] * phon / 10) - pow(10, kAf[17] * kTf[17] / 10);
    double threshold = pow(10, kAf[i] * (kTf[i] + kLu[i]) / 10);
    return 10 / kAf[i] * log10(pow(ratio * ratio, kAf[17] - kAf[i]) * reference + threshold) - kLu[i];
}

// The boost at the standard's frequency `i`, `attenuation` under 83 phon,
// matched at 1 kHz (index 17).
static double ISO(int i, double attenuation) {
    attenuation = fmin(attenuation, 63);
    return (Lp(i, 83 - attenuation) - Lp(17, 83 - attenuation)) - (Lp(i, 83) - Lp(17, 83));
}

// Held under the cap.
static double Expected(int i, double attenuation) {
    return fmin(ISO(i, attenuation), fmin(12, attenuation));
}

#pragma mark - Measuring the stage

// The stage's impulse response at `attenuation`, once its fade from neutral is over.
static NSData *RenderedImpulse(VibeLoudnessCompensation *stage, uint32_t length) {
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
    for (uint32_t i = 0; i < length; i++) samples[i] *= 8;
    return response;
}

static NSData *CurveImpulse(double attenuation, double rate, uint32_t length, double strength, BOOL uncapped) {
    VibeLoudnessCompensation *stage = VibeLoudnessCompensationCreate(1, rate);
    VibeLoudnessCompensationSetCurve(stage, attenuation, attenuation, strength, uncapped);
    NSData *response = RenderedImpulse(stage, length);
    VibeLoudnessCompensationFree(stage);
    return response;
}

static NSData *Impulse(double attenuation, double rate, uint32_t length) {
    return CurveImpulse(attenuation, rate, length, 1, NO);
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

// The independent impulse at the reported level must need the same headroom.
// Sample the low end densely because the peak moves as the ceiling flattens it.
static double PeakDB(NSData *response) {
    double peak = 0;
    for (int i = 0; i <= 96; i++) {
        peak = fmax(peak, ResponseDB(response, 20 * pow(800, i / 96.0), 48000));
    }
    return peak;
}

- (void)testHeadroomSettlesAcrossTheCappedLevels {
    VibeLoudnessCompensation *stage = VibeLoudnessCompensationCreate(1, 48000);
    for (int level = 1; level <= 3; level++) {
        double strength = level / 3.0;
        for (int cut = 0; cut <= 83; cut++) {
            VibeLoudnessCompensationSetCurve(stage, cut, 0, strength, NO);
            double h = VibeLoudnessCompensationHeadroomDB(stage);
            XCTAssertLessThanOrEqual(h, 12 * strength);
            XCTAssertEqual(VibeLoudnessCompensationAttenuationDB(stage), cut + h);
            NSData *check = CurveImpulse(cut + h, 48000, 8192, strength, NO);
            XCTAssertEqualWithAccuracy(PeakDB(check), h, 0.1, @"level %d, cut %d", level, cut);
        }
    }
    VibeLoudnessCompensationFree(stage);
}

- (void)testNoCapMatchesReferenceAtOneKilohertz {
    for (NSNumber *app in @[@0, @15]) {
        VibeLoudnessCompensation *stage = VibeLoudnessCompensationCreate(1, 48000);
        double level[2], headroom[2];
        for (int mode = 0; mode < 2; mode++) {
            VibeLoudnessCompensationSetCurve(stage, 45, app.doubleValue, 1, mode != 0);
            headroom[mode] = VibeLoudnessCompensationHeadroomDB(stage);
            float samples[480], *buffer = samples;
            double energy = 0;
            for (int block = 0; block < 100; block++) {
                for (int i = 0; i < 480; i++) samples[i] = (float)(0.05 * sin(2 * M_PI * i / 48));
                VibeLoudnessCompensationRender(stage, &buffer, 480);
                VibeLoudnessCompensationProtectOutput(stage, &buffer, 480);
                if (block >= 60) {
                    for (int i = 0; i < 480; i++) energy += samples[i] * samples[i];
                }
            }
            level[mode] = 10 * log10(2 * energy / (40 * 480));
        }
        VibeLoudnessCompensationFree(stage);
        XCTAssertLessThan(fabs(level[1] - level[0]), 0.5, @"app cut %@", app);
        XCTAssertEqual(headroom[0], headroom[1]);
    }
}

- (void)testReportedLevelSelectsTheRenderedContourInEveryMode {
    for (int mode = 0; mode <= 4; mode++) {
        BOOL uncapped = mode == 4;
        double strength = uncapped ? 1 : mode / 3.0;
        VibeLoudnessCompensation *stage = VibeLoudnessCompensationCreate(1, 48000);
        VibeLoudnessCompensationSetCurve(stage, 45, 0, strength, uncapped);
        double cut = VibeLoudnessCompensationAttenuationDB(stage);
        double h = VibeLoudnessCompensationHeadroomDB(stage);
        XCTAssertEqualWithAccuracy(cut, mode ? 45 + h : 0, 0.001);
        NSData *impulse = RenderedImpulse(stage, 48000);
        for (int i = 0; i < kISOCount; i++) {
            double expected = uncapped ? ISO(i, cut) : strength * Expected(i, cut);
            XCTAssertEqualWithAccuracy(ResponseDB(impulse, kHz[i], 48000) + h, expected, 1.5,
                                       @"mode %d at %g Hz", mode, kHz[i]);
        }
        VibeLoudnessCompensationFree(stage);
    }
}

- (void)testHeadroomUsesTheAudibleLevelAndOnlyTheMissingGain {
    for (NSNumber *rate in @[@44100, @48000, @96000, @192000]) {
        VibeLoudnessCompensation *stage = VibeLoudnessCompensationCreate(1, rate.doubleValue);
        for (NSNumber *cut in @[@8, @45]) {
            for (NSNumber *app in @[@0, @6]) {
                VibeLoudnessCompensationSetCurve(stage, cut.doubleValue, app.doubleValue, 1, NO);
                double h = VibeLoudnessCompensationHeadroomDB(stage);
                NSData *impulse = RenderedImpulse(stage, 65536);
                for (int i = 0; i < kISOCount; i++) {
                    double gain = ResponseDB(impulse, kHz[i], rate.doubleValue);
                    XCTAssertEqualWithAccuracy(gain + h, Expected(i, cut.doubleValue + h), 1.5, @"%g Hz", kHz[i]);
                }
                if (rate.intValue == 48000 && app.intValue == 6 && cut.intValue == 45) {
                    double peak = PeakDB(impulse) + h;
                    XCTAssertGreaterThan(h, 5);
                    XCTAssertEqualWithAccuracy(h, peak - 6, 0.05);
                }
            }
        }
        VibeLoudnessCompensationFree(stage);
    }
}

// A kick every half second on the left. The right isolates the same 1 kHz tone.
- (void)testReferenceKeepsKicksFromDuckingTheToneAndNoCapProtectsPeaks {
    enum { rate = 48000, frames = 2 * rate };
    for (NSNumber *mode in @[@NO, @YES]) {
        BOOL uncapped = mode.boolValue;
        VibeLoudnessCompensation *stage = VibeLoudnessCompensationCreate(2, rate);
        VibeLoudnessCompensationSetCurve(stage, 45, 0, 1, uncapped);
        double h = VibeLoudnessCompensationHeadroomDB(stage);
        XCTAssertEqual(VibeLoudnessCompensationAttenuationDB(stage), 45 + h);
        XCTAssertGreaterThan(h, 10);
        XCTAssertLessThanOrEqual(h, 12);
        NSMutableData *data = [NSMutableData dataWithLength:2 * frames * sizeof(float)];
        float *mix = data.mutableBytes, *tone = mix + frames, *channels[] = {mix, tone};
        for (int i = 0; i < frames; i++) {
            double t = i / (double)rate;
            tone[i] = (float)(0.1 * sin(2 * M_PI * 1000 * t));
            mix[i] = tone[i] + (float)(pow(10, -3.0 / 20) * exp(-fmod(t, 0.5) / 0.15) * sin(2 * M_PI * 50 * t));
        }
        // Save the input for the same cut made entirely by the app.
        NSMutableData *appData = data.mutableCopy;
        VibeLoudnessCompensationRender(stage, channels, frames);
        NSData *before = data.copy;
        BOOL limited = VibeLoudnessCompensationProtectOutput(stage, channels, frames);
        if (!uncapped) {
            XCTAssertFalse(limited);
            XCTAssertEqualObjects(data, before);
        }
        double energy = 0, peak = 0;
        for (int i = 0; i < frames; i++) {
            peak = fmax(peak, fabs(mix[i]));
            if (i >= rate) energy += tone[i] * tone[i];
        }
        XCTAssertLessThanOrEqual(peak, 1);
        if (!uncapped) XCTAssertEqualWithAccuracy(10 * log10(2 * energy / (double)rate), -20 - h, 0.01);
        VibeLoudnessCompensationFree(stage);

        stage = VibeLoudnessCompensationCreate(2, rate);
        VibeLoudnessCompensationSetCurve(stage, 45, 45, 1, uncapped);
        XCTAssertEqual(VibeLoudnessCompensationHeadroomDB(stage), 0);
        float *app = appData.mutableBytes, *planes[] = {app, app + frames};
        VibeLoudnessCompensationRender(stage, planes, frames);
        float gain = (float)pow(10, -45.0 / 20);
        for (int i = 0; i < frames * 2; i++) app[i] *= gain;
        XCTAssertFalse(VibeLoudnessCompensationProtectOutput(stage, planes, frames));
        // Steady peaks of this signal through the original app-only filters.
        peak = 0;
        for (int i = rate; i < frames; i++) peak = fmax(peak, fabs(app[i]));
        XCTAssertEqualWithAccuracy(peak, uncapped ? 0.0339965 : 0.0152423, 1e-7);
        VibeLoudnessCompensationFree(stage);
    }
}

- (void)testStrengthScalesTheCappedCurveAtTheSameListeningLevel {
    for (NSNumber *fraction in @[@(1.0 / 3), @(2.0 / 3)]) {
        double strength = fraction.doubleValue;
        for (NSNumber *cut in @[@10, @45, @83]) {
            NSData *impulse = CurveImpulse(cut.doubleValue, 48000, 48000, strength, NO);
            for (int i = 0; i < kISOCount; i++) {
                XCTAssertEqualWithAccuracy(ResponseDB(impulse, kHz[i], 48000),
                                           strength * Expected(i, cut.doubleValue), 1.5, @"%g Hz", kHz[i]);
            }
        }
    }
}

- (void)testSwitchingTheCeilingAtFixedVolume {
    for (NSNumber *rate in @[@44100, @48000, @96000, @192000]) {
        VibeLoudnessCompensation *stage = VibeLoudnessCompensationCreate(1, rate.doubleValue);
        for (NSNumber *cut in @[@30, @45, @63, @83, @96]) {
            double db = cut.doubleValue;
            for (NSNumber *mode in @[@YES, @NO]) {
                XCTAssertTrue(VibeLoudnessCompensationSetCurve(stage, db, db, 1, mode.boolValue));
                XCTAssertEqual(VibeLoudnessCompensationAttenuationDB(stage), db);
                for (int i = 0; i < kISOCount; i++) {
                    double target = mode.boolValue ? ISO(i, db) : Expected(i, db);
                    XCTAssertEqualWithAccuracy(VibeLoudnessCompensationPublishedResponseDB(stage, kHz[i]), target,
                                               1.5, @"%g Hz, %@ Hz rate, %@ dB down", kHz[i], rate, cut);
                }
            }
        }
        VibeLoudnessCompensationFree(stage);
    }
}

static double RenderedSineDB(double hz, double cut) {
    const int rate = 48000;
    VibeLoudnessCompensation *stage = VibeLoudnessCompensationCreate(1, rate);
    VibeLoudnessCompensationSetCurve(stage, cut, cut, 1, YES);
    NSMutableData *data = [NSMutableData dataWithLength:2 * rate * sizeof(float)];
    float *samples = data.mutableBytes;
    for (int i = 0; i < 2 * rate; i++) samples[i] = (float)(0.001 * sin(2 * M_PI * hz * i / rate));
    VibeLoudnessCompensationRender(stage, &samples, 2 * rate);
    VibeLoudnessCompensationFree(stage);
    // Measure one whole second after the filters settle. Each test frequency is an integer.
    double energy = 0;
    for (int i = rate; i < 2 * rate; i++) energy += samples[i] * samples[i];
    return 10 * log10(2 * energy / (rate * 1e-6));
}

- (void)testNoCapRollsOffBelowTheFirstContourFrequency {
    for (NSNumber *cut in @[@45, @63, @83]) {
        double db = cut.doubleValue;
        double bass = RenderedSineDB(20, db);
        XCTAssertEqualWithAccuracy(bass, ISO(0, db), 1.5);
        for (NSNumber *index in @[@4, @7, @17]) {
            int i = index.intValue;
            XCTAssertEqualWithAccuracy(RenderedSineDB(kHz[i], db), ISO(i, db), 1.5, @"%g Hz", kHz[i]);
        }
        for (NSNumber *hz in @[@2, @5, @10]) {
            double gain = RenderedSineDB(hz.doubleValue, db);
            XCTAssertLessThan(gain, bass - 20);
            XCTAssertEqualWithAccuracy(gain, 0, 1.0);
        }
    }
}

- (void)testCeilingChangeSettlesToTheContinuouslyPlayingBank {
    enum { rate = 48000, fade = rate * 6 / 10, slice = 240 };
    for (NSNumber *toNoCap in @[@YES, @NO]) {
        VibeLoudnessCompensation *changing = VibeLoudnessCompensationCreate(1, rate);
        VibeLoudnessCompensation *steady = VibeLoudnessCompensationCreate(1, rate);
        VibeLoudnessCompensationSetCurve(changing, 63, 63, 1, !toNoCap.boolValue);
        VibeLoudnessCompensationSetCurve(steady, 63, 63, 1, toNoCap.boolValue);
        double error = 0, peak = 0, before = 0;
        for (int offset = 0; offset < 2 * rate; offset += slice) {
            if (offset == rate) VibeLoudnessCompensationSetCurve(changing, 63, 63, 1, toNoCap.boolValue);
            float left[slice], right[slice];
            for (int i = 0; i < slice; i++) {
                double t = 2 * M_PI * (offset + i) / (double)rate;
                left[i] = right[i] = (float)(0.01 * (sin(31 * t) + sin(53 * t) + cos(123 * t)));
            }
            float *a = left, *b = right;
            VibeLoudnessCompensationRender(changing, &a, slice);
            VibeLoudnessCompensationRender(steady, &b, slice);
            for (int i = 0; i < slice; i++) {
                double delta = fabs(left[i] - right[i]);
                if (offset < rate) before = fmax(before, delta);
                if (offset >= rate + fade) {
                    peak = fmax(peak, fabs(right[i]));
                    error = fmax(error, delta);
                }
            }
        }
        XCTAssertGreaterThan(before, 0.01);
        XCTAssertLessThan(error, peak * 2e-6);
        VibeLoudnessCompensationFree(steady);
        VibeLoudnessCompensationFree(changing);
    }
}

- (void)testNoCapProtectsFullScaleBass {
    VibeLoudnessCompensation *stage = VibeLoudnessCompensationCreate(1, 48000);
    VibeLoudnessCompensationSetCurve(stage, 63, 63, 1, YES);
    float samples[480], *buffer = samples;
    float peak = 0;
    for (int block = 0; block < 100; block++) {
        for (int i = 0; i < 480; i++) samples[i] = (float)sin(M_PI * (block * 480 + i) / 480);
        VibeLoudnessCompensationRender(stage, &buffer, 480);
        VibeLoudnessCompensationProtectOutput(stage, &buffer, 480);
        for (int i = 0; i < 480; i++) {
            XCTAssertTrue(isfinite(samples[i]));
            peak = fmaxf(peak, fabsf(samples[i]));
        }
    }
    XCTAssertGreaterThan(peak, 0.99f);
    // Dividing the ceiling by the peak and multiplying back can round up one float.
    XCTAssertLessThanOrEqual(peak, nextafterf(0.9999f, 1.0f));
    VibeLoudnessCompensationFree(stage);
}

- (void)testTheMathMatchesTheStandard {
    for (NSNumber *a in @[@0, @3, @10, @20, @30, @40, @60, @63, @83]) {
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
    XCTAssertEqual(VibeLoudnessCompensationTargetDB(50, 90), VibeLoudnessCompensationTargetDB(50, 63), @"20 phon");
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
    XCTAssertEqual(VibeLoudnessCompensationAttenuationDB(stage), 75, @"reports the cut even below 20 phon");
    VibeLoudnessCompensationFree(stage);
}

// A fader dragged from full volume to 40 dB down over a second, an edit
// every 5 ms: the tone's sample-to-sample step never passes what the
// settled tone at the deepest boost has.
- (void)testAVolumeRampMakesNoClick {
    [self checkVolumeRampWithDeviceCut:NO];
    [self checkVolumeRampWithDeviceCut:YES];
}

- (void)checkVolumeRampWithDeviceCut:(BOOL)device {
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
        VibeLoudnessCompensationSetCurve(stage, a, device ? 0 : a, 1, NO);
        float *slice = samples + offset;
        VibeLoudnessCompensationRender(stage, &slice, kSlice);
    }
    double h = VibeLoudnessCompensationHeadroomDB(stage);
    if (device) XCTAssertGreaterThan(h, 10);
    double gain = pow(10, (VibeLoudnessCompensationResponseDB(hz, 40 + h, rate) - h) / 20);
    double settledStep = 2 * amplitude * fmax(1, gain) * sin(M_PI * hz / rate);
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
