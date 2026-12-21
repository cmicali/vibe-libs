//
//  VibeListeningStage.m
//  vibe-libs
//

#import "VibeListeningStage.h"
#import "VibeListeningBiquad.h"
#import "FadeMath.h"
#import "VibeMacros.h"
#include <math.h>
#include <stdatomic.h>

enum { kChunkFrames = 512 };  // the scratch's length
static const double kDenormalFloor = 1e-25;
// A band whose gain moved this far or less keeps its state. Measured on gain
// steps of peaks and shelves with a tone on the band: up to 3 dB a kept state
// stays within 2.4 dB over the louder settled level. Past that, a band starts
// at rest and warms up, and stays within 1.6 dB.
static const double kCarriedGainStepDB = 3.0;
// The other carry limits: the tuning by a tenth, or by half the bandwidth
// when that is less, and the Q by a tenth of the larger Q.
static const double kCarriedTuningShare = 0.1, kCarriedWidthShare = 0.5, kCarriedQShare = 0.1;
// The longest warm-up. At 150 ms a 55 Hz tone through random edits stays at
// its input's peak at 192 kHz. At 100 ms it rises 0.1 dB, and at 50 ms 3.2 dB.
static const double kWarmUpCapMilliseconds = 150.0;
// A move the render walks through its in-between curves. Each step goes half
// the carry limits, so its gain moves kStepGainDB at most. With a tone at a
// shelf's corner, a 12 dB step then dips at most 2.7 dB under the quieter
// level, where one crossfade dipped 24.8 dB, because the two curves' phases
// nearly cancel. Whole carry limits per step dipped 7.3 dB.
static const double kStepShare = 0.5;
static const double kStepGainDB = 1.5;  // kStepShare of kCarriedGainStepDB
// A step lasts 1.5 times the moving bands' settling time, and at least 2 ms.
// At 1 time, a step rose 1.7 dB over the louder level, where one crossfade
// rose 1.2 dB.
static const double kStepPace = 1.5;
static const uint64_t kStepFadeMilliseconds = 2;
// Walked only when every band from the first moving one on settles within
// 15 ms. A slower band's steps pile up their transients: a 60 Hz Q 10 bell
// walked at 10 ms a step rose 7.9 dB. At 10 ms the 1 kHz shelves at Q 10
// dipped 5.8 dB again.
static const double kStepSettleMilliseconds = 15.0;
static const uint32_t kMaxSteps = 24;

#pragma mark - Crossfeed

// bs2b's levels: the cut frequency and the feed, how far the crossed signal
// sits under the direct one at low frequencies.
typedef struct {
    double cutHz, feedDB;
} VibeCrossfeedLevel;

static const VibeCrossfeedLevel kCrossfeedLevels[] = {
    [VibeCrossfeedLight] = {700, 4.5},
    [VibeCrossfeedMedium] = {700, 6.0},
    [VibeCrossfeedStrong] = {650, 9.5},
};

typedef struct {
    double loA0, loB1;          // the crossed channel's low-pass
    double hiA0, hiA1, hiB1;    // the direct channel's high boost
    double gain;                // undoes the low-frequency boost the sum makes
    double lo[2], hi[2], in[2]; // each channel's last low-pass, high boost, and input
} VibeCrossfeedFilter;

// bs2b's published method (Boris Mikhaylov, MIT).
static VibeCrossfeedFilter VibeCrossfeedFilterMake(VibeCrossfeed crossfeed, double sampleRate) {
    VibeCrossfeedLevel level = kCrossfeedLevels[crossfeed];
    double loDB = level.feedDB * -5.0 / 6.0 - 3.0;
    double hiDB = level.feedDB / 6.0 - 3.0;
    double loGain = pow(10.0, loDB / 20.0);
    double hiGain = 1.0 - pow(10.0, hiDB / 20.0);
    double hiCutHz = level.cutHz * pow(2.0, (loDB - 20.0 * log10(hiGain)) / 12.0);
    VibeCrossfeedFilter f = {0};
    double x = exp(-2.0 * M_PI * level.cutHz / sampleRate);
    f.loB1 = x;
    f.loA0 = loGain * (1.0 - x);
    x = exp(-2.0 * M_PI * hiCutHz / sampleRate);
    f.hiB1 = x;
    f.hiA0 = 1.0 - hiGain * (1.0 - x);
    f.hiA1 = -x;
    f.gain = 1.0 / (1.0 - hiGain + loGain);
    return f;
}

#pragma mark - The program

// A band as the program plays it. The tuning is the prewarped frequency, so a
// treble edit near Nyquist is judged by the same fraction of a filter's
// bandwidth as a bass edit.
typedef struct {
    NSUInteger slot;
    VibeEQBandType type;
    double tuning, gainDB, q;
    uint32_t settleFrames;  // from rest, capped
} VibeListeningBand;

typedef struct VibeListeningProgram VibeListeningProgram;
// One settings' filters at the stage's rate and channels, built on the queue.
// The render owns it once it takes it, and hands it back on the retired list.
struct VibeListeningProgram {
    VibeListeningProgram *next;  // on the retired list
    VibeEQOptions options;
    BOOL neutral;
    BOOL step;                   // one of the stage's two step programs, never retired
    // The channel tools act on the first two channels, with two or more.
    BOOL swap, mono, crossfeed, balance;
    double preamp;               // linear
    float balanceLeft, balanceRight;
    VibeCrossfeedFilter crossfeedFilter;
    uint32_t bandCount;
    VibeListeningBand bands[kVibeEQMaxFilters];
    VibeListeningBiquad filters[kVibeEQMaxFilters];
    double state[];              // channels × bandCount × 2, transposed direct form II
};

// TRAP: Clang drops a memset(0) after calloc, and turns malloc and memset into
// calloc. A volatile write per page makes the queue take the page faults, not
// the audio thread.
static void VibeListeningTouch(void *memory, size_t size) {
    volatile char *bytes = memory;
    for (size_t i = 0; i < size; i += 4096) {
        bytes[i] = 0;
    }
}

// A zeroed program with state for `bands` bands, touched on the queue.
static VibeListeningProgram *VibeListeningProgramAllocate(uint32_t channels, uint32_t bands) {
    size_t size = sizeof(VibeListeningProgram) + (size_t)channels * bands * 2 * sizeof(double);
    VibeListeningProgram *program = calloc(1, size);
    if (program) {
        VibeListeningTouch(program, size);
    }
    return program;
}

// The prewarped frequency, held under 0.48 of the rate as the biquads hold
// it, and back.
static inline double VibeListeningTuning(double hz, double sampleRate) CA_REALTIME_API {
    return tan(M_PI * fmin(hz / sampleRate, 0.48));
}

