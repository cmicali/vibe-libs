//
//  VibeLoudnessCompensation.m
//  vibe-libs
//

#import "VibeLoudnessCompensation.h"
#import "VibeListeningBiquad.h"
#import "FadeMath.h"
#import "VibeMacros.h"
#include <math.h>
#include <complex.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>

enum { kChunkFrames = 512 };  // the scratch's length
static const double kDenormalFloor = 1e-25;
// An attenuation under this is none, so the stage passes the signal through.
static const double kNeutralAttenuationDB = 1e-3;

#pragma mark - ISO 226:2023

// The standard's Table 1: the frequencies, the exponent αf, the magnitude of
// the linear transfer function LU, and the threshold of hearing Tf.
enum { kISOFrequencies = 29, kISO1kHz = 17 };
static const double kISOHz[kISOFrequencies] = {
    20, 25, 31.5, 40, 50, 63, 80, 100, 125, 160, 200, 250, 315, 400, 500, 630, 800, 1000, 1250, 1600,
    2000, 2500, 3150, 4000, 5000, 6300, 8000, 10000, 12500,
};
static const double kISOAlpha[kISOFrequencies] = {
    0.635, 0.602, 0.569, 0.537, 0.509, 0.482, 0.456, 0.433, 0.412, 0.391, 0.373, 0.357, 0.343, 0.330, 0.320,
    0.311, 0.303, 0.300, 0.295, 0.292, 0.290, 0.290, 0.289, 0.289, 0.289, 0.293, 0.303, 0.323, 0.354,
};
static const double kISOLU[kISOFrequencies] = {
    -31.5, -27.2, -23.1, -19.3, -16.1, -13.1, -10.4, -8.2, -6.3, -4.6, -3.2, -2.1, -1.2, -0.5, 0.0,
    0.4, 0.5, 0.0, -2.7, -4.2, -1.2, 1.4, 2.3, 1.0, -2.3, -7.2, -11.2, -10.9, -3.5,
};
static const double kISOTf[kISOFrequencies] = {
    78.1, 68.7, 59.5, 51.1, 44.0, 37.5, 31.5, 26.5, 22.1, 17.9, 14.4, 11.4, 8.6, 6.2, 4.4,
    3.0, 2.2, 2.4, 3.5, 1.7, -1.3, -4.2, -6.0, -5.4, -1.5, 6.0, 12.6, 13.9, 12.3,
};

// The sound pressure level, in dB, of a tone at the standard's frequency `i`
// that sounds as loud as `phon` (the standard's equation 1).
static double VibeISOLevel(int i, double phon) {
    double alpha = kISOAlpha[i];
    double reference = pow(10.0, 0.03 * phon) - pow(10.0, 0.072);
    double threshold = pow(10.0, alpha * (kISOTf[i] + kISOLU[i]) / 10.0);
    return 10.0 / alpha * log10(pow(4e-10, 0.3 - alpha) * reference + threshold) - kISOLU[i];
}

static double VibeHeldAttenuation(double attenuationDB) {
    if (!isfinite(attenuationDB) || attenuationDB <= 0) {
        return 0;
    }
    return fmin(attenuationDB, kVibeLoudnessCompensationMaxCurveCutDB);
}

// The boost at each of the standard's frequencies, matched at 1 kHz.
static void VibeISOBoosts(double attenuationDB, double boosts[kISOFrequencies]) {
    double heard = kVibeLoudnessCompensationReferencePhon - attenuationDB;
    double reference = kVibeLoudnessCompensationReferencePhon;
    double heardAt1k = VibeISOLevel(kISO1kHz, heard), referenceAt1k = VibeISOLevel(kISO1kHz, reference);
    for (int i = 0; i < kISOFrequencies; i++) {
        boosts[i] = (VibeISOLevel(i, heard) - heardAt1k) - (VibeISOLevel(i, reference) - referenceAt1k);
    }
}

static double VibeInterpolatedBoost(const double boosts[kISOFrequencies], double frequency) {
    if (!(frequency > kISOHz[0])) {
        return boosts[0];
    }
    if (frequency >= kISOHz[kISOFrequencies - 1]) {
        return boosts[kISOFrequencies - 1];
    }
    int i = 0;
    while (kISOHz[i + 1] < frequency) {
        i++;
    }
    double t = log(frequency / kISOHz[i]) / log(kISOHz[i + 1] / kISOHz[i]);
    return boosts[i] * (1 - t) + boosts[i + 1] * t;
}

static double VibeCapDB(double attenuationDB) {
    return fmin(kVibeLoudnessCompensationMaxBoostDB, attenuationDB);
}

double VibeLoudnessCompensationISOBoostDB(double frequency, double attenuationDB) {
    double held = VibeHeldAttenuation(attenuationDB);
    if (held == 0) {
        return 0;
    }
    double boosts[kISOFrequencies];
    VibeISOBoosts(held, boosts);
    return VibeInterpolatedBoost(boosts, frequency);
}

double VibeLoudnessCompensationTargetDB(double frequency, double attenuationDB) {
    double held = VibeHeldAttenuation(attenuationDB);
    return fmin(VibeLoudnessCompensationISOBoostDB(frequency, held), VibeCapDB(held));
}

#pragma mark - The fit

