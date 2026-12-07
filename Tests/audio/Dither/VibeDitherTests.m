//
//  VibeDitherTests.m
//  vibe-libs
//

#import <XCTest/XCTest.h>
#import "VibeDither.h"
#include <math.h>

@interface VibeDitherTests : XCTestCase
@end

@implementation VibeDitherTests

static NSMutableData *Noise(uint32_t frames, uint32_t seed) {
    NSMutableData *data = [NSMutableData dataWithLength:frames * sizeof(float)];
    float *samples = data.mutableBytes;
    srand48(seed);
    for (uint32_t f = 0; f < frames; f++) {
        samples[f] = (float)(drand48() * 1.6 - 0.8);
    }
    return data;
}

static void Render(VibeDither *stage, NSMutableData *left, NSMutableData *right, BOOL changed) {
    float *buffers[2] = {left.mutableBytes, right.mutableBytes};
    uint32_t frames = (uint32_t)(left.length / sizeof(float));
    for (uint32_t offset = 0; offset < frames; offset += 512) {
        uint32_t count = MIN(512u, frames - offset);
        float *slice[2] = {buffers[0] + offset, buffers[1] + offset};
        VibeDitherRender(stage, slice, 2, count, changed);
    }
}

- (void)testTheNoiseIsTriangularWithinOneLSB {
    uint64_t state = 7;
    enum { kDraws = 2000000, kBins = 20 };
    double sum = 0, squares = 0;
    NSUInteger bins[kBins] = {0};
    for (int i = 0; i < kDraws; i++) {
        double d = VibeDitherNoise(&state);
        XCTAssertTrue(d > -1 && d < 1, @"a draw of %f", d);
        if (!(d > -1 && d < 1)) return;
        sum += d;
        squares += d * d;
        bins[(int)((d + 1) / 2 * (double)kBins)]++;
    }
    XCTAssertEqualWithAccuracy(sum / (double)kDraws, 0, 0.002);
    XCTAssertEqualWithAccuracy(squares / (double)kDraws, 1.0 / 6, 0.002, @"a triangle on (-1, 1) has a variance of 1/6");
    // Each bin holds the triangle's area over it.
    for (int b = 0; b < kBins; b++) {
        double lo = -1 + 2.0 * b / (double)kBins, hi = lo + 2.0 / (double)kBins;
        double cdfLo = lo < 0 ? (1 + lo) * (1 + lo) / 2 : 1 - (1 - lo) * (1 - lo) / 2;
        double cdfHi = hi < 0 ? (1 + hi) * (1 + hi) / 2 : 1 - (1 - hi) * (1 - hi) / 2;
        double expected = (cdfHi - cdfLo) * (double)kDraws;
        XCTAssertEqualWithAccuracy(bins[b], expected, 5 * sqrt(expected) + 1, @"bin %d", b);
    }
}

- (void)testAnUnchangedSliceIsUntouched {
    VibeDither *stage = VibeDitherCreate(1);
    VibeDitherSetBits(stage, 24);
    NSMutableData *left = Noise(48000, 1), *right = Noise(48000, 2);
    NSData *leftBefore = [left copy], *rightBefore = [right copy];
    Render(stage, left, right, NO);
    XCTAssertEqualObjects(left, leftBefore, @"bit for bit");
    XCTAssertEqualObjects(right, rightBefore, @"bit for bit");
    XCTAssertEqual(VibeDitherAppliedBits(stage), 0u);
    XCTAssertEqual(VibeDitherRenders(stage), 0u);
    VibeDitherFree(stage);
}

- (void)testOtherDepthsAndAFloatOutputPassThrough {
    XCTAssertTrue(VibeDitherSupportsBits(16));
    XCTAssertTrue(VibeDitherSupportsBits(24));
    for (NSNumber *bits in @[@0, @8, @20, @32]) {
        XCTAssertFalse(VibeDitherSupportsBits(bits.unsignedIntValue));
        VibeDither *stage = VibeDitherCreate(1);
        VibeDitherSetBits(stage, bits.unsignedIntValue);
        XCTAssertEqual(VibeDitherBits(stage), bits.unsignedIntValue);
        NSMutableData *left = Noise(4800, 3), *right = Noise(4800, 4);
        NSData *leftBefore = [left copy], *rightBefore = [right copy];
        Render(stage, left, right, YES);
        XCTAssertEqualObjects(left, leftBefore, @"%@ bits pass through", bits);
        XCTAssertEqualObjects(right, rightBefore, @"%@ bits pass through", bits);
        XCTAssertEqual(VibeDitherAppliedBits(stage), 0u);
        VibeDitherFree(stage);
    }
}