static inline double VibeListeningTunedHz(double tuning, double sampleRate) CA_REALTIME_API {
    return atan(tuning) * sampleRate / M_PI;
}

// How long a band takes to settle from rest: three time constants of its
// slowest pole, held under the cap. Complex poles have the radius sqrt(a2).
// A low Q gives two real poles, and the larger one is the slower. A radius of
// 0 gives log(0) = -inf, so 0 frames.
static uint32_t VibeListeningSettleFrames(VibeListeningBiquad f, double sampleRate) CA_REALTIME_API {
    double cap = kWarmUpCapMilliseconds * 0.001 * sampleRate;
    double spread = f.a1 * f.a1 - 4.0 * f.a2;
    double radius = spread < 0 ? sqrt(f.a2) : (fabs(f.a1) + sqrt(spread)) * 0.5;
    double frames = radius < 1 ? -3.0 / log(radius) : cap;
    return (uint32_t)ceil(fmin(frames, cap));
}

static VibeListeningProgram *VibeListeningProgramCreate(VibeListeningSettings *settings, uint32_t channels,
                                                        double sampleRate) {
    VibeListeningBiquad filters[kVibeEQMaxFilters];
    VibeListeningBand bands[kVibeEQMaxFilters];
    uint32_t bandCount = 0;
    double preampDB = 0;
    if (settings.eqEnabled) {
        preampDB = [settings effectivePreampDBAtRate:sampleRate];
        NSUInteger nextSlot = 0;
        for (VibeEQBand *band in settings.bands) {
            // Changing the slope must not renumber later bands' filter histories.
            NSUInteger slot = nextSlot;
            nextSlot += kVibeEQMaxSections;
            if (band.neutral) continue;
            NSUInteger count = VibeEQSectionCount(band);
            double tuning = VibeListeningTuning(band.frequency, sampleRate);
            for (NSUInteger i = 0; i < count && bandCount < kVibeEQMaxFilters; i++) {
                double q = VibeEQSectionQ(band, i, count);
                VibeListeningBiquad filter =
                    VibeEQFilter(band.type, band.frequency, band.gainDB, q, sampleRate, settings.eqOptions);
                bands[bandCount] = (VibeListeningBand){slot + i, band.type, tuning, band.gainDB, q,
                                                       VibeListeningSettleFrames(filter, sampleRate)};
                filters[bandCount++] = filter;
            }
        }
    }
    VibeListeningProgram *program = VibeListeningProgramAllocate(channels, bandCount);
    if (!program) {
        return NULL;
    }
    BOOL stereo = channels >= 2;
    program->options = settings.eqEnabled ? settings.eqOptions : 0;
    program->bandCount = bandCount;
    memcpy(program->filters, filters, bandCount * sizeof(VibeListeningBiquad));
    memcpy(program->bands, bands, bandCount * sizeof(VibeListeningBand));
    program->preamp = pow(10.0, preampDB / 20.0);
    program->swap = stereo && settings.swapChannels;
    program->mono = stereo && settings.mono;
    program->crossfeed = stereo && settings.crossfeed != VibeCrossfeedOff;
    if (program->crossfeed) {
        program->crossfeedFilter = VibeCrossfeedFilterMake(settings.crossfeed, sampleRate);
    }
    program->balance = stereo && settings.balance != 0;
    program->balanceLeft = (float)fmin(1.0, 1.0 - settings.balance);
    program->balanceRight = (float)fmin(1.0, 1.0 + settings.balance);
    program->neutral = !program->swap && !program->mono && !program->crossfeed && !program->balance &&
                       program->preamp == 1.0 && bandCount == 0 && !(program->options & VibeEQPeakLimiter);
    return program;
}

// A step program has room for every band, and the render fills it.
static VibeListeningProgram *VibeListeningStepCreate(uint32_t channels) {
    VibeListeningProgram *program = VibeListeningProgramAllocate(channels, kVibeEQMaxFilters);
    if (program) {
        program->step = YES;
    }
    return program;
}

static void VibeListeningProgramFreeList(VibeListeningProgram *program) {
    while (program) {
        VibeListeningProgram *next = program->next;
        free(program);
        program = next;
    }
}

#pragma mark - The layout

enum { kTaps = 16, kPhases = 4, kMeterTaps = 48, kWindows = 100 };
typedef float VibeMeterPhases __attribute__((ext_vector_type(4)));

typedef struct {
    double energy[2];
    float sample[2], truePeak[2], reduction;
    uint32_t count;
} VibeMeterWindow;

typedef struct {
    VibeMeterWindow history[kWindows];
    uint32_t index;
    float recent[2][kMeterTaps - 1];
} VibeOutputMeter;

typedef struct {
    VibeListeningBand from, to;
} VibeListeningMove;

typedef double VibeEQPair __attribute__((ext_vector_type(2)));

struct VibeListeningStage {
    // Allocate and touch the scratch space before the first render.
    VibeEQPair work[kChunkFrames];
    VibeListeningMove moves[kVibeEQMaxFilters];
    float kernel[kPhases - 1][kTaps];
    float *delay;
    uint32_t length, position, filled;
    float gain, blockGain, previousGain, attack, release, blend;
    VibeOutputMeter output;
    VibeMeterPhases interpolator[kMeterTaps];
    uint32_t windowFrames;
    _Atomic uint32_t revision;
    _Atomic float samples[2], rms[2], truePeak[2], reduction;
    _Atomic bool delayed;
    // Odd sessions collect readings. A pause can span both switches without
    // a single render, so a Boolean alone cannot distinguish old peaks.
    _Atomic uint32_t meterSession, publishedSession;
    uint32_t channels;
    double sampleRate;
    uint32_t fadeFrames;

    // The queue publishes the newest program here, and the render takes it.
    _Atomic(VibeListeningProgram *) pending;
    // The render pushes the programs it has left, and the queue frees them.
    _Atomic(VibeListeningProgram *) retired;

    // The render's own. current plays; previous, while fading, is faded from.
    // NULL plays the input as it is. While warming up, previous alone is heard.
    // target is the newest program, while the render walks to it in steps,
    // which it fills into the two step programs in turn. walking is set from a
    // walk's first step through its last, so each fades over stepFrames.
    // hurried is set while edits come faster than the changes play, as in a
    // drag: a newer program cut a walk short, or waited for a fade. Then the
    // render takes each new program at once, as a walk would fall behind.
    // Measured on drags with an edit every 10 ms, walking lagged up to 132 ms
    // behind, against 48 ms. It clears once the render is idle or at rest.
    VibeListeningProgram *current, *previous, *target;
    VibeListeningProgram *steps[2];
    BOOL fading, resting, walking, hurried;
    uint32_t warmUpFrames, fadePosition, fadeLength, stepFrames;
    uint32_t stepFadeFrames, stepSettleFrames;  // a step's shortest fade, and its slowest band
    float *scratch[kVibeListeningMaxChannels];  // kChunkFrames each
    float *storage;
    uint64_t rendered, frames, clips, lastClipFrame;