// The filters' shapes. Only their gains are fitted, so the solve is small.
// Normalize each section at 1 kHz so that the fit cannot move the reference.
typedef struct {
    VibeEQBandType type;
    double frequency, q;
    BOOL lastISOAnchor;
} VibeCompensationShape;
static const VibeCompensationShape kShapes[kVibeLoudnessCompensationBands] = {
    {VibeEQBandTypeLowShelf, 90.3, 0.626},
    {VibeEQBandTypeLowShelf, 278.2, 0.572},
    {VibeEQBandTypePeak, 95.0, 1.0},
    {VibeEQBandTypePeak, 185.0, 1.4},
    {VibeEQBandTypePeak, 580.0, 1.0},
    {VibeEQBandTypePeak, 1600.0, 1.5},
    {VibeEQBandTypePeak, 2500.0, 2.8},
    {VibeEQBandTypePeak, 7050.0, 1.4},
    {VibeEQBandTypePeak, 2080.0, 2.0},
    {VibeEQBandTypePeak, 3300.0, 1.8},
    {VibeEQBandTypePeak, 12500.0, 1.7, YES},
    {VibeEQBandTypePeak, 2737.0, 0.515},
    {VibeEQBandTypePeak, 4800.0, 0.85},
    {VibeEQBandTypePeak, 9600.0, 1.6},
    {VibeEQBandTypeHighShelf, 10142.2, 0.877},
};

enum { kFitGrid = 200, kFitPoints = kFitGrid + kISOFrequencies, kFitRounds = 6, kFitSteps = 8 };
static const double kFitLowHz = 20, kFitHighHz = 16000;
static const double kFitStepDB = 0.01;   // the derivative's step
static const double kFitMaxGainDB = 24;
// Fits that lower the capped target until the response stays under the cap.
enum { kFitCapPasses = 8 };
static const double kFitCapMarginDB = 0.04;

// A point's trig, so each response is a few multiplies.
typedef struct {
    double c1, s1, c2, s2;
} VibeFitPoint;

static VibeFitPoint VibeFitPointAt(double frequency, double sampleRate) {
    double w = 2.0 * M_PI * frequency / sampleRate;
    return (VibeFitPoint){cos(w), sin(w), cos(2 * w), sin(2 * w)};
}

static double VibeFitPower(VibeListeningBiquad f, VibeFitPoint p) {
    double nr = f.b0 + f.b1 * p.c1 + f.b2 * p.c2, ni = -(f.b1 * p.s1 + f.b2 * p.s2);
    double dr = 1.0 + f.a1 * p.c1 + f.a2 * p.c2, di = -(f.a1 * p.s1 + f.a2 * p.s2);
    return (nr * nr + ni * ni) / (dr * dr + di * di);
}

// The uncapped curve keeps rising below 90 Hz. Move the first shelf and
// the 95 Hz peak down so the fit can follow it all the way to 20 Hz.
static VibeCompensationShape VibeShape(int band, BOOL uncapped) {
    if (uncapped && band == 0) return (VibeCompensationShape){VibeEQBandTypeLowShelf, 25, 0.45};
    if (uncapped && band == 2) return (VibeCompensationShape){VibeEQBandTypePeak, 20, 0.85};
    return kShapes[band];
}

static VibeListeningBiquad VibeShapeBiquad(int band, double gainDB, double sampleRate, BOOL uncapped) {
    VibeCompensationShape shape = VibeShape(band, uncapped);
    // Fractions of the sample rate chosen by sweeping the ISO contours. The shelf
    // needs more room at low rates. A warped peak can sit closer to Nyquist.
    const double lowRateShelfLimit = 0.37, shelfLimit = 0.43, peakLimit = 0.46;
    double limit = sampleRate < 16000 ? lowRateShelfLimit : shelfLimit;
    if (shape.type == VibeEQBandTypePeak) limit = peakLimit;
    double frequency = fmin(shape.frequency, limit * sampleRate);
    // Bilinear warping narrows a peak near Nyquist. Keep its bandwidth in Hz.
    double omega = 2 * M_PI * frequency / sampleRate;
    double q = shape.type == VibeEQBandTypePeak ? shape.q * sin(omega) / omega : shape.q;
    VibeListeningBiquad f = VibeListeningBiquadMake(shape.type, frequency, gainDB, q, sampleRate);
    double unity = pow(10, -VibeListeningBiquadResponseDB(f, 1000, sampleRate) / 20);
    f.b0 *= unity;
    f.b1 *= unity;
    f.b2 *= unity;
    return f;
}

// Whether a band is fitted at `sampleRate`. A band too near the rate's top
// has too little room to shape, and its gain runs away, so it stays at 0 dB.
static BOOL VibeShapeFits(int band, double sampleRate, BOOL uncapped) {
    VibeCompensationShape shape = VibeShape(band, uncapped);
    // The sweep needed the last ISO anchor at 22.7–28 kHz even when its center
    // was above Nyquist. The other peaks lose their fit sooner.
    const double lastAnchorLimit = 0.55, ordinaryPeakLimit = 0.445;
    double edge = shape.lastISOAnchor ? lastAnchorLimit : ordinaryPeakLimit;
    return shape.type != VibeEQBandTypePeak || shape.frequency < edge * sampleRate;
}

