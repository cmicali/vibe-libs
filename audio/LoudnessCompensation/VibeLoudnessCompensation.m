//
//  VibeLoudnessCompensation.m
//  vibe-libs
//

#import "VibeLoudnessCompensation.h"
#import "VibeListeningBiquad.h"
#import "FadeMath.h"
#import "VibeMacros.h"
#include <math.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>

enum { kChunkFrames = 512 };  // the scratch's length
static const double kDenormalFloor = 1e-25;
// An attenuation under this is none, so the stage passes the signal through.
static const double kNeutralAttenuationDB = 1e-3;

#pragma mark - ISO 226:2003

// The standard's Table 1: the frequencies, the exponent αf, the magnitude of
// the linear transfer function LU, and the threshold of hearing Tf.
enum { kISOFrequencies = 29, kISO1kHz = 17 };
static const double kISOHz[kISOFrequencies] = {
    20, 25, 31.5, 40, 50, 63, 80, 100, 125, 160, 200, 250, 315, 400, 500, 630, 800, 1000, 1250, 1600,
    2000, 2500, 3150, 4000, 5000, 6300, 8000, 10000, 12500,
};
static const double kISOAlpha[kISOFrequencies] = {
    0.532, 0.506, 0.480, 0.455, 0.432, 0.409, 0.387, 0.367, 0.349, 0.330, 0.315, 0.301, 0.288, 0.276, 0.267,
    0.259, 0.253, 0.250, 0.246, 0.244, 0.243, 0.243, 0.243, 0.242, 0.242, 0.245, 0.254, 0.271, 0.301,
};
static const double kISOLU[kISOFrequencies] = {
    -31.6, -27.2, -23.0, -19.1, -15.9, -13.0, -10.3, -8.1, -6.2, -4.5, -3.1, -2.0, -1.1, -0.4, 0.0,
    0.3, 0.5, 0.0, -2.7, -4.1, -1.0, 1.7, 2.5, 1.2, -2.1, -7.1, -11.2, -10.7, -3.1,
};
static const double kISOTf[kISOFrequencies] = {
    78.5, 68.7, 59.5, 51.1, 44.0, 37.5, 31.5, 26.5, 22.1, 17.9, 14.4, 11.4, 8.6, 6.2, 4.4,
    3.0, 2.2, 2.4, 3.5, 1.7, -1.3, -4.2, -6.0, -5.4, -1.5, 6.0, 12.6, 13.9, 12.3,
};

// The sound pressure level, in dB, of a tone at the standard's frequency `i`
// that sounds as loud as `phon` (the standard's equation 1).
static double VibeISOLevel(int i, double phon) {
    double alpha = kISOAlpha[i];
    double af = 4.47e-3 * (pow(10.0, 0.025 * phon) - 1.15)
            + pow(0.4 * pow(10.0, (kISOTf[i] + kISOLU[i]) / 10.0 - 9.0), alpha);
    return 10.0 / alpha * log10(af) - kISOLU[i] + 94.0;
}