    _Atomic int32_t engaged;
    _Atomic uint64_t reportFrames;
    _Atomic uint64_t reportClips;
    _Atomic uint64_t reportLastClipFrame;  // a clip's frame + 1; 0 for none
    _Atomic uint64_t renders;
};

#pragma mark - The queue

VibeListeningStage *VibeListeningStageCreate(uint32_t channels, double sampleRate) {
    if (channels < 1 || channels > kVibeListeningMaxChannels || !(sampleRate >= kVibeListeningMinRate)) {
        return NULL;
    }
    VibeListeningStage *stage = calloc(1, sizeof(VibeListeningStage));
    if (!stage) {
        return NULL;
    }
    VibeListeningTouch(stage, sizeof(*stage));
    stage->length = (uint32_t)fmin(8192, round(sampleRate * 0.005));
    stage->gain = stage->blockGain = stage->previousGain = 1;
    stage->release = (float)(1 - exp(-1 / (sampleRate * 0.08)));
    stage->windowFrames = (uint32_t)fmin(UINT32_MAX, round(sampleRate * 0.01));
    atomic_init(&stage->revision, 0);
    for (int c = 0; c < 2; c++) {
        atomic_init(&stage->samples[c], 0);
        atomic_init(&stage->rms[c], 0);
        atomic_init(&stage->truePeak[c], 0);
    }
    // Reconstruct three fractional samples independently of the limiter.
    // Normalize each Blackman-windowed sinc phase for unity DC gain.
    for (int phase = 0; phase < 3; phase++) {
        double total = 0;
        for (int j = 0; j < kMeterTaps; j++) {
            double x = M_PI * (j - (kMeterTaps / 2 - 1) - 0.25 * (phase + 1));
            double a = 2 * x / (double)kMeterTaps;
            double tap = sin(x) / x * (0.42 + 0.5 * cos(a) + 0.08 * cos(2 * a));
            stage->interpolator[j][phase] = (float)tap;
            total += tap;
        }
        for (int j = 0; j < kMeterTaps; j++) stage->interpolator[j][phase] /= total;
    }
    atomic_init(&stage->reduction, 0);
    atomic_init(&stage->delayed, false);
    atomic_init(&stage->meterSession, 1);
    atomic_init(&stage->publishedSession, 0);
    // Windowed sinc interpolation at the three fractional sample times.
    for (int phase = 1; phase < kPhases; phase++) {
        double total = 0;
        float *row = stage->kernel[phase - 1];
        for (int j = 0; j < kTaps; j++) {
            double x = M_PI * (j - (kTaps / 2 - 1) - (double)phase / (double)kPhases);
            row[j] = (float)(sin(x) / x * (0.5 + 0.5 * cos(x * 2 / (double)kTaps)));
            total += row[j];
        }
        for (int j = 0; j < kTaps; j++) row[j] /= total;
    }
    size_t storageSize = (size_t)channels * (kChunkFrames + stage->length) * sizeof(float);
    stage->storage = calloc(1, storageSize);
    if (!stage->storage) {
        free(stage);
        return NULL;
    }
    VibeListeningTouch(stage->storage, storageSize);
    stage->delay = stage->storage + channels * kChunkFrames;
    for (uint32_t c = 0; c < channels; c++) {
        stage->scratch[c] = stage->storage + (size_t)c * kChunkFrames;
    }
    for (int s = 0; s < 2; s++) {
        stage->steps[s] = VibeListeningStepCreate(channels);
        if (!stage->steps[s]) {
            VibeListeningStageFree(stage);
            return NULL;
        }
    }
    stage->channels = channels;
    stage->sampleRate = sampleRate;
    stage->fadeFrames = VibeFadeFramesForMilliseconds(kFadeDurationMilliseconds, sampleRate);
    stage->stepFadeFrames = VibeFadeFramesForMilliseconds(kStepFadeMilliseconds, sampleRate);
    stage->stepSettleFrames = (uint32_t)(kStepSettleMilliseconds * 0.001 * sampleRate);
    stage->resting = YES;
    atomic_init(&stage->pending, NULL);
    atomic_init(&stage->retired, NULL);
    atomic_init(&stage->engaged, 0);
    atomic_init(&stage->reportFrames, 0);
    atomic_init(&stage->reportClips, 0);
    atomic_init(&stage->reportLastClipFrame, 0);
    atomic_init(&stage->renders, 0);
    return stage;
}

void VibeListeningStageFree(VibeListeningStage *stage) {
    if (!stage) {
        return;
    }
    VibeListeningProgramFreeList(atomic_exchange(&stage->pending, NULL));
    VibeListeningProgramFreeList(atomic_exchange(&stage->retired, NULL));
    VibeListeningProgram *held[] = {stage->current, stage->previous, stage->target};
    for (int p = 0; p < 3; p++) {
        if (held[p] && !held[p]->step) {
            free(held[p]);
        }
    }
    free(stage->steps[0]);
    free(stage->steps[1]);
    free(stage->storage);
    free(stage);
}

BOOL VibeListeningStageSetSettings(VibeListeningStage *stage, VibeListeningSettings *settings) {
    // The render pushed these after its last read of them.
    VibeListeningProgramFreeList(atomic_exchange_explicit(&stage->retired, NULL, memory_order_acquire));
    VibeListeningProgram *program = VibeListeningProgramCreate(settings, stage->channels, stage->sampleRate);
    if (!program) {
        return NO;
    }
    // A program the render never took is still the queue's.
    free(atomic_exchange_explicit(&stage->pending, program, memory_order_acq_rel));
    return YES;
}

uint32_t VibeListeningStageChannels(const VibeListeningStage *stage) CA_REALTIME_API {
    return stage->channels;
}

double VibeListeningStageSampleRate(const VibeListeningStage *stage) {
    return stage->sampleRate;
}

BOOL VibeListeningStageEngaged(const VibeListeningStage *stage) {
    return atomic_load_explicit(&stage->engaged, memory_order_relaxed) != 0;
}

void VibeListeningStageSetMeterEnabled(VibeListeningStage *stage, BOOL enabled) {
    uint32_t session = atomic_load(&stage->meterSession);
    while ((session & 1) != (uint32_t)!!enabled) {
        if (atomic_compare_exchange_weak(&stage->meterSession, &session, session + 1)) break;
    }
}