// Solves the K by K system in place, with partial pivoting; its last column
// becomes the answer.
static void VibeFitSolve(double m[kVibeLoudnessCompensationBands][kVibeLoudnessCompensationBands + 1]) {
    const int k = kVibeLoudnessCompensationBands;
    for (int i = 0; i < k; i++) {
        int pivot = i;
        for (int r = i + 1; r < k; r++) {
            if (fabs(m[r][i]) > fabs(m[pivot][i])) pivot = r;
        }
        for (int c = 0; c <= k; c++) {
            double t = m[i][c];
            m[i][c] = m[pivot][c];
            m[pivot][c] = t;
        }
        if (m[i][i] == 0) {
            continue;
        }
        for (int r = 0; r < k; r++) {
            if (r == i) continue;
            double factor = m[r][i] / m[i][i];
            for (int c = i; c <= k; c++) m[r][c] -= factor * m[i][c];
        }
    }
    for (int i = 0; i < k; i++) {
        m[i][k] = m[i][i] != 0 ? m[i][k] / m[i][i] : 0;
    }
}

static double VibeBankPower(const VibeListeningBiquad *bands, int count, VibeFitPoint point) {
    double power = 1;
    for (int b = 0; b < count; b++) power *= VibeFitPower(bands[b], point);
    return power;
}

// The fitted response at every point, and its highest.
static double VibeFitResponses(const double gains[kVibeLoudnessCompensationBands], const VibeFitPoint *points,
                               double sampleRate, BOOL uncapped, double *responses) {
    VibeListeningBiquad at[kVibeLoudnessCompensationBands];
    for (int b = 0; b < kVibeLoudnessCompensationBands; b++) at[b] = VibeShapeBiquad(b, gains[b], sampleRate, uncapped);
    double highest = -INFINITY;
    for (int j = 0; j < kFitPoints; j++) {
        responses[j] = 10 * log10(VibeBankPower(at, kVibeLoudnessCompensationBands, points[j]));
        highest = fmax(highest, responses[j]);
    }
    return highest;
}

// Gauss-Newton on the gains over the points, then reweighted toward the
// worst points, so the fit's largest error comes down, not only its mean.
static double VibeFitGainsTo(const VibeFitPoint *points, const double *target, double sampleRate, BOOL uncapped,
                           double gains[kVibeLoudnessCompensationBands]) {
    const double maxGain = uncapped ? 48 : kFitMaxGainDB;
    const int k = kVibeLoudnessCompensationBands;
    BOOL active[kVibeLoudnessCompensationBands];
    for (int b = 0; b < k; b++) active[b] = VibeShapeFits(b, sampleRate, uncapped);
    double weight[kFitPoints], error[kFitPoints];
    for (int j = 0; j < kFitPoints; j++) weight[j] = 1;
    double peak = 0;
    for (int round = 0; round < kFitRounds; round++) {
        for (int step = 0; step < kFitSteps; step++) {
            VibeListeningBiquad at[kVibeLoudnessCompensationBands], nudged[kVibeLoudnessCompensationBands];
            for (int b = 0; b < k; b++) {
                at[b] = VibeShapeBiquad(b, gains[b], sampleRate, uncapped);
                nudged[b] = VibeShapeBiquad(b, gains[b] + kFitStepDB, sampleRate, uncapped);
            }
            double m[kVibeLoudnessCompensationBands][kVibeLoudnessCompensationBands + 1] = {{0}};
            for (int j = 0; j < kFitPoints; j++) {
                double slope[kVibeLoudnessCompensationBands];
                double power = 1;
                for (int b = 0; b < k; b++) {
                    double p = VibeFitPower(at[b], points[j]);
                    double q = VibeFitPower(nudged[b], points[j]);
                    // The centered power difference approximates log(q/p) to third order.
                    slope[b] = active[b] ? (20 * M_LOG10E / kFitStepDB) * (q - p) / (q + p) : 0;
                    power *= p;
                }
                double residual = 10 * log10(power) - target[j];
                for (int b = 0; b < k; b++) {
                    double weighted = weight[j] * slope[b];
                    for (int c = 0; c <= b; c++) m[b][c] += weighted * slope[c];
                    m[b][k] -= weighted * residual;
                }
            }
            double totalWeight = 0;
            for (int j = 0; j < kFitPoints; j++) totalWeight += weight[j];
            double ridge = 0.0002 * totalWeight;
            for (int b = 0; b < k; b++) {
                for (int c = b + 1; c < k; c++) m[b][c] = m[c][b];
                m[b][b] += ridge;
                m[b][k] -= ridge * gains[b];
            }
            VibeFitSolve(m);
            double largestStep = 0;
            for (int b = 0; b < k; b++) largestStep = fmax(largestStep, fabs(m[b][k]));
            double fraction = largestStep > 4 ? 4 / largestStep : 1;
            double movement = 0;
            for (int b = 0; b < k; b++) {
                double next = fmin(fmax(gains[b] + fraction * m[b][k], -maxGain), maxGain);
                movement = fmax(movement, fabs(next - gains[b]));
                gains[b] = next;
            }
            if (movement < 0.001) break;
        }
        double responses[kFitPoints];
        peak = VibeFitResponses(gains, points, sampleRate, uncapped, responses);
        if (round + 1 == kFitRounds) break;
        double worst = 1e-9;
        for (int j = 0; j < kFitPoints; j++) {
            error[j] = fabs(responses[j] - target[j]);
            worst = fmax(worst, error[j]);
        }
        for (int j = 0; j < kFitPoints; j++) weight[j] *= 1 + 2 * error[j] / worst;
    }
    return peak;
}