static double VibeHeldAttenuation(double attenuationDB) {
    if (!(attenuationDB > 0)) {
        return 0;
    }
    return fmin(attenuationDB, kVibeLoudnessCompensationMaxAttenuationDB);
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
// These were searched to hold the worst error over 0 to 60 dB and 32 to
// 384 kHz lowest, with no response past the cap: it is under 1.12 dB from
// 20 Hz to 16 kHz.
typedef struct {
    VibeEQBandType type;
    double frequency, q;
} VibeCompensationShape;
static const VibeCompensationShape kShapes[kVibeLoudnessCompensationBands] = {
    {VibeEQBandTypeLowShelf, 90.3, 0.626},
    {VibeEQBandTypeLowShelf, 278.2, 0.572},
    {VibeEQBandTypePeak, 2737.0, 0.515},
    {VibeEQBandTypeHighShelf, 10142.2, 0.877},
};

enum { kFitPoints = 120, kFitRounds = 6, kFitSteps = 8 };
static const double kFitLowHz = 20, kFitHighHz = 16000;
static const double kFitStepDB = 0.01;   // the derivative's step
static const double kFitTopShare = 0.4;  // of the rate: the highest band a fit moves
static const double kFitMaxGainDB = 24;
// Fits that lower the capped target until the response stays under the cap.
enum { kFitCapPasses = 4 };
static const double kFitCapMarginDB = 0.02;

// A point's trig, so each response is a few multiplies.
typedef struct {
    double c1, s1, c2, s2;
} VibeFitPoint;

static VibeFitPoint VibeFitPointAt(double frequency, double sampleRate) {
    double w = 2.0 * M_PI * frequency / sampleRate;
    return (VibeFitPoint){cos(w), sin(w), cos(2 * w), sin(2 * w)};
}

static double VibeFitResponseDB(VibeListeningBiquad f, VibeFitPoint p) {
    double nr = f.b0 + f.b1 * p.c1 + f.b2 * p.c2, ni = -(f.b1 * p.s1 + f.b2 * p.s2);
    double dr = 1.0 + f.a1 * p.c1 + f.a2 * p.c2, di = -(f.a1 * p.s1 + f.a2 * p.s2);
    return 10.0 * log10(fmax((nr * nr + ni * ni) / (dr * dr + di * di), 1e-30));
}

static VibeListeningBiquad VibeShapeBiquad(int band, double gainDB, double sampleRate) {
    return VibeListeningBiquadMake(kShapes[band].type, kShapes[band].frequency, gainDB, kShapes[band].q, sampleRate);
}

// Whether a band is fitted at `sampleRate`. A band too near the rate's top
// has too little room to shape, and its gain runs away, so it stays at 0 dB.
static BOOL VibeShapeFits(int band, double sampleRate) {
    return kShapes[band].frequency < kFitTopShare * sampleRate;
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

// The fitted response at every point, and its highest.
static double VibeFitResponses(const double gains[kVibeLoudnessCompensationBands], const VibeFitPoint *points,
                               double sampleRate, double *responses) {
    VibeListeningBiquad at[kVibeLoudnessCompensationBands];
    for (int b = 0; b < kVibeLoudnessCompensationBands; b++) at[b] = VibeShapeBiquad(b, gains[b], sampleRate);
    double highest = -INFINITY;
    for (int j = 0; j < kFitPoints; j++) {
        double sum = 0;
        for (int b = 0; b < kVibeLoudnessCompensationBands; b++) sum += VibeFitResponseDB(at[b], points[j]);
        responses[j] = sum;
        highest = fmax(highest, sum);
    }
    return highest;
}

// Gauss-Newton on the gains over the points, then reweighted toward the
// worst points, so the fit's largest error comes down, not only its mean.
static void VibeFitGainsTo(const VibeFitPoint *points, const double *target, double sampleRate,
                           double gains[kVibeLoudnessCompensationBands]) {
    const int k = kVibeLoudnessCompensationBands;
    for (int b = 0; b < k; b++) gains[b] = 0;
    double weight[kFitPoints], error[kFitPoints];
    for (int j = 0; j < kFitPoints; j++) weight[j] = 1;
    for (int round = 0; round < kFitRounds; round++) {
        for (int step = 0; step < kFitSteps; step++) {
            VibeListeningBiquad at[kVibeLoudnessCompensationBands], nudged[kVibeLoudnessCompensationBands];
            for (int b = 0; b < k; b++) {
                at[b] = VibeShapeBiquad(b, gains[b], sampleRate);
                nudged[b] = VibeShapeBiquad(b, gains[b] + kFitStepDB, sampleRate);
            }
            double m[kVibeLoudnessCompensationBands][kVibeLoudnessCompensationBands + 1] = {{0}};
            for (int j = 0; j < kFitPoints; j++) {
                double response[kVibeLoudnessCompensationBands], slope[kVibeLoudnessCompensationBands];
                double sum = 0;
                for (int b = 0; b < k; b++) {
                    response[b] = VibeFitResponseDB(at[b], points[j]);
                    slope[b] = VibeShapeFits(b, sampleRate)
                            ? (VibeFitResponseDB(nudged[b], points[j]) - response[b]) / kFitStepDB : 0;
                    sum += response[b];
                }
                double residual = sum - target[j];
                for (int b = 0; b < k; b++) {
                    for (int c = 0; c < k; c++) m[b][c] += weight[j] * slope[b] * slope[c];
                    m[b][k] -= weight[j] * slope[b] * residual;
                }
            }
            for (int b = 0; b < k; b++) m[b][b] += 1e-6;
            VibeFitSolve(m);
            for (int b = 0; b < k; b++) {
                gains[b] = fmin(fmax(gains[b] + m[b][k], -kFitMaxGainDB), kFitMaxGainDB);
            }
        }
        double responses[kFitPoints];
        VibeFitResponses(gains, points, sampleRate, responses);
        double worst = 1e-9;
        for (int j = 0; j < kFitPoints; j++) {
            error[j] = fabs(responses[j] - target[j]);
            worst = fmax(worst, error[j]);
        }
        for (int j = 0; j < kFitPoints; j++) weight[j] *= 1 + 2 * error[j] / worst;
    }
}

// The filters' gains for `attenuationDB`, already held, at `sampleRate`. A
// fit ripples around a capped target, so where it rises past the cap, the
// capped part of the target comes down by as much, and it fits again.
static void VibeFitGains(double attenuationDB, double sampleRate, double gains[kVibeLoudnessCompensationBands]) {
    for (int b = 0; b < kVibeLoudnessCompensationBands; b++) gains[b] = 0;
    if (attenuationDB < kNeutralAttenuationDB) {
        return;
    }
    double boosts[kISOFrequencies];
    VibeISOBoosts(attenuationDB, boosts);
    double cap = VibeCapDB(attenuationDB);
    double top = fmin(kFitHighHz, 0.45 * sampleRate);
    VibeFitPoint points[kFitPoints];
    double boost[kFitPoints], target[kFitPoints], responses[kFitPoints];
    for (int j = 0; j < kFitPoints; j++) {
        double frequency = kFitLowHz * pow(top / kFitLowHz, (double)j / (kFitPoints - 1));
        points[j] = VibeFitPointAt(frequency, sampleRate);
        boost[j] = VibeInterpolatedBoost(boosts, frequency);
    }
    double ceiling = cap;
    for (int pass = 0; pass < kFitCapPasses; pass++) {
        for (int j = 0; j < kFitPoints; j++) target[j] = fmin(boost[j], ceiling);
        VibeFitGainsTo(points, target, sampleRate, gains);
        double over = VibeFitResponses(gains, points, sampleRate, responses) - cap;
        if (over <= 0) {
            return;
        }
        ceiling -= over + kFitCapMarginDB;
    }
}

double VibeLoudnessCompensationResponseDB(double frequency, double attenuationDB, double sampleRate) {
    double gains[kVibeLoudnessCompensationBands];
    VibeFitGains(VibeHeldAttenuation(attenuationDB), sampleRate, gains);
    VibeFitPoint point = VibeFitPointAt(frequency, sampleRate);
    double sum = 0;
    for (int b = 0; b < kVibeLoudnessCompensationBands; b++) {
        sum += VibeFitResponseDB(VibeShapeBiquad(b, gains[b], sampleRate), point);
    }
    return sum;
}

#pragma mark - The layout

// One attenuation's filters. The queue builds it, the render owns it once it
// takes it, and hands it back on the retired list.
typedef struct VibeCompensationProgram {
    struct VibeCompensationProgram *next;  // on the retired list
    BOOL neutral;
    VibeListeningBiquad bands[kVibeLoudnessCompensationBands];
} VibeCompensationProgram;

struct VibeLoudnessCompensation {
    uint32_t channels;
    double sampleRate;
    uint32_t fadeFrames;
    _Atomic(VibeCompensationProgram *) pending;
    _Atomic(VibeCompensationProgram *) retired;
    // The queue's: what it published last.
    _Atomic double attenuationDB;
    _Atomic double bassBoostDB;

    // The render's own. current plays; previous, while fading, is faded from.
    // NULL plays the input as it is. Each has a bank of filter state: current
    // the one `bank` names, previous the other.
    VibeCompensationProgram *current, *previous;
    BOOL fading, resting;
    uint32_t fadePosition;
    int bank;
    double state[2][kVibeLoudnessCompensationMaxChannels][kVibeLoudnessCompensationBands][2];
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
    if (channels < 1 || channels > kVibeLoudnessCompensationMaxChannels || !(sampleRate >= 8000)) {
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
    stage->fadeFrames = VibeFadeFramesForMilliseconds(kFadeDurationMilliseconds, sampleRate);
    stage->resting = YES;
    atomic_init(&stage->pending, NULL);
    atomic_init(&stage->retired, NULL);
    atomic_init(&stage->attenuationDB, 0);
    atomic_init(&stage->bassBoostDB, 0);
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
    // The render pushed these after its last read of them.
    VibeCompensationFreeList(atomic_exchange_explicit(&stage->retired, NULL, memory_order_acquire));
    double held = VibeHeldAttenuation(attenuationDB);
    VibeCompensationProgram *program = calloc(1, sizeof(VibeCompensationProgram));
    if (!program) {
        return NO;
    }
    VibeCompensationTouch(program, sizeof(VibeCompensationProgram));
    double gains[kVibeLoudnessCompensationBands];
    VibeFitGains(held, stage->sampleRate, gains);
    program->neutral = held < kNeutralAttenuationDB;
    VibeFitPoint bass = VibeFitPointAt(kVibeLoudnessCompensationBassHz, stage->sampleRate);
    double bassBoost = 0;
    for (int b = 0; b < kVibeLoudnessCompensationBands; b++) {
        program->bands[b] = VibeShapeBiquad(b, gains[b], stage->sampleRate);
        bassBoost += program->neutral ? 0 : VibeFitResponseDB(program->bands[b], bass);
    }
    atomic_store_explicit(&stage->attenuationDB, program->neutral ? 0 : held, memory_order_relaxed);
    atomic_store_explicit(&stage->bassBoostDB, bassBoost, memory_order_relaxed);
    // A program the render never took is still the queue's.
    free(atomic_exchange_explicit(&stage->pending, program, memory_order_acq_rel));
    return YES;
}

double VibeLoudnessCompensationAttenuationDB(const VibeLoudnessCompensation *stage) {
    return atomic_load_explicit(&stage->attenuationDB, memory_order_relaxed);
}

double VibeLoudnessCompensationBassBoostDB(const VibeLoudnessCompensation *stage) {
    return atomic_load_explicit(&stage->bassBoostDB, memory_order_relaxed);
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
    do {
        program->next = head;
    } while (!atomic_compare_exchange_weak_explicit(&stage->retired, &head, program, memory_order_release,
                                                    memory_order_relaxed));
}

static inline BOOL VibeCompensationPasses(const VibeCompensationProgram *program) CA_REALTIME_API {
    return !program || program->neutral;
}

// The program's filters over `frames` of each channel in place, in transposed
// direct form II, with the state of `bank`.
static void VibeCompensationRun(VibeLoudnessCompensation *stage, const VibeCompensationProgram *program, int bank,
                                float *const *buffers, uint32_t frames) CA_REALTIME_API {
    if (VibeCompensationPasses(program)) {
        return;
    }
    for (uint32_t c = 0; c < stage->channels; c++) {
        float *samples = buffers[c];
        for (int b = 0; b < kVibeLoudnessCompensationBands; b++) {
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
                                      BOOL *changed) CA_REALTIME_API {
    uint32_t channels = stage->channels;
    if (!stage->fading) {
        VibeCompensationProgram *next = atomic_exchange_explicit(&stage->pending, NULL, memory_order_acquire);
        if (next) {
            if (VibeCompensationPasses(stage->current) && next->neutral) {
                VibeCompensationRetire(stage, stage->current);
                stage->current = next;
            }
            else {
                // The new program starts from the old one's state, so a small
                // move carries on smoothly. From a pass-through it starts at
                // rest, which is where filters at 0 dB hold theirs.
                int fresh = 1 - stage->bank;
                if (VibeCompensationPasses(stage->current)) {
                    memset(stage->state[fresh], 0, sizeof(stage->state[fresh]));
                }
                else {
                    memcpy(stage->state[fresh], stage->state[stage->bank], sizeof(stage->state[fresh]));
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
        VibeCompensationRun(stage, stage->current, stage->bank, buffers, frames);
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
    VibeCompensationRun(stage, stage->previous, 1 - stage->bank, old, count);
    VibeCompensationRun(stage, stage->current, stage->bank, buffers, count);
    for (uint32_t c = 0; c < channels; c++) {
        float *out = buffers[c];
        const float *from = old[c];
        for (uint32_t i = 0; i < count; i++) {
            float gain = VibeFadeGainAtFrame(VibeFadeCurveLinear, 0.0f, 1.0f, stage->fadePosition + i, stage->fadeFrames);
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
    BOOL touched = NO;
    float *chunk[kVibeLoudnessCompensationMaxChannels] = {NULL};
    for (uint32_t offset = 0; offset < frames;) {
        uint32_t count = frames - offset < kChunkFrames ? frames - offset : kChunkFrames;
        chunk[0] = channels[0] + offset;
        for (uint32_t c = 1; c < stage->channels; c++) {
            chunk[c] = channels[c] + offset;
        }
        offset += VibeCompensationChunk(stage, chunk, count, &touched);
    }
    stage->resting = !stage->fading && VibeCompensationPasses(stage->current);
    stage->rendered++;
    // A slice the fade into a pass-through ended in still changed samples.
    atomic_store_explicit(&stage->engaged, touched || !stage->resting ? 1 : 0, memory_order_relaxed);
    atomic_store_explicit(&stage->renders, stage->rendered, memory_order_relaxed);
}
VIBE_REALTIME_END