VibeOutputLevels VibeListeningStageLevels(const VibeListeningStage *stage) {
    // The audio thread never waits. Retry if it published during the read.
    VibeOutputLevels levels = {0};
    uint32_t session = atomic_load(&stage->meterSession);
    if (!(session & 1) || session != atomic_load(&stage->publishedSession)) return levels;
    for (;;) {
        uint32_t revision = atomic_load(&stage->revision);
        if (revision & 1) continue;
        for (int c = 0; c < 2; c++) {
            levels.sample[c] = atomic_load(&stage->samples[c]);
            levels.rms[c] = atomic_load(&stage->rms[c]);
            levels.truePeak[c] = atomic_load(&stage->truePeak[c]);
        }
        levels.gainReductionDB = atomic_load(&stage->reduction);
        if (atomic_load(&stage->revision) == revision) break;
    }
    levels.peak = fmaxf(levels.sample[0], levels.sample[1]);
    return levels;
}

double VibeListeningStageLatency(const VibeListeningStage *stage) {
    return atomic_load(&stage->delayed) ? stage->length / stage->sampleRate : 0;
}

uint64_t VibeListeningStageClips(const VibeListeningStage *stage) {
    return atomic_load_explicit(&stage->reportClips, memory_order_relaxed);
}

BOOL VibeListeningStageClipping(const VibeListeningStage *stage) {
    uint64_t last = atomic_load_explicit(&stage->reportLastClipFrame, memory_order_relaxed);
    uint64_t frames = atomic_load_explicit(&stage->reportFrames, memory_order_relaxed);
    return VibeListeningStageEngaged(stage) && last != 0 && frames - (last - 1) <= (uint64_t)stage->sampleRate;
}

uint64_t VibeListeningStageRenders(const VibeListeningStage *stage) {
    return atomic_load_explicit(&stage->renders, memory_order_relaxed);
}

#pragma mark - The audio thread

VIBE_REALTIME_CHECKED_BEGIN

static void VibeListeningSwapAndMono(float *left, float *right, BOOL swap, BOOL mono, uint32_t frames)
    CA_REALTIME_API {
    if (mono) {
        for (uint32_t i = 0; i < frames; i++) {
            left[i] = right[i] = (left[i] + right[i]) * 0.5f;
        }
    }
    else if (swap) {
        for (uint32_t i = 0; i < frames; i++) {
            float l = left[i];
            left[i] = right[i];
            right[i] = l;
        }
    }
}

static inline double VibeListeningFlushDenormal(double value) CA_REALTIME_API {
    return fabs(value) < kDenormalFloor ? 0 : value;
}

// Every sample is ±0. No early exit, so the compiler makes it vector code;
// this piece does not link Accelerate.
static BOOL VibeListeningIsSilent(const float *samples, uint32_t frames) CA_REALTIME_API {
    uint32_t bits = 0;
    for (uint32_t i = 0; i < frames; i++) {
        uint32_t word;
        memcpy(&word, samples + i, sizeof(word));
        bits |= word & 0x7FFFFFFFu;
    }
    return bits == 0;
}

static BOOL VibeListeningHasNoHistory(const double *state, size_t count) CA_REALTIME_API {
    for (size_t i = 0; i < count; i++) {
        if (state[i] != 0) return NO;
    }
    return YES;
}

// A pair of channels shares coefficients. Each lane keeps its own
// double-precision history and stays in double between sections. A silent
// pair past the front one, with no history, stays silent, so it is skipped:
// a stereo song on a 5.1 bus leaves two pairs so. A stereo bus checks nothing.
static void VibeListeningEQ(VibeListeningProgram *program, VibeEQPair *work,
                            float *const *buffers, uint32_t channels, uint32_t frames) CA_REALTIME_API {
    size_t stride = 2 * program->bandCount;
    for (uint32_t c = 0; c < channels; c += 2) {
        BOOL paired = c + 1 < channels;
        float *left = buffers[c], *right = paired ? buffers[c + 1] : left;
        double *l = program->state + c * stride, *r = paired ? l + stride : l;
        if (c >= 2 && VibeListeningIsSilent(left, frames) && VibeListeningIsSilent(right, frames)
                && VibeListeningHasNoHistory(l, (paired ? 2 : 1) * stride)) {
            continue;
        }
        for (uint32_t i = 0; i < frames; i++) {
            work[i] = (VibeEQPair){left[i], right[i]} * program->preamp;
        }
        for (uint32_t b = 0; b < program->bandCount; b++) {
            VibeListeningBiquad f = program->filters[b];
            VibeEQPair s0 = {l[2 * b], r[2 * b]}, s1 = {l[2 * b + 1], r[2 * b + 1]};
            for (uint32_t i = 0; i < frames; i++) {
                VibeEQPair x = work[i];
                VibeEQPair y = f.b0 * x + s0;
                s0 = f.b1 * x - f.a1 * y + s1;
                s1 = f.b2 * x - f.a2 * y;
                work[i] = y;
            }
            l[2 * b] = VibeListeningFlushDenormal(s0.x);
            l[2 * b + 1] = VibeListeningFlushDenormal(s1.x);
            if (paired) {
                r[2 * b] = VibeListeningFlushDenormal(s0.y);
                r[2 * b + 1] = VibeListeningFlushDenormal(s1.y);
            }
        }
        for (uint32_t i = 0; i < frames; i++) {
            left[i] = (float)work[i].x;
            if (paired) right[i] = (float)work[i].y;
        }
    }
}

static void VibeListeningCrossfeed(VibeCrossfeedFilter *filter, float *left, float *right, uint32_t frames)
    CA_REALTIME_API {
    VibeCrossfeedFilter f = *filter;
    for (uint32_t i = 0; i < frames; i++) {
        double l = left[i], r = right[i];
        f.lo[0] = f.loA0 * l + f.loB1 * f.lo[0];
        f.lo[1] = f.loA0 * r + f.loB1 * f.lo[1];
        f.hi[0] = f.hiA0 * l + f.hiA1 * f.in[0] + f.hiB1 * f.hi[0];
        f.hi[1] = f.hiA0 * r + f.hiA1 * f.in[1] + f.hiB1 * f.hi[1];
        f.in[0] = l;
        f.in[1] = r;
        left[i] = (float)((f.hi[0] + f.lo[1]) * f.gain);
        right[i] = (float)((f.hi[1] + f.lo[0]) * f.gain);
    }
    for (int c = 0; c < 2; c++) {
        f.lo[c] = fabs(f.lo[c]) < kDenormalFloor ? 0 : f.lo[c];
        f.hi[c] = fabs(f.hi[c]) < kDenormalFloor ? 0 : f.hi[c];
    }
    *filter = f;
}