static double VibeFitFrequency(int j, double sampleRate) {
    double top = fmin(kFitHighHz, 0.5 * sampleRate);
    if (j == 0) return 0;
    if (j == kFitGrid - 1) return sampleRate / 2;
    if (j >= kFitGrid) return fmin(kISOHz[j - kFitGrid], top);
    return kFitLowHz * pow(top / kFitLowHz, (double)(j - 1) / (kFitGrid - 3));
}

// The filters' gains for `attenuationDB`, already held, at `sampleRate`. A
// fit ripples around a capped target, so where it rises past the cap, the
// capped part of the target comes down by as much, and it fits again.
static void VibeFitGains(double attenuationDB, double strength, BOOL uncapped, double sampleRate, double gains[kVibeLoudnessCompensationBands]) {
    for (int b = 0; b < kVibeLoudnessCompensationBands; b++) gains[b] = 0;
    if (attenuationDB < kNeutralAttenuationDB) {
        return;
    }
    double boosts[kISOFrequencies];
    VibeISOBoosts(attenuationDB, boosts);
    double cap = strength * (uncapped ? attenuationDB : VibeCapDB(attenuationDB));
    VibeFitPoint points[kFitPoints];
    double boost[kFitPoints], target[kFitPoints];
    for (int j = 0; j < kFitPoints; j++) {
        double frequency = VibeFitFrequency(j, sampleRate);
        points[j] = VibeFitPointAt(frequency, sampleRate);
        boost[j] = strength * VibeInterpolatedBoost(boosts, frequency);
    }
    double ceiling = cap;
    for (int pass = 0; pass < kFitCapPasses; pass++) {
        for (int j = 0; j < kFitPoints; j++) target[j] = fmin(boost[j], ceiling);
        // Each cap pass starts at the preceding fit. Only its ceiling changed.
        double over = VibeFitGainsTo(points, target, sampleRate, uncapped, gains) - cap;
        if (over <= -kFitCapMarginDB / 2 || cap < kFitCapMarginDB) {
            return;
        }
        // Leave room for the next fit's ripple and maxima between grid points.
        ceiling -= over + kFitCapMarginDB;
    }
}

double VibeLoudnessCompensationResponseDB(double frequency, double attenuationDB, double sampleRate) {
    double gains[kVibeLoudnessCompensationBands];
    VibeFitGains(VibeHeldAttenuation(attenuationDB), 1, NO, sampleRate, gains);
    VibeFitPoint point = VibeFitPointAt(frequency, sampleRate);
    double sum = 0;
    for (int b = 0; b < kVibeLoudnessCompensationBands; b++) {
        sum += 10 * log10(VibeFitPower(VibeShapeBiquad(b, gains[b], sampleRate, NO), point));
    }
    return sum;
}

#pragma mark - The layout

// In No Cap, undo the fitted DC gain below 20 Hz. Four low shelves form
// a Butterworth high-pass response with a finite floor. Moving the zeros
// with the gain leaves DC at unity even for small corrections.
enum { kRolloffSections = 4, kMaxSections = kVibeLoudnessCompensationBands + kRolloffSections };

static void VibeRollOffBass(VibeListeningBiquad *bands, double sampleRate) {
    double dc = VibeEQResponseDB(bands, kVibeLoudnessCompensationBands, 0, sampleRate);
    double gain = -dc / (double)kRolloffSections;
    // Keep the poles at 17.5 Hz. This costs less than 0.5 dB at 20 Hz.
    double center = 17.5 * pow(10, gain / 80);
    for (int i = 0; i < kRolloffSections; i++) {
        double q = 0.5 / cos(M_PI * (2 * i + 1) / (4 * kRolloffSections));
        bands[kVibeLoudnessCompensationBands + i] =
            VibeListeningBiquadMake(VibeEQBandTypeLowShelf, center, gain, q, sampleRate);
    }
}

// One attenuation's filters. The queue builds it, the render owns it once it
// takes it, and hands it back on the retired list.
typedef struct VibeCompensationProgram {
    struct VibeCompensationProgram *next;  // on the retired list
    BOOL neutral;
    BOOL uncapped;
    double inputGain;
    float faderGain; // negative when the host fader moves independently
    double complex bassResponse;
    VibeListeningBiquad bands[kMaxSections];
} VibeCompensationProgram;

struct VibeLoudnessCompensation {
    uint32_t channels;
    double sampleRate;
    uint32_t fadeFrames, volumeFadeFrames, shapeFadeFrames;
    _Atomic(VibeCompensationProgram *) pending;
    _Atomic(VibeCompensationProgram *) retired;
    // The queue's: what it published last.
    _Atomic double attenuationDB;
    double volumeCutDB, appCutDB, headroomDB, strength; // publisher only
    float faderGain;
    BOOL uncapped;
    _Atomic double bassBoostDB;
    VibeListeningBiquad publishedBands[kMaxSections];

    // The render's own. current plays; previous, while fading, is faded from.
    // NULL plays the input as it is. Each has a bank of filter state: current
    // the one `bank` names, previous the other.
    VibeCompensationProgram *current, *previous;
    BOOL fading, resting, pairedRamp;
    float peakGain, releaseStep;
    uint32_t peakHold;
    _Atomic double renderedBassPower;
    uint32_t fadePosition;
    int bank;
    double state[2][kVibeLoudnessCompensationMaxChannels][kMaxSections][2];
    float *scratch[kVibeLoudnessCompensationMaxChannels];  // kChunkFrames each
    float *storage;
    uint64_t rendered;