- (void)testEachDepthRoundsToItsGridWithOneLSBOfNoise {
    for (NSNumber *depth in @[@16, @24]) {
        uint32_t bits = depth.unsignedIntValue;
        double scale = (double)(1u << (bits - 1));
        VibeDither *stage = VibeDitherCreate(5);
        VibeDitherSetBits(stage, bits);
        // Samples already on the grid move by a step at most: TPDF rounded
        // moves one step either way an eighth of the time each.
        enum { kFrames = 200000 };
        NSMutableData *left = [NSMutableData dataWithLength:kFrames * sizeof(float)];
        NSMutableData *right = [NSMutableData dataWithLength:kFrames * sizeof(float)];
        float *l = left.mutableBytes, *r = right.mutableBytes;
        for (int f = 0; f < kFrames; f++) {
            l[f] = (float)((f % 2001 - 1000) / scale);
            r[f] = (float)((f % 37) / scale);
        }
        NSData *before = [left copy];
        Render(stage, left, right, YES);
        XCTAssertEqual(VibeDitherAppliedBits(stage), bits);
        XCTAssertGreaterThan(VibeDitherRenders(stage), 0u);
        const float *in = before.bytes;
        NSUInteger moved[3] = {0};
        for (int f = 0; f < kFrames; f++) {
            double step = ((double)l[f] - (double)in[f]) * scale;
            XCTAssertTrue(step == -1 || step == 0 || step == 1, @"%u bits: a step of %f", bits, step);
            if (!(step == -1 || step == 0 || step == 1)) return;
            moved[(int)step + 1]++;
        }
        XCTAssertEqualWithAccuracy(moved[0] / (double)kFrames, 0.125, 0.005);
        XCTAssertEqualWithAccuracy(moved[2] / (double)kFrames, 0.125, 0.005);

        // Any sample lands on the grid, within a step and a half.
        NSMutableData *noiseLeft = Noise(48000, 6), *noiseRight = Noise(48000, 7);
        NSData *noiseBefore = [noiseLeft copy];
        Render(stage, noiseLeft, noiseRight, YES);
        const float *out = noiseLeft.bytes, *original = noiseBefore.bytes;
        for (int f = 0; f < 48000; f++) {
            double level = (double)out[f] * scale;
            XCTAssertEqual(level, round(level), @"%u bits: off the grid", bits);
            XCTAssertLessThan(fabs(level - (double)original[f] * scale), 1.5);
        }
        VibeDitherFree(stage);
    }
}

// A quiet sine, rounded without dither, has an error that follows it, which
// is distortion. With TPDF dither the error's mean and power don't depend on
// the signal, and it doesn't correlate with it.
- (void)testTheErrorDoesNotFollowAQuietSine {
    for (NSNumber *depth in @[@16, @24]) {
        uint32_t bits = depth.unsignedIntValue;
        double scale = (double)(1u << (bits - 1));
        VibeDither *stage = VibeDitherCreate(9);
        VibeDitherSetBits(stage, bits);
        enum { kFrames = 480000, kBins = 8 };
        NSMutableData *left = [NSMutableData dataWithLength:kFrames * sizeof(float)];
        NSMutableData *right = [NSMutableData dataWithLength:kFrames * sizeof(float)];
        float *l = left.mutableBytes;
        double *x = calloc(kFrames, sizeof(double));
        for (int f = 0; f < kFrames; f++) {
            // Three LSBs at 997 Hz, off the grid.
            x[f] = 3.0 * sin(2 * M_PI * 997 * f / 48000.0) / scale;
            l[f] = (float)x[f];
        }
        Render(stage, left, right, YES);
        double sumE = 0, sumXE = 0, sumX2 = 0, sumE2 = 0, sumX3E = 0, sumX6 = 0;
        double binSum[kBins] = {0}, binSquares[kBins] = {0};
        NSUInteger binCount[kBins] = {0};
        for (int f = 0; f < kFrames; f++) {
            double in = (double)(float)x[f] * scale;
            double e = (double)l[f] * scale - in;
            sumE += e;
            sumE2 += e * e;
            sumXE += in * e;
            sumX2 += in * in;
            sumX3E += in * in * in * e;
            sumX6 += in * in * in * in * in * in;
            int bin = (int)((in + 3) / 6 * (double)kBins);
            bin = MAX(0, MIN(kBins - 1, bin));
            binSum[bin] += e;
            binSquares[bin] += e * e;
            binCount[bin]++;
        }
        double meanE = sumE / (double)kFrames, power = sumE2 / (double)kFrames;
        XCTAssertEqualWithAccuracy(meanE, 0, 0.005, @"%u bits", bits);
        // Rounding's 1/12 and the triangle's 1/6.
        XCTAssertEqualWithAccuracy(power, 0.25, 0.01, @"%u bits", bits);
        double correlation = sumXE / sqrt(sumX2 * sumE2);
        double cubic = sumX3E / sqrt(sumX6 * sumE2);
        XCTAssertLessThan(fabs(correlation), 0.01, @"%u bits: the error follows the sine", bits);
        XCTAssertLessThan(fabs(cubic), 0.01, @"%u bits: the error follows the sine's cube", bits);
        for (int b = 0; b < kBins; b++) {
            double mean = binSum[b] / binCount[b];
            double variance = binSquares[b] / binCount[b] - mean * mean;
            XCTAssertEqualWithAccuracy(mean, 0, 0.02, @"%u bits, bin %d", bits, b);
            XCTAssertEqualWithAccuracy(variance, 0.25, 0.02, @"%u bits, bin %d", bits, b);
        }
        free(x);
        VibeDitherFree(stage);
    }
}