static void VibeListeningProgramRun(VibeListeningStage *stage, VibeListeningProgram *program, float *const *buffers,
                                    uint32_t frames) CA_REALTIME_API {
    uint32_t channels = stage->channels;
    if (!program || program->neutral || channels == 0) {
        return;
    }
    float *left = buffers[0], *right = channels >= 2 ? buffers[1] : buffers[0];
    VibeListeningSwapAndMono(left, right, program->swap, program->mono, frames);
    if (program->bandCount > 0 || program->preamp != 1.0) {
        VibeListeningEQ(program, stage->work, buffers, channels, frames);
    }
    if (program->crossfeed) {
        VibeListeningCrossfeed(&program->crossfeedFilter, left, right, frames);
    }
    if (program->balance) {
        float gainLeft = program->balanceLeft, gainRight = program->balanceRight;
        for (uint32_t i = 0; i < frames; i++) {
            left[i] *= gainLeft;
            right[i] *= gainRight;
        }
    }
}

// How far a band's tuning may move and keep its state, as a share of the
// smaller tuning: a tenth, or half the bandwidth at the larger Q.
static inline double VibeListeningTuningLimit(double q) CA_REALTIME_API {
    return fmin(kCarriedTuningShare, kCarriedWidthShare / q);
}

static BOOL VibeListeningBandKeepsState(VibeListeningBand old, VibeListeningBand next) CA_REALTIME_API {
    double q = fmax(old.q, next.q);
    return old.type == next.type &&
           fabs(next.tuning - old.tuning) <= fmin(old.tuning, next.tuning) * VibeListeningTuningLimit(q) &&
           fabs(old.gainDB - next.gainDB) <= kCarriedGainStepDB && fabs(old.q - next.q) <= kCarriedQShare * q;
}

// A peak or shelf has a gain. A pass filter has none, so it is never flat.
static BOOL VibeListeningBandHasGain(VibeListeningBand band) CA_REALTIME_API {
    return band.type != VibeEQBandTypeLowPass && band.type != VibeEQBandTypeHighPass;
}

// A peak or shelf at 0 dB passes its input and holds no state, so a band that
// appears or goes away within a walk's gain step is a small move too.
static BOOL VibeListeningBandNearFlat(VibeListeningBand band) CA_REALTIME_API {
    return VibeListeningBandHasGain(band) && fabs(band.gainDB) <= kStepGainDB + 1e-9;
}

// A channel's carried state: the mean of its own and the other's as mono
// starts, else the other's, which is its own unless the channels cross.
static inline double VibeListeningCarried(double own, double other, BOOL toMono) CA_REALTIME_API {
    return toMono ? (own + other) * 0.5 : other;
}

// The new program starts from the old one's filter state for each band that
// keeps its slot and type and moved only a little, so a small edit's crossfade
// joins two near-equal signals. A band that moved far, or a new one, starts at
// rest, because its old state describes another resonance. A peak or shelf
// that comes or goes near 0 dB is a small move, as a walk's last step is. The
// bands after a band at rest, or after a removed band, keep their state, but
// their input changed, so they settle too. Returns how many frames the new
// program needs to settle before it is heard: the slowest of those bands'
// settling times, or 0 when no band changed far.
static uint32_t VibeListeningProgramInherit(VibeListeningProgram *to, const VibeListeningProgram *from,
                                            uint32_t channels) CA_REALTIME_API {
    if (!from) {
        return 0;
    }
    // The preamp runs before the bands and the crossfeed, so their state
    // scales with it.
    double stateGain = to->preamp / from->preamp;
    // A filter's state follows its input. Mono's input is the mean of the two
    // channels, so its state is the mean of theirs. A swap takes the other
    // channel's. Leaving mono, each channel starts from the mono state.
    BOOL toMono = to->mono && !from->mono, swapped = !to->mono && !from->mono && to->swap != from->swap;
    BOOL crossed = toMono || swapped;  // the first two channels take each other's state
    uint32_t o = 0, warmUp = 0;
    BOOL changed = NO;  // a band before this one was removed or starts at rest
    for (uint32_t b = 0; b < to->bandCount; b++) {
        while (o < from->bandCount && from->bands[o].slot < to->bands[b].slot) {
            changed = changed || !VibeListeningBandNearFlat(from->bands[o]);
            o++;
        }
        // The old band in the same slot, if there is one.
        const VibeListeningBand *old =
            o < from->bandCount && from->bands[o].slot == to->bands[b].slot ? &from->bands[o++] : NULL;
        BOOL kept = old ? VibeListeningBandKeepsState(*old, to->bands[b]) : VibeListeningBandNearFlat(to->bands[b]);
        changed = changed || !kept;
        if (changed) {
            warmUp = MAX(warmUp, to->bands[b].settleFrames);
        }
        if (!kept || !old) {
            continue;
        }
        size_t oldIndex = (size_t)(old - from->bands);
        for (uint32_t c = 0; c < channels; c++) {
            uint32_t other = c < 2 && crossed ? 1 - c : c;
            const double *ownState = from->state + ((size_t)c * from->bandCount + oldIndex) * 2;
            const double *otherState = from->state + ((size_t)other * from->bandCount + oldIndex) * 2;
            double *target = to->state + ((size_t)c * to->bandCount + b) * 2;
            for (int s = 0; s < 2; s++) {
                target[s] = VibeListeningCarried(ownState[s], otherState[s], toMono) * stateGain;
            }
        }
    }
    if (to->crossfeed && from->crossfeed) {
        const VibeCrossfeedFilter *old = &from->crossfeedFilter;
        VibeCrossfeedFilter *next = &to->crossfeedFilter;
        for (int c = 0; c < 2; c++) {
            int other = crossed ? 1 - c : c;
            next->lo[c] = VibeListeningCarried(old->lo[c], old->lo[other], toMono) * stateGain;
            next->hi[c] = VibeListeningCarried(old->hi[c], old->hi[other], toMono) * stateGain;
            next->in[c] = VibeListeningCarried(old->in[c], old->in[other], toMono) * stateGain;
        }
    }
    return warmUp;
}

static BOOL VibeListeningSameTools(const VibeListeningProgram *a, const VibeListeningProgram *b) CA_REALTIME_API {
    return a->swap == b->swap && a->mono == b->mono && a->crossfeed == b->crossfeed &&
           a->crossfeedFilter.loA0 == b->crossfeedFilter.loA0 && a->crossfeedFilter.hiA0 == b->crossfeedFilter.hiA0 &&
           a->balance == b->balance && a->balanceLeft == b->balanceLeft && a->balanceRight == b->balanceRight;
}