    _Atomic int32_t engaged;
    _Atomic uint64_t renders;
};

#pragma mark - The queue

// TRAP: Clang drops a memset(0) after calloc, and turns malloc and memset into
// calloc, so the audio thread would take the page faults. A volatile write
// per page takes them here.
static void VibeCompensationTouch(void *memory, size_t size) {
    volatile char *bytes = memory;
    for (size_t i = 0; i < size; i += 4096) {
        bytes[i] = 0;
    }
}

static void VibeCompensationFreeList(VibeCompensationProgram *program) {
    while (program) {
        VibeCompensationProgram *next = program->next;
        free(program);
        program = next;
    }
}

VibeLoudnessCompensation *VibeLoudnessCompensationCreate(uint32_t channels, double sampleRate) {
    if (channels < 1 || channels > kVibeLoudnessCompensationMaxChannels || !isfinite(sampleRate) || sampleRate < 8000) {
        return NULL;
    }
    VibeLoudnessCompensation *stage = calloc(1, sizeof(VibeLoudnessCompensation));
    if (!stage) {
        return NULL;
    }
    size_t storageSize = (size_t)channels * kChunkFrames * sizeof(float);
    stage->storage = calloc(1, storageSize);
    if (!stage->storage) {
        free(stage);
        return NULL;
    }
    VibeCompensationTouch(stage->storage, storageSize);
    VibeCompensationTouch(stage, sizeof(VibeLoudnessCompensation));
    for (uint32_t c = 0; c < channels; c++) {
        stage->scratch[c] = stage->storage + (size_t)c * kChunkFrames;
    }
    stage->channels = channels;
    stage->sampleRate = sampleRate;
    stage->peakGain = 1;
    stage->releaseStep = (float)(1.0 / (0.1 * sampleRate));
    stage->volumeFadeFrames = VibeFadeFramesForMilliseconds(kFadeDurationMilliseconds, sampleRate);
    stage->shapeFadeFrames = VibeFadeFramesForMilliseconds(600, sampleRate);
    stage->resting = YES;
    atomic_init(&stage->pending, NULL);
    atomic_init(&stage->retired, NULL);
    atomic_init(&stage->attenuationDB, 0);
    atomic_init(&stage->bassBoostDB, 0);
    stage->faderGain = -1;
    atomic_init(&stage->renderedBassPower, 1);
    atomic_init(&stage->engaged, 0);
    atomic_init(&stage->renders, 0);
    return stage;
}

void VibeLoudnessCompensationFree(VibeLoudnessCompensation *stage) {
    if (!stage) {
        return;
    }
    VibeCompensationFreeList(atomic_exchange(&stage->pending, NULL));
    VibeCompensationFreeList(atomic_exchange(&stage->retired, NULL));
    free(stage->current);
    free(stage->previous);
    free(stage->storage);
    free(stage);
}

BOOL VibeLoudnessCompensationSetAttenuation(VibeLoudnessCompensation *stage, double attenuationDB) {
    return VibeLoudnessCompensationSetCurve(stage, attenuationDB, attenuationDB, 1, NO);
}

static void VibeFitBank(VibeListeningBiquad *bands, double rate, double cut, double strength, BOOL uncapped) {
    double gains[kVibeLoudnessCompensationBands];
    VibeFitGains(VibeHeldAttenuation(cut), strength, uncapped, rate, gains);
    for (int b = 0; b < kVibeLoudnessCompensationBands; b++) {
        bands[b] = VibeShapeBiquad(b, gains[b], rate, uncapped);
    }
    if (uncapped) VibeRollOffBass(bands, rate);
}

// The fit includes DC and Nyquist for stability. Reserve only the peak
// inside the listening band.
static double VibeCompensationPeak(const VibeListeningBiquad *bands, double rate) {
    double peak = 1;
    for (int j = 1; j < kFitPoints; j++) {
        if (j == kFitGrid - 1) continue;
        VibeFitPoint point = VibeFitPointAt(VibeFitFrequency(j, rate), rate);
        peak = fmax(peak, VibeBankPower(bands, kVibeLoudnessCompensationBands, point));
    }
    return 10 * log10(peak);
}

static double VibeFitReference(VibeListeningBiquad *bands, double rate, double cut, double appCut, double strength) {
    double headroom = 0;
    double ceiling = strength * kVibeLoudnessCompensationMaxBoostDB;
    for (int pass = 0; pass < 4; pass++) {
        VibeFitBank(bands, rate, cut + headroom, strength, NO);
        if (appCut >= cut || appCut >= ceiling) return 0;
        double next = fmax(0, VibeCompensationPeak(bands, rate) - appCut);
        if (cut >= kVibeLoudnessCompensationMaxCurveCutDB || fabs(next - headroom) < 0.1) return next;
        // A straight iteration can take more than four fits at small cuts.
        // Use the slope between the first two fits to predict the fixed point.
        if (pass == 1 && next > headroom && next < 2 * headroom) {
            double slope = (next - headroom) / headroom;
            headroom = fmin(ceiling - appCut, headroom / (1 - slope));
        } else {
            headroom = next;
        }
    }
    return headroom;
}