- (void)testFullScaleIsHeldAndNonfiniteSamplesAreSilent {
    VibeDither *stage = VibeDitherCreate(11);
    VibeDitherSetBits(stage, 16);
    NSMutableData *left = [NSMutableData dataWithLength:3000 * sizeof(float)];
    NSMutableData *right = [NSMutableData dataWithLength:3000 * sizeof(float)];
    float *l = left.mutableBytes, *r = right.mutableBytes;
    for (int f = 0; f < 3000; f++) {
        l[f] = f % 3 == 0 ? 1.0f : f % 3 == 1 ? -1.0f : 1.5f;
        r[f] = f % 3 == 0 ? NAN : f % 3 == 1 ? INFINITY : -INFINITY;
    }
    Render(stage, left, right, YES);
    for (int f = 0; f < 3000; f++) {
        XCTAssertLessThanOrEqual(l[f], 32767.0f / 32768.0f);
        XCTAssertGreaterThanOrEqual(l[f], -1.0f);
        XCTAssertEqual(r[f], 0.0f);
    }
    VibeDitherFree(stage);
}

- (void)testOnlyMarkedFramesAdvanceTheNoise {
    uint8_t mask[] = {0, 1, 1, 0, 1};
    float marked[] = {0.12345f, 0.23f, 0.33f, -0.12345f, 0.43f};
    float selected[] = {marked[1], marked[2], marked[4]};
    float *a = marked, *b = selected;
    VibeDither *first = VibeDitherCreate(41), *second = VibeDitherCreate(41);
    VibeDitherSetBits(first, 16);
    VibeDitherSetBits(second, 16);
    VibeDitherRenderMarked(first, &a, 1, 5, YES, mask);
    VibeDitherRender(second, &b, 1, 3, YES);
    XCTAssertEqual(marked[0], 0.12345f);
    XCTAssertEqual(marked[3], -0.12345f);
    XCTAssertEqual(marked[1], selected[0]);
    XCTAssertEqual(marked[2], selected[1]);
    XCTAssertEqual(marked[4], selected[2]);
    VibeDitherFree(first);
    VibeDitherFree(second);
}

- (void)testOneSeedRepeatsItsNoise {
    NSMutableData *outputs[2];
    for (int run = 0; run < 2; run++) {
        VibeDither *stage = VibeDitherCreate(42);
        VibeDitherSetBits(stage, 24);
        NSMutableData *left = Noise(4800, 1), *right = Noise(4800, 2);
        Render(stage, left, right, YES);
        outputs[run] = left;
        VibeDitherFree(stage);
    }
    XCTAssertEqualObjects(outputs[0], outputs[1]);
    VibeDither *other = VibeDitherCreate(43);
    VibeDitherSetBits(other, 24);
    NSMutableData *left = Noise(4800, 1), *right = Noise(4800, 2);
    Render(other, left, right, YES);
    XCTAssertNotEqualObjects(left, outputs[0]);
    VibeDitherFree(other);
}

- (void)testTheReportFollowsTheLastSlice {
    VibeDither *stage = VibeDitherCreate(0);
    VibeDitherSetBits(stage, 16);
    NSMutableData *left = Noise(512, 1), *right = Noise(512, 2);
    Render(stage, left, right, YES);
    XCTAssertEqual(VibeDitherAppliedBits(stage), 16u);
    XCTAssertEqual(VibeDitherRenders(stage), 1u);
    Render(stage, left, right, NO);
    XCTAssertEqual(VibeDitherAppliedBits(stage), 0u);
    XCTAssertEqual(VibeDitherRenders(stage), 1u);
    VibeDitherFree(stage);
}

@end