// How many even steps keep each one within kStepShare of the carry limits,
// with the frequency and Q moved on a log scale.
static uint32_t VibeListeningStepsFor(VibeListeningBand a, VibeListeningBand b) CA_REALTIME_API {
    double q = fmax(a.q, b.q);
    double gain = fabs(b.gainDB - a.gainDB) / kStepGainDB;
    double tuning = fabs(log(b.tuning / a.tuning)) / log1p(kStepShare * VibeListeningTuningLimit(q));
    double width = fabs(log(b.q / a.q)) / -log1p(-kStepShare * kCarriedQShare);
    return (uint32_t)ceil(fmax(gain, fmax(tuning, width)) - 1e-9);
}

// `a` moved `share` of the way to `z` on a log scale.
static inline double VibeListeningLogStep(double a, double z, double share) CA_REALTIME_API {
    return a * pow(z / a, share);
}

// Fills `step` with the first of the even steps from `from` to `to`, and
// returns how many frames it fades over. Returns 0 when `to` should be taken
// at once: the move fits in one step, the channel tools changed, a band
// changed type, a pass filter came or went, a band from the first moving one
// on settles slower than the stage's step limit, or the move needs more than
// kMaxSteps. A move inside the carry limits but past one step is walked too:
// a 3 dB step on a 1 kHz Q 3 shelf with a tone at its corner dipped 0.3 dB
// walked, and 1.2 dB carried in one fade. A peak or shelf at one end only moves from or to 0 dB. The
// preamp moves the step's share in dB, and doesn't count toward the steps,
// since it only scales the level. The coefficients come from libm alone, at
// most a few calls per filter section, once a step.
static uint32_t VibeListeningPlanStep(VibeListeningStage *stage, VibeListeningProgram *step,
                                      const VibeListeningProgram *from,
                                      const VibeListeningProgram *to) CA_REALTIME_API {
    if (!from || from->options != to->options || !VibeListeningSameTools(from, to)) {
        return 0;
    }
    VibeListeningMove *moves = stage->moves;
    uint32_t count = 0, steps = 0, f = 0, t = 0, settle = 0;
    while (f < from->bandCount || t < to->bandCount) {
        NSUInteger fromSlot = f < from->bandCount ? from->bands[f].slot : NSUIntegerMax;
        NSUInteger toSlot = t < to->bandCount ? to->bands[t].slot : NSUIntegerMax;
        VibeListeningMove move;
        if (fromSlot == toSlot) {
            move = (VibeListeningMove){from->bands[f++], to->bands[t++]};
        }
        else if (fromSlot < toSlot) {
            move.from = move.to = from->bands[f++];
            move.to.gainDB = 0;
        }
        else {
            move.from = move.to = to->bands[t++];
            move.from.gainDB = 0;
        }
        // Guard the scratch array as we merge both sets of slots.
        if (count == kVibeEQMaxFilters || move.from.type != move.to.type ||
            (fromSlot != toSlot && !VibeListeningBandHasGain(move.from))) {
            return 0;
        }
        uint32_t need = VibeListeningStepsFor(move.from, move.to);
        // A band after a moving one sees its input move, so it must keep up too.
        if (need > 0 || steps > 0) {
            settle = MAX(settle, MAX(move.from.settleFrames, move.to.settleFrames));
        }
        steps = MAX(steps, need);
        moves[count++] = move;
    }
    if (steps < 2 || steps > kMaxSteps || settle > stage->stepSettleFrames) {
        return 0;
    }
    double share = 1.0 / steps, sampleRate = stage->sampleRate;
    for (uint32_t b = 0; b < count; b++) {
        VibeListeningBand a = moves[b].from, z = moves[b].to, band = z;
        band.tuning = VibeListeningLogStep(a.tuning, z.tuning, share);
        band.gainDB = a.gainDB + (z.gainDB - a.gainDB) * share;
        band.q = VibeListeningLogStep(a.q, z.q, share);
        double hz = VibeListeningTunedHz(band.tuning, sampleRate);
        step->filters[b] = VibeEQFilter(band.type, hz, band.gainDB, band.q, sampleRate, to->options);
        band.settleFrames = VibeListeningSettleFrames(step->filters[b], sampleRate);
        step->bands[b] = band;
    }
    step->options = to->options;
    step->bandCount = count;
    step->preamp = VibeListeningLogStep(from->preamp, to->preamp, share);
    // The crossfeed's state comes from Inherit when it is on, as the
    // channel tools are the same at both ends.
    step->swap = to->swap;
    step->mono = to->mono;
    step->crossfeed = to->crossfeed;
    step->crossfeedFilter = to->crossfeedFilter;
    step->balance = to->balance;
    step->balanceLeft = to->balanceLeft;
    step->balanceRight = to->balanceRight;
    for (size_t i = 0; i < (size_t)stage->channels * count * 2; i++) {
        step->state[i] = 0;
    }
    return MAX(stage->stepFadeFrames, (uint32_t)(settle * kStepPace));
}

static void VibeListeningRetire(VibeListeningStage *stage, VibeListeningProgram *program) CA_REALTIME_API {
    if (!program || program->step) {
        return;
    }
    VibeListeningProgram *head = atomic_load_explicit(&stage->retired, memory_order_relaxed);
    do {
        program->next = head;
    } while (!atomic_compare_exchange_weak_explicit(&stage->retired, &head, program, memory_order_release,
                                                    memory_order_relaxed));
}