static BOOL VibePublishCurve(VibeLoudnessCompensation *stage, double attenuationDB, double appCutDB,
                             double strength, BOOL uncapped, float faderGain) {
    strength = isfinite(strength) ? fmin(1, fmax(0, strength)) : 0;
    // The render pushed these after its last read of them.
    VibeCompensationFreeList(atomic_exchange_explicit(&stage->retired, NULL, memory_order_acquire));
    double cut = strength > 0 && isfinite(attenuationDB) && attenuationDB >= kNeutralAttenuationDB ? attenuationDB : 0;
    double appCut = isfinite(appCutDB) ? fmin(cut, fmax(0, appCutDB)) : 0;
    BOOL sameCurve = strength == stage->strength && uncapped == stage->uncapped;
    if (stage->faderGain == faderGain && VibeHeldAttenuation(cut) == VibeHeldAttenuation(stage->volumeCutDB) &&
        (!cut || (sameCurve && VibeHeldAttenuation(appCut) == VibeHeldAttenuation(stage->appCutDB)))) {
        atomic_store_explicit(&stage->attenuationDB, cut + stage->headroomDB, memory_order_relaxed);
        return YES;
    }
    VibeCompensationProgram *program = calloc(1, sizeof(VibeCompensationProgram));
    if (!program) {
        return NO;
    }
    VibeCompensationTouch(program, sizeof(VibeCompensationProgram));
    // Both choices use Reference's headroom. Feeding the uncapped peak back
    // would change the comparison level and demand still more bass.
    double headroom = 0;
    if (!uncapped || (appCut < cut && appCut < strength * kVibeLoudnessCompensationMaxBoostDB)) {
        headroom = VibeFitReference(program->bands, stage->sampleRate, cut, appCut, strength);
    }
    if (uncapped) VibeFitBank(program->bands, stage->sampleRate, cut + headroom, strength, YES);
    program->faderGain = stage->faderGain = faderGain;
    stage->volumeCutDB = cut;
    stage->appCutDB = appCut;
    stage->headroomDB = headroom;
    stage->uncapped = uncapped;
    program->uncapped = uncapped;
    stage->strength = strength;
    program->inputGain = pow(10, -headroom / 20);
    program->neutral = cut == 0 && headroom == 0;
    VibeFitPoint bass = VibeFitPointAt(kVibeLoudnessCompensationBassHz, stage->sampleRate);
    double complex response = 1;
    double complex z = bass.c1 - I * bass.s1;
    int count = uncapped ? kMaxSections : kVibeLoudnessCompensationBands;
    for (int b = 0; b < count; b++) {
        VibeListeningBiquad f = program->bands[b];
        response *= (f.b0 + z * (f.b1 + z * f.b2)) / (1.0 + z * (f.a1 + z * f.a2));
    }
    atomic_store_explicit(&stage->attenuationDB, cut + headroom, memory_order_relaxed);
    program->bassResponse = response;
    memcpy(stage->publishedBands, program->bands, sizeof(program->bands));
    double bassBoost = program->neutral ? 0 : 20 * log10(cabs(response));
    atomic_store_explicit(&stage->bassBoostDB, bassBoost, memory_order_relaxed);
    // A program the render never took is still the queue's.
    free(atomic_exchange_explicit(&stage->pending, program, memory_order_acq_rel));
    return YES;
}

BOOL VibeLoudnessCompensationSetCurve(VibeLoudnessCompensation *stage, double attenuationDB, double appCutDB,
                                      double strength, BOOL uncapped) {
    return VibePublishCurve(stage, attenuationDB, appCutDB, strength, uncapped, -1);
}

BOOL VibeLoudnessCompensationSetPlayerVolume(VibeLoudnessCompensation *stage, float volume, double deviceCutDB,
                                             double strength, BOOL uncapped) {
    double appCut = volume > 0 ? -60.0 * log10(volume) : kVibeLoudnessCompensationMaxAttenuationDB;
    float paired = deviceCutDB > 0 && strength > 0 ? volume * volume * volume : -1;
    return VibePublishCurve(stage, appCut + deviceCutDB, appCut, strength, uncapped, paired);
}

double VibeLoudnessCompensationAttenuationDB(const VibeLoudnessCompensation *stage) {
    return atomic_load_explicit(&stage->attenuationDB, memory_order_relaxed);
}

double VibeLoudnessCompensationHeadroomDB(const VibeLoudnessCompensation *stage) {
    return stage->headroomDB;
}

double VibeLoudnessCompensationBassBoostDB(const VibeLoudnessCompensation *stage) {
    return atomic_load_explicit(&stage->bassBoostDB, memory_order_relaxed);
}

double VibeLoudnessCompensationPublishedResponseDB(const VibeLoudnessCompensation *stage, double frequency) {
    if (VibeLoudnessCompensationAttenuationDB(stage) == 0) return 0;
    VibeFitPoint point = VibeFitPointAt(frequency, stage->sampleRate);
    int count = stage->uncapped ? kMaxSections : kVibeLoudnessCompensationBands;
    return 10 * log10(VibeBankPower(stage->publishedBands, count, point));
}

double VibeLoudnessCompensationRenderedBassBoostDB(const VibeLoudnessCompensation *stage) {
    return 10 * log10(fmax(1e-30, atomic_load_explicit(&stage->renderedBassPower, memory_order_relaxed)));
}

uint32_t VibeLoudnessCompensationChannels(const VibeLoudnessCompensation *stage) CA_REALTIME_API {
    return stage->channels;
}