// Renders the first frames of a chunk and returns how many. A warm-up's end
// splits a chunk, so the fade starts on the frame after it. So does a step's
// end, so the next step starts on the frame after it.
static uint32_t VibeListeningChunk(VibeListeningStage *stage, float *const *buffers, uint32_t frames, BOOL *changed) CA_REALTIME_API {
    uint32_t channels = stage->channels;
    if (!stage->fading) {
        VibeListeningProgram *next = atomic_exchange_explicit(&stage->pending, NULL, memory_order_acquire);
        if (next) {
            // A newer program ends a walk to an older one, which was never heard.
            stage->hurried = stage->hurried || stage->target != NULL;
            VibeListeningRetire(stage, stage->target);
            stage->target = next;
            stage->walking = NO;
            // With no effect on either side, even a fade between identical
            // buffers would write the samples and could change signed zero.
            if (next->neutral && (!stage->current || stage->current->neutral)) {
                VibeListeningRetire(stage, stage->current);
                stage->current = next;
                stage->target = NULL;
                return frames;
            }
        }
        if (stage->target) {
            // The step program the render isn't playing.
            VibeListeningProgram *step = stage->steps[stage->steps[0] == stage->current ? 1 : 0];
            uint32_t stepFrames =
                stage->hurried ? 0 : VibeListeningPlanStep(stage, step, stage->current, stage->target);
            VibeListeningProgram *heard = stepFrames > 0 ? step : stage->target;
            if (stepFrames > 0) {
                stage->stepFrames = stepFrames;
                stage->walking = YES;
            }
            else {
                stage->target = NULL;
            }
            stage->warmUpFrames = VibeListeningProgramInherit(heard, stage->current, channels);
            // A walk's last step, into its target, fades as its others do.
            BOOL stepFade = stage->walking && stage->warmUpFrames == 0;
            stage->fadeLength = stepFade ? stage->stepFrames : stage->fadeFrames;
            stage->walking = stepFrames > 0;
            stage->previous = stage->current;
            stage->current = heard;
            stage->fading = YES;
            stage->fadePosition = 0;
        }
        else {
            stage->hurried = NO;
        }
    }
    if (stage->fading) {
        // While warming, the new program runs unheard on the copy and the old
        // one is heard. Then the old one runs on the copy and fades out.
        BOOL warming = stage->warmUpFrames > 0;
        *changed |= (stage->previous && !stage->previous->neutral) || (!warming && stage->current && !stage->current->neutral);
        if (warming) {
            frames = MIN(frames, stage->warmUpFrames);
        }
        else if (stage->target) {
            frames = MIN(frames, stage->fadeLength - stage->fadePosition);
        }
        for (uint32_t c = 0; c < channels; c++) {
            for (uint32_t i = 0; i < frames; i++) {
                stage->scratch[c][i] = buffers[c][i];
            }
        }
        VibeListeningProgramRun(stage, warming ? stage->current : stage->previous, stage->scratch, frames);
        VibeListeningProgramRun(stage, warming ? stage->previous : stage->current, buffers, frames);
        if (warming) {
            stage->warmUpFrames -= frames;
        }
        else {
            for (uint32_t i = 0; i < frames; i++) {
                float t = VibeFadeGainAtFrame(VibeFadeCurveLinear, 0.0f, 1.0f, stage->fadePosition + i,
                                              stage->fadeLength);
                for (uint32_t c = 0; c < channels; c++) {
                    float old = stage->scratch[c][i];
                    buffers[c][i] = old + (buffers[c][i] - old) * t;
                }
            }
            stage->fadePosition += frames;
            if (stage->fadePosition >= stage->fadeLength) {
                stage->fading = NO;
                stage->hurried =
                    stage->hurried || atomic_load_explicit(&stage->pending, memory_order_relaxed) != NULL;
                VibeListeningRetire(stage, stage->previous);
                stage->previous = NULL;
            }
        }
    }
    else {
        *changed |= stage->current && !stage->current->neutral;
        VibeListeningProgramRun(stage, stage->current, buffers, frames);
    }
    return frames;
}

BOOL VibeListeningStageRender(VibeListeningStage *stage, float *const *channels, uint32_t frames) CA_REALTIME_API {
    if (stage->resting && !atomic_load_explicit(&stage->pending, memory_order_relaxed)) {
        return NO;
    }
    BOOL changed = NO;
    float *chunk[kVibeListeningMaxChannels] = {NULL};
    for (uint32_t offset = 0; offset < frames;) {
        uint32_t count = frames - offset < kChunkFrames ? frames - offset : kChunkFrames;
        // Make both sides of the first pair explicit for the analyzer.
        // A mono stage reads the first channel for both sides.
        chunk[0] = channels[0] + offset;
        chunk[1] = stage->channels >= 2 ? channels[1] + offset : chunk[0];
        for (uint32_t c = 2; c < stage->channels; c++) {
            chunk[c] = channels[c] + offset;
        }
        offset += VibeListeningChunk(stage, chunk, count, &changed);
    }
    stage->resting = !stage->fading && !stage->target && (!stage->current || stage->current->neutral);
    // A resting stage skips its chunks, so it clears this here.
    stage->hurried = stage->hurried && !stage->resting;
    stage->rendered++;
    atomic_store_explicit(&stage->engaged, stage->resting ? 0 : 1, memory_order_relaxed);
    atomic_store_explicit(&stage->renders, stage->rendered, memory_order_relaxed);
    return changed;
}

// Read the last 16 samples ending at pos. A common gain keeps the stereo image steady.
static float VibeIntersamplePeak(const VibeListeningStage *s, const float *line, uint32_t pos) CA_REALTIME_API {
    float sum[kPhases - 1] = {0};
    for (int j = 0; j < kTaps; j++) {
        for (int k = 0; k < kPhases - 1; k++) sum[k] += s->kernel[k][j] * line[pos];
        pos = pos ? pos - 1 : s->length - 1;
    }
    return fmaxf(fabsf(sum[0]), fmaxf(fabsf(sum[1]), fabsf(sum[2])));
}

static float VibeLimitFrame(VibeListeningStage *s, float *const *buffers, uint32_t i, BOOL on) CA_REALTIME_API {
    const float ceiling = 0.89125094f; // -1 dBTP
    float peak = 0, delayed[kVibeListeningMaxChannels];
    for (uint32_t c = 0; c < s->channels; c++) {
        float *line = s->delay + c * s->length;
        delayed[c] = line[s->position];
        line[s->position] = buffers[c][i];
        peak = fmaxf(peak, fabsf(buffers[c][i]));
        if (s->filled >= kTaps) peak = fmaxf(peak, VibeIntersamplePeak(s, line, s->position));
    }
    // Keep the minimum from this delay block and the preceding one.
    // A repeated peak must hold the gain even when the last attack ended.
    float wanted = peak > ceiling ? ceiling / peak : 1;
    s->blockGain = fminf(s->blockGain, wanted);
    float target = fminf(s->blockGain, s->previousGain);
    if (target < s->gain) {
        s->attack = fmaxf(s->attack, (s->gain - target) / (s->length - kTaps));
        s->gain = fmaxf(target, s->gain - s->attack);
        if (s->gain == target) s->attack = 0;
    } else {
        s->attack = 0;
        s->gain = fminf(target, s->gain + (1 - s->gain) * s->release);
        if (target == 1 && s->gain > 0.9998f) s->gain = 1;
    }
    if (++s->position == s->length) {
        s->position = 0;
        s->previousGain = s->blockGain;
        s->blockGain = 1;
    }
    if (s->filled < s->length) s->filled++;
    else s->blend = fmaxf(0, fminf(1, s->blend + (on ? 1.f : -1.f) / s->fadeFrames));
    for (uint32_t c = 0; c < s->channels; c++) {
        float dry = buffers[c][i];
        buffers[c][i] = (1 - s->blend) * dry * (on ? wanted : 1) + s->blend * delayed[c] * s->gain;
    }
    return (1 - s->blend) * (on ? wanted : 1) + s->blend * s->gain;
}

// Carry the FIR history across renders and 10 ms windows. Sanitize only the
// meter's copy. The samples going to the device remain untouched.
static void VibeMeterChannel(VibeListeningStage *s, VibeMeterWindow *w, uint32_t c,
                             const float *samples, uint32_t count) CA_REALTIME_API {
    float block[kMeterTaps - 1 + kChunkFrames];
    float *history = s->output.recent[c];
    memcpy(block, history, sizeof(s->output.recent[c]));
    for (uint32_t i = 0; i < count; i++) {
        float x = isfinite(samples[i]) ? samples[i] : 0;
        block[kMeterTaps - 1 + i] = x;
        w->energy[c] += (double)x * x;
        w->sample[c] = fmaxf(w->sample[c], fabsf(x));
    }
    memcpy(history, block + count, sizeof(s->output.recent[c]));

    // Evaluate eight successive frames together. Each lane adds the taps
    // in the original order, including when the render ends mid-window.
    enum { width = 8 };
    typedef float Samples __attribute__((ext_vector_type(width)));
    Samples maximum = 0;
    uint32_t i = 0;
    for (; i + width <= count; i += width) {
        Samples sum[3] = {0};
        for (int j = 0; j < kMeterTaps; j++) {
            Samples x;
            memcpy(&x, block + i + j, sizeof(x));
            for (int p = 0; p < 3; p++) sum[p] += x * s->interpolator[j][p];
        }
        for (int p = 0; p < 3; p++) {
            maximum = __builtin_elementwise_max(maximum, __builtin_elementwise_abs(sum[p]));
        }
    }
    float peak = __builtin_reduce_max(maximum);
    for (; i < count; i++) {
        VibeMeterPhases sum = 0;
        for (int j = 0; j < kMeterTaps; j++) sum += block[i + j] * s->interpolator[j];
        peak = fmaxf(peak, __builtin_reduce_max(__builtin_elementwise_abs(sum)));
    }
    w->truePeak[c] = fmaxf(fmaxf(w->sample[c], w->truePeak[c]), peak);
}

// Keep maxima across UI polls. Use complete 10 ms windows for RMS so a
// changing render size cannot change the integration time.
static void VibePublishOutput(VibeListeningStage *s, uint32_t session) CA_REALTIME_API {
    const VibeOutputMeter *m = &s->output;
    VibeMeterWindow result = {0};
    unsigned skip = m->history[m->index].count < s->windowFrames ? 1 : 0;
    for (unsigned n = 0; n < kWindows; n++) {
        const VibeMeterWindow *w = &m->history[(m->index + kWindows - n) % kWindows];
        if (n < 6) result.reduction = fmaxf(result.reduction, w->reduction);
        BOOL integrate = n >= skip && n < 30 + skip;
        if (integrate) result.count += w->count;
        for (int c = 0; c < 2; c++) {
            if (n < 6) result.sample[c] = fmaxf(result.sample[c], w->sample[c]);
            if (integrate) result.energy[c] += w->energy[c];
            result.truePeak[c] = fmaxf(result.truePeak[c], w->truePeak[c]);
        }
    }
    float reduction = result.reduction > 0 ? -20 * log10f(fmaxf(1e-12f, 1 - result.reduction)) : 0;
    atomic_fetch_add(&s->revision, 1);
    for (int c = 0; c < 2; c++) {
        int side = s->channels == 1 ? 0 : c;
        atomic_store(&s->samples[c], result.sample[side]);
        atomic_store(&s->truePeak[c], result.truePeak[side]);
        atomic_store(&s->rms[c], result.count ? (float)sqrt(result.energy[side] / result.count) : 0);
    }
    atomic_store(&s->reduction, reduction);
    atomic_store(&s->publishedSession, session);
    atomic_fetch_add(&s->revision, 1);
}

BOOL VibeListeningStageOutput(VibeListeningStage *s, float *const *channels, uint32_t frames) CA_REALTIME_API {
    BOOL on = s->current && (s->current->options & VibeEQPeakLimiter);
    BOOL process = on || s->blend > 0;
    uint32_t session = atomic_load(&s->meterSession);
    BOOL meter = session & 1;
    if (meter && session != atomic_load(&s->publishedSession)) {
        s->output = (VibeOutputMeter){0};
    }
    if (s->resting && !process && !meter) {
        if (s->lastClipFrame) {
            s->lastClipFrame = 0;
            atomic_store(&s->reportLastClipFrame, 0);
        }
        return NO;
    }
    for (uint32_t start = 0; start < frames; ) {
        uint32_t count = frames - start;
        VibeMeterWindow *window = NULL;
        if (meter) {
            VibeOutputMeter *m = &s->output;
            window = &m->history[m->index];
            if (window->count == s->windowFrames) {
                m->index = (m->index + 1) % kWindows;
                window = &m->history[m->index];
                *window = (VibeMeterWindow){0};
            }
            count = MIN(count, MIN(kChunkFrames, s->windowFrames - window->count));
        }
        for (uint32_t i = start; i < start + count; i++) {
            if (on || s->blend > 0) {
                float gain = VibeLimitFrame(s, channels, i, on);
                if (window) window->reduction = fmaxf(window->reduction, 1 - gain);
            }
            for (uint32_t c = 0; c < s->channels; c++) {
                if (fabsf(channels[c][i]) > 1) {
                    s->clips++;
                    s->lastClipFrame = s->frames + i + 1;
                }
            }
        }
        if (window) {
            window->count += count;
            for (uint32_t c = 0; c < MIN(2u, s->channels); c++) {
                VibeMeterChannel(s, window, c, channels[c] + start, count);
            }
        }
        start += count;
    }
    if (!on && s->blend == 0 && s->filled) {
        s->filled = s->position = 0;
        s->gain = s->blockGain = s->previousGain = 1;
        s->attack = 0;
    }
    s->frames += frames;
    if (meter) VibePublishOutput(s, session);
    atomic_store(&s->delayed, s->blend > 0);
    atomic_store(&s->reportClips, s->clips);
    atomic_store(&s->reportLastClipFrame, s->lastClipFrame);
    atomic_store(&s->reportFrames, s->frames);
    return process;
}

VIBE_REALTIME_END