double VibeLoudnessCompensationSampleRate(const VibeLoudnessCompensation *stage) {
    return stage->sampleRate;
}

BOOL VibeLoudnessCompensationEngaged(const VibeLoudnessCompensation *stage) CA_REALTIME_API {
    return atomic_load_explicit(&stage->engaged, memory_order_relaxed) != 0;
}

uint64_t VibeLoudnessCompensationRenders(const VibeLoudnessCompensation *stage) {
    return atomic_load_explicit(&stage->renders, memory_order_relaxed);
}

#pragma mark - The audio thread

VIBE_REALTIME_CHECKED_BEGIN
static void VibeCompensationRetire(VibeLoudnessCompensation *stage, VibeCompensationProgram *program) CA_REALTIME_API {
    if (!program) {
        return;
    }
    VibeCompensationProgram *head = atomic_load_explicit(&stage->retired, memory_order_relaxed);
    program->next = head;
    if (!atomic_compare_exchange_strong_explicit(&stage->retired, &head, program, memory_order_release,
                                                  memory_order_relaxed)) {
        // The sole publisher only takes lists. The head is still empty.
        program->next = NULL;
        atomic_store_explicit(&stage->retired, program, memory_order_release);
    }
}

static inline BOOL VibeCompensationPasses(const VibeCompensationProgram *program) CA_REALTIME_API {
    return !program || program->neutral;
}

// The program's filters over `frames` of each channel in place, in transposed
// direct form II, with the state of `bank`.
static void VibeCompensationRun(VibeLoudnessCompensation *stage, const VibeCompensationProgram *program, int bank,
                                float *const *buffers, uint32_t channels, uint32_t frames) CA_REALTIME_API {
    if (VibeCompensationPasses(program)) {
        return;
    }
    for (uint32_t c = 0; c < channels; c++) {
        float *samples = buffers[c];
        if (program->inputGain != 1) {
            for (uint32_t i = 0; i < frames; i++) samples[i] = (float)(samples[i] * program->inputGain);
        }
        int count = program->uncapped ? kMaxSections : kVibeLoudnessCompensationBands;
        for (int b = 0; b < count; b++) {
            VibeListeningBiquad f = program->bands[b];
            double *s = stage->state[bank][c][b];
            double s1 = s[0], s2 = s[1];
            for (uint32_t i = 0; i < frames; i++) {
                double x = samples[i];
                double y = f.b0 * x + s1;
                s1 = f.b1 * x - f.a1 * y + s2;
                s2 = f.b2 * x - f.a2 * y;
                samples[i] = (float)y;
            }
            // A decaying tail never reaches the denormal range.
            s[0] = fabs(s1) < kDenormalFloor ? 0 : s1;
            s[1] = fabs(s2) < kDenormalFloor ? 0 : s2;
        }
    }
}

// Renders the first frames of a chunk and returns how many: a fade's end
// splits a chunk, so the frames after it play the new program alone. Raises
// `changed` when it changed a sample.
static uint32_t VibeCompensationChunk(VibeLoudnessCompensation *stage, float *const *buffers, uint32_t frames,
                                      uint32_t sliceFrames, BOOL *changed) CA_REALTIME_API {
    uint32_t channels = stage->channels;
    // A paired fader can start only at a slice boundary, even when the
    // scratch buffer splits the slice or an earlier fade ends mid-slice.
    if (!stage->fading && (sliceFrames || !stage->current || stage->current->faderGain < 0)) {
        VibeCompensationProgram *next = atomic_exchange_explicit(&stage->pending, NULL, memory_order_acquire);
        if (next) {
            if (VibeCompensationPasses(stage->current) && next->neutral) {
                VibeCompensationRetire(stage, stage->current);
                stage->current = next;
            }
            else {
                // A different set of poles cannot reuse the old delay values.
                // Let the low bands settle while the old bank fades away.
                BOOL dry = VibeCompensationPasses(stage->current);
                BOOL changedShape = !dry && !next->neutral && stage->current->uncapped != next->uncapped;
                stage->fadeFrames = changedShape ? stage->shapeFadeFrames : stage->volumeFadeFrames;
                stage->pairedRamp = !dry && !changedShape && stage->current->faderGain >= 0 &&
                    next->faderGain >= 0 && stage->current->faderGain != next->faderGain &&
                    stage->current->inputGain != next->inputGain;
                if (stage->pairedRamp) stage->fadeFrames = sliceFrames;
                int fresh = 1 - stage->bank;
                if (dry || changedShape) {
                    memset(stage->state[fresh], 0, sizeof(stage->state[fresh]));
                }
                else {
                    memcpy(stage->state[fresh], stage->state[stage->bank], sizeof(stage->state[fresh]));
                    // Delay values carry the old input gain too.
                    double ratio = next->inputGain / stage->current->inputGain;
                    if (ratio != 1) {
                        for (uint32_t c = 0; c < channels; c++) {
                            for (int b = 0; b < kMaxSections; b++) {
                                stage->state[fresh][c][b][0] *= ratio;
                                stage->state[fresh][c][b][1] *= ratio;
                            }
                        }
                    }
                }
                stage->bank = fresh;
                stage->previous = stage->current;
                stage->current = next;
                stage->fading = YES;
                stage->fadePosition = 0;
            }
        }
    }
    if (!stage->fading) {
        *changed = *changed || !VibeCompensationPasses(stage->current);
        VibeCompensationRun(stage, stage->current, stage->bank, buffers, channels, frames);
        return frames;
    }
    *changed = YES;
    uint32_t count = stage->fadeFrames - stage->fadePosition;
    if (count > frames) {
        count = frames;
    }
    float *old[kVibeLoudnessCompensationMaxChannels] = {NULL};
    for (uint32_t c = 0; c < channels; c++) {
        memcpy(stage->scratch[c], buffers[c], count * sizeof(float));
        old[c] = stage->scratch[c];
    }
    VibeCompensationRun(stage, stage->previous, 1 - stage->bank, old, channels, count);
    VibeCompensationRun(stage, stage->current, stage->bank, buffers, channels, count);
    for (uint32_t c = 0; c < channels; c++) {
        float *out = buffers[c];
        const float *from = old[c];
        for (uint32_t i = 0; i < count; i++) {
            float gain;
            if (stage->pairedRamp) {
                // The downstream fader ramps linearly too. Weight the banks
                // so their product is one ramp between the two audible gains.
                float t = (float)(stage->fadePosition + i) / (float)stage->fadeFrames;
                float previous = (1 - t) * stage->previous->faderGain;
                float next = t * stage->current->faderGain;
                float sum = previous + next;
                gain = sum > 0 ? next / sum : t;
            } else {
                gain = VibeFadeGainAtFrame(VibeFadeCurveLinear, 0.0f, 1.0f, stage->fadePosition + i, stage->fadeFrames);
            }
            out[i] = from[i] + (out[i] - from[i]) * gain;
        }
    }
    stage->fadePosition += count;
    if (stage->fadePosition >= stage->fadeFrames) {
        VibeCompensationRetire(stage, stage->previous);
        stage->previous = NULL;
        stage->fading = NO;
    }
    return count;
}

void VibeLoudnessCompensationRender(VibeLoudnessCompensation *stage, float *const *channels,
                                    uint32_t frames) CA_REALTIME_API {
    if (stage->resting && !atomic_load_explicit(&stage->pending, memory_order_relaxed)) {
        atomic_store_explicit(&stage->engaged, 0, memory_order_relaxed);
        return;
    }
    for (uint32_t c = 0; c < stage->channels; c++) {
        for (uint32_t i = 0; i < frames; i++) {
            if (!isfinite(channels[c][i])) channels[c][i] = 0;
        }
    }
    BOOL touched = NO;
    float *chunk[kVibeLoudnessCompensationMaxChannels] = {NULL};
    for (uint32_t offset = 0; offset < frames;) {
        uint32_t count = frames - offset < kChunkFrames ? frames - offset : kChunkFrames;
        chunk[0] = channels[0] + offset;
        for (uint32_t c = 1; c < stage->channels; c++) {
            chunk[c] = channels[c] + offset;
        }
        offset += VibeCompensationChunk(stage, chunk, count, offset ? 0 : frames, &touched);
    }
    double complex bass = VibeCompensationPasses(stage->current) ? 1 : stage->current->bassResponse;
    if (stage->fading) {
        double complex previous = VibeCompensationPasses(stage->previous) ? 1 : stage->previous->bassResponse;
        double t = (double)stage->fadePosition / stage->fadeFrames;
        // Weight each filter by its share of the blended midrange level.
        double from = stage->previous ? stage->previous->inputGain : 1;
        double to = stage->current->inputGain;
        bass = previous + (bass - previous) * (to * t / (from + (to - from) * t));
    }
    double power = creal(bass) * creal(bass) + cimag(bass) * cimag(bass);
    atomic_store_explicit(&stage->renderedBassPower, power, memory_order_relaxed);
    stage->resting = !stage->fading && VibeCompensationPasses(stage->current);
    stage->rendered++;
    // A slice the fade into a pass-through ended in still changed samples.
    atomic_store_explicit(&stage->engaged, touched || !stage->resting ? 1 : 0, memory_order_relaxed);
    atomic_store_explicit(&stage->renders, stage->rendered, memory_order_relaxed);
}

float VibeLoudnessCompensationFaderGain(const VibeLoudnessCompensation *stage, float requested) CA_REALTIME_API {
    return stage->current && stage->current->faderGain >= 0 ? stage->current->faderGain : requested;
}

BOOL VibeLoudnessCompensationProtectOutput(VibeLoudnessCompensation *stage, float *const *channels,
                                           uint32_t frames) CA_REALTIME_API {
    BOOL touched = NO;
    // Link the channels so a bass peak cannot shift the stereo image. Hold the
    // reduction across a bass cycle, then release it even during a fade to dry.
    if (VibeLoudnessCompensationEngaged(stage) || stage->peakGain < 1) {
        for (uint32_t i = 0; i < frames; i++) {
            float peak = 0;
            for (uint32_t c = 0; c < stage->channels; c++) peak = fmaxf(peak, fabsf(channels[c][i]));
            float gain = stage->peakGain;
            if (stage->peakHold) stage->peakHold--;
            else gain = fminf(1, gain + stage->releaseStep);
            if (peak * gain > 0.9999f) {
                gain = 0.9999f / peak;
                stage->peakHold = stage->volumeFadeFrames * 5;
            }
            if (gain < 1) {
                for (uint32_t c = 0; c < stage->channels; c++) channels[c][i] *= gain;
                touched = YES;
            }
            stage->peakGain = gain;
        }
    }
    return touched;
}
VIBE_REALTIME_END
