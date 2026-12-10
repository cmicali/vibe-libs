//
//  AudioBeatGridAnalyzer.mm
//  vibe-libs
//

#import "AudioBeatGridAnalyzer.h"
#import "AudioBPMAnalyzer.h"
#include <vector>
#include <cmath>
#include <algorithm>

// The bands. The high one holds the hats, snares, and the click of a kick,
// whose attacks are sharp enough to time to a millisecond. The low one holds
// the kick's body, which tells a beat from an offbeat but rises too slowly to
// time it.
static const double kHighBandLowHz = 2000.0;
static const double kHighBandHighHz = 8000.0;
static const double kLowBandHz = 150.0;

// The envelopes' step, and the window their energy is averaged over.
static const double kEnvelopeStepsPerSecond = 1000.0;
static const size_t kSmoothingSteps = 4;
// An attack at step m is the rise from the window ending at m - 1 to the one
// ending at m. A sharp onset raises the level most in the step it enters the
// window, so the attack is timed there, at the step's start. Click tracks
// put the onsets 0.2 ms after it.

// The fit. A beat's onset is the strongest attack within a span of the grid's
// beat, as a share of the period. Each round reads the beats within a reach of
// the track's middle, or every beat for a reach of 0.
//
// The tempo analyzer found its phase on the middle of the track, and its
// tempo can be 0.15 BPM off. Carried over six minutes, that is most of a beat.
// So the first round searches near the middle alone, where the phase holds.
// Its tempo is then close enough to carry to the whole track. It searches
// 0.15 of a beat each way, which covers the phase's error, and stops short of
// a sixteenth note: a quarter of a beat let drum grooves lock a quarter off.
// The later rounds search narrower still.
struct VibeFitRound {
    double span;
    double reachSeconds;
};
static const VibeFitRound kFitRounds[] = {{0.15, 20}, {0.1, 60}, {0.1, 0}, {0.1, 0}};
// After the grid moves half a beat, its tempo already holds.
static const VibeFitRound kRefitRounds[] = {{0.1, 0}, {0.1, 0}};
static const double kConfidenceSpan = 0.1;
// The weakest share of beats, which are breaks and quiet passages, is left out.
static const double kFitWeakestShare = 0.4;
// A beat further from the line than this many median misses, plus a floor,
// is dropped, and the line is fitted again.
static const double kFitOutlierMedians = 4.0;
static const double kFitOutlierFloorSeconds = 0.002;
static const int kFitOutlierPasses = 2;
static const size_t kFitMinimumBeats = 8;

// Beat or offbeat. The low band's attack is read from an eighth of a beat
// before each beat to a quarter after it, since a kick's body peaks late. The
// grid moves half a beat only when the other side is this much stronger. At
// 1.0, so that the stronger side always won, the half-beat misses doubled on
// drum grooves and ballroom clips, whose kicks fall off the beat too.
static const double kOffbeatWindowBefore = 0.125;
static const double kOffbeatWindowAfter = 0.25;
static const double kOffbeatMargin = 1.5;

// How near a beat's onset must be for confidence to count it.
static const double kConfidenceToleranceSeconds = 0.005;

// The bar. The first beat whose energy reaches this share of the median
// beat's is where the music comes in, and it is called the bar's first beat.
// It is right on about half of the ballroom corpus's clips and at chance on
// clips cut from the middle of songs, so it is marked a guess.
static const double kEntryShareOfMedian = 0.1;
static const NSInteger kBeatsPerBar = 4;
static const double kGuessedBarConfidence = 0.25;

// A biquad's coefficients, in direct form II transposed.
struct VibeBiquad {
    double b0 = 1, b1 = 0, b2 = 0, a1 = 0, a2 = 0;
};

// Two biquads side by side, one in each lane, in double, since a 150 Hz pole
// at 44.1 kHz sits close to the unit circle. Each lane is the same sum a
// scalar biquad does, and both run in one register.
typedef double VibeLanes __attribute__((ext_vector_type(2)));
struct VibeBiquadPair {
    VibeLanes b0 = 1, b1 = 0, b2 = 0, a1 = 0, a2 = 0;
    VibeLanes z1 = 0, z2 = 0;

    VibeBiquadPair() = default;
    VibeBiquadPair(const VibeBiquad &first, const VibeBiquad &second)
        : b0{first.b0, second.b0}, b1{first.b1, second.b1}, b2{first.b2, second.b2},
          a1{first.a1, second.a1}, a2{first.a2, second.a2} {}

    inline VibeLanes process(VibeLanes x) {
        const VibeLanes y = b0 * x + z1;
        z1 = b1 * x - a1 * y + z2;
        z2 = b2 * x - a2 * y;
        return y;
    }
};

// The cookbook's low-pass and high-pass sections, as in
// audio/Listening/VibeListeningBiquad.h, which this piece may not import. A
// fix to the formulas goes in both. A cutoff past the Nyquist limit is pulled
// under it, so a low sample rate still gets a stable filter.
static VibeBiquad VibeBiquadPass(bool highPass, double hz, double q, double rate) {
    hz = std::min(hz, 0.45 * rate);
    const double w = 2.0 * M_PI * hz / rate;
    const double cosw = std::cos(w), alpha = std::sin(w) / (2.0 * q);
    const double a0 = 1.0 + alpha;
    VibeBiquad f;
    if (highPass) {
        f.b0 = (1.0 + cosw) / 2.0 / a0;
        f.b1 = -(1.0 + cosw) / a0;
    } else {
        f.b0 = (1.0 - cosw) / 2.0 / a0;
        f.b1 = (1.0 - cosw) / a0;
    }
    f.b2 = f.b0;
    f.a1 = -2.0 * cosw / a0;
    f.a2 = (1.0 - alpha) / a0;
    return f;
}

// A line through the beats' onsets: beat k falls at start + k * period.
struct VibeGridLine {
    double start;
    double period;
};

// One beat's onset: its number, its time, and its strength.
struct VibeBeatOnset {
    long k;
    double time;
    double weight;
};

// The attack of a band's energy: the rise of its level in dB from one step
// to the next, weighted by how loud it is against the track's loudest, so a
// rise out of near silence counts for little.
static std::vector<float> VibeAttackEnvelope(const std::vector<float> &energy) {
    const size_t n = energy.size();
    std::vector<double> smoothed(n);
    double sum = 0, loudest = 0;
    for (size_t m = 0; m < n; m++) {
        sum += energy[m];
        if (m >= kSmoothingSteps) {
            sum -= energy[m - kSmoothingSteps];
        }
        smoothed[m] = std::max(0.0, sum) / (double)std::min(m + 1, kSmoothingSteps);
        loudest = std::max(loudest, smoothed[m]);
    }
    std::vector<float> attack(n, 0.0f);
    if (loudest <= 0) {
        return attack;
    }
    const double floor = loudest * 1e-8;
    double previous = 10.0 * std::log10(smoothed[0] + floor);
    for (size_t m = 1; m < n; m++) {
        const double level = 10.0 * std::log10(smoothed[m] + floor);
        const double rise = level - previous;
        previous = level;
        if (rise > 0) {
            attack[m] = (float)(rise * std::sqrt(smoothed[m] / loudest));
        }
    }
    return attack;
}

// The envelope's step at a time, and the time of a step.
static inline double VibeStepOfTime(double seconds) {
    return seconds * kEnvelopeStepsPerSecond;
}
static inline double VibeTimeOfStep(double step) {
    return step / kEnvelopeStepsPerSecond;
}

// The strongest attack within [from, to] seconds, at its time to a fraction
// of a step by a parabola through its neighbors. False when the window is
// off the envelope or holds no attack.
static bool VibeStrongestAttack(const std::vector<float> &env, double from, double to, double *time,
                                double *weight) {
    const long n = (long)env.size();
    long lo = std::max(1L, (long)std::ceil(VibeStepOfTime(from)));
    long hi = std::min(n - 2, (long)std::floor(VibeStepOfTime(to)));
    if (hi < lo) {
        return false;
    }
    long best = lo;
    for (long m = lo + 1; m <= hi; m++) {
        if (env[m] > env[best]) {
            best = m;
        }
    }
    const double y0 = env[best - 1], y1 = env[best], y2 = env[best + 1];
    if (y1 <= 0) {
        return false;
    }
    const double denom = y0 - 2.0 * y1 + y2;
    double offset = denom != 0 ? 0.5 * (y0 - y2) / denom : 0.0;
    offset = std::max(-0.5, std::min(0.5, offset));
    *time = VibeTimeOfStep((double)best + offset);
    *weight = y1;
    return true;
}

// The beats of a line that fall on the envelope, from the first at or after
// 0 to the last before its end.
static long VibeFirstBeat(const VibeGridLine &line) {
    return (long)std::ceil(-line.start / line.period - 1e-9);
}
static double VibeEnvelopeSeconds(const std::vector<float> &env) {
    return VibeTimeOfStep((double)env.size());
}

// Each beat's strongest attack within `span` periods of the line, for the
// beats within `reach` seconds of the track's middle, or all of them for 0.
static std::vector<VibeBeatOnset> VibeOnsetsNearLine(const std::vector<float> &env, const VibeGridLine &line,
                                                     double span, double reach = 0) {
    std::vector<VibeBeatOnset> onsets;
    const double end = VibeEnvelopeSeconds(env);
    const double middle = end / 2;
    for (long k = VibeFirstBeat(line);; k++) {
        const double center = line.start + (double)k * line.period;
        if (center >= end) {
            break;
        }
        if (reach > 0 && std::fabs(center - middle) > reach) {
            continue;
        }
        double time, weight;
        if (VibeStrongestAttack(env, center - span * line.period, center + span * line.period, &time, &weight)) {
            onsets.push_back({k, time, weight});
        }
    }
    return onsets;
}

static double VibeMedian(std::vector<double> values) {
    if (values.empty()) {
        return 0;
    }
    const size_t mid = values.size() / 2;
    std::nth_element(values.begin(), values.begin() + mid, values.end());
    return values[mid];
}

// The weighted least-squares line through the onsets. False when they are
// too few or all on one beat.
static bool VibeWeightedLine(const std::vector<VibeBeatOnset> &onsets, VibeGridLine *line) {
    if (onsets.size() < kFitMinimumBeats) {
        return false;
    }
    double sw = 0, sk = 0, st = 0;
    for (const VibeBeatOnset &o : onsets) {
        sw += o.weight;
        sk += o.weight * (double)o.k;
        st += o.weight * o.time;
    }
    const double meanK = sk / sw, meanT = st / sw;
    double skk = 0, skt = 0;
    for (const VibeBeatOnset &o : onsets) {
        const double dk = (double)o.k - meanK;
        skk += o.weight * dk * dk;
        skt += o.weight * dk * (o.time - meanT);
    }
    if (skk <= 0 || skt <= 0) {
        return false;
    }
    line->period = skt / skk;
    line->start = meanT - line->period * meanK;
    return true;
}

// The fit: from a seed line, each round finds every beat's onset near the
// line, leaves out the weakest, fits a line, and drops the onsets that miss
// it. When a round finds too few onsets, the line stays as it came.
static void VibeFitLine(const std::vector<float> &env, VibeGridLine *line, const VibeFitRound *rounds,
                        size_t roundCount) {
    VibeGridLine fitted = *line;
    for (size_t round = 0; round < roundCount; round++) {
        std::vector<VibeBeatOnset> onsets =
            VibeOnsetsNearLine(env, fitted, rounds[round].span, rounds[round].reachSeconds);
        if (onsets.size() < kFitMinimumBeats) {
            return;
        }
        std::vector<double> weights;
        weights.reserve(onsets.size());
        for (const VibeBeatOnset &o : onsets) {
            weights.push_back(o.weight);
        }
        const size_t cut = (size_t)((double)weights.size() * kFitWeakestShare);
        std::nth_element(weights.begin(), weights.begin() + cut, weights.end());
        const double weakest = weights[cut];
        onsets.erase(std::remove_if(onsets.begin(), onsets.end(),
                                    [weakest](const VibeBeatOnset &o) { return o.weight < weakest; }),
                     onsets.end());
        if (!VibeWeightedLine(onsets, &fitted)) {
            return;
        }
        for (int pass = 0; pass < kFitOutlierPasses; pass++) {
            std::vector<double> misses;
            misses.reserve(onsets.size());
            for (const VibeBeatOnset &o : onsets) {
                misses.push_back(std::fabs(o.time - (fitted.start + (double)o.k * fitted.period)));
            }
            // VibeMedian reorders its own copy, so misses keeps the onsets'
            // order.
            const double limit = kFitOutlierMedians * VibeMedian(misses) + kFitOutlierFloorSeconds;
            std::vector<VibeBeatOnset> kept;
            kept.reserve(onsets.size());
            for (size_t i = 0; i < onsets.size(); i++) {
                if (misses[i] < limit) {
                    kept.push_back(onsets[i]);
                }
            }
            VibeGridLine refitted = fitted;
            if (!VibeWeightedLine(kept, &refitted)) {
                break;
            }
            fitted = refitted;
            onsets.swap(kept);
        }
    }
    *line = fitted;
}

// The low band's attack on a line's beats, offset by a share of the period:
// each beat's strongest attack in its window, summed. Every `stride`th beat
// from `parity` is read, so a half-tempo grid can weigh each pair of beats.
static double VibeLowBandOnBeats(const std::vector<float> &low, const VibeGridLine &line, double offset,
                                 long stride = 1, long parity = 0) {
    const double end = VibeEnvelopeSeconds(low);
    double sum = 0;
    for (long k = VibeFirstBeat(line);; k++) {
        const double center = line.start + ((double)k + offset) * line.period;
        if (center >= end) {
            break;
        }
        if (((k % stride) + stride) % stride != parity) {
            continue;
        }
        double time, weight;
        if (VibeStrongestAttack(low, center - kOffbeatWindowBefore * line.period,
                                center + kOffbeatWindowAfter * line.period, &time, &weight)) {
            sum += weight;
        }
    }
    return sum;
}

// The share of the track's beats, weighted by strength, whose onset is
// within the tolerance of the line.
static double VibeShareOnLine(const std::vector<float> &env, const VibeGridLine &line) {
    double hit = 0, all = 0;
    for (const VibeBeatOnset &o : VibeOnsetsNearLine(env, line, kConfidenceSpan)) {
        all += o.weight;
        if (std::fabs(o.time - (line.start + (double)o.k * line.period)) <= kConfidenceToleranceSeconds) {
            hit += o.weight;
        }
    }
    return all > 0 ? hit / all : 0.0;
}

// The first beat whose energy over the beat, in both bands, reaches a share
// of the median beat's: where the music comes in. Its number on the line.
static long VibeEntryBeat(const std::vector<double> &energy, const VibeGridLine &line) {
    const long first = VibeFirstBeat(line);
    std::vector<double> sums;
    for (long k = first;; k++) {
        const double from = (line.start + (double)k * line.period) * kEnvelopeStepsPerSecond;
        const double to = from + line.period * kEnvelopeStepsPerSecond;
        // energy holds one prefix sum more than there are steps.
        if (to > (double)(energy.size() - 1)) {
            break;
        }
        // A sum over the steps by their prefix sums.
        const size_t lo = (size_t)std::max(0.0, from), hi = (size_t)to;
        sums.push_back(energy[hi] - energy[lo]);
    }
    if (sums.empty()) {
        return first;
    }
    const double threshold = kEntryShareOfMedian * VibeMedian(sums);
    for (size_t i = 0; i < sums.size(); i++) {
        if (sums[i] > 0 && sums[i] >= threshold) {
            return first + (long)i;
        }
    }
    return first;
}

// A line as a grid of one anchor, on its first beat at or after 0. The bar's
// first beat is the line's beat nearest the entry, the time the music comes
// in, so the three grids start their bars together.
static AudioBeatGrid *_Nullable VibeGridOfLine(const VibeGridLine &line, double entryTime, double confidence) {
    const long first = VibeFirstBeat(line);
    const long entry = std::lround((entryTime - line.start) / line.period);
    const NSInteger barBeat = (NSInteger)(((first - entry) % kBeatsPerBar + kBeatsPerBar) % kBeatsPerBar);
    AudioBeatGridAnchor *anchor =
        [[AudioBeatGridAnchor alloc] initWithTime:line.start + (double)first * line.period
                                             beat:0
                                          barBeat:barBeat
                                      beatsPerBar:kBeatsPerBar];
    if (!anchor) {
        return nil;
    }
    return [[AudioBeatGrid alloc] initWithAnchors:@[anchor]
                                       finalTempo:60.0 / line.period
                                       confidence:confidence
                                    barConfidence:kGuessedBarConfidence];
}

// The sample after the last of step m. A step is every sample whose time
// falls in its millisecond, so the steps never drift from the samples.
static inline unsigned long long VibeEndOfStep(unsigned long long step, double sampleRate) {
    return (unsigned long long)std::ceil((double)(step + 1) * sampleRate / kEnvelopeStepsPerSecond);
}

// A sample's value through the filters. A sample that is not finite, or far
// past full scale, counts as silence, so one bad sample can't flood a band's
// energy for the rest of the track. A tiny offset keeps the filters' state
// out of the denormal range in silence.
static const double kLargestSample = 1e3;
static inline double VibeFilterInput(float sample) {
    const double x = (double)sample;
    return (std::fabs(x) <= kLargestSample ? x : 0.0) + 1e-20;
}

@implementation AudioBeatGridAnalyzer {
    AudioBPMAnalyzer *_tempoAnalyzer;
    double _sampleRate;
    BOOL _finished;

    // The high band in the first lane, the low band in the second: the first
    // stage is the high band's high-pass and the low band's first section,
    // the second is the high band's low-pass and the low band's second.
    VibeBiquadPair _stages[2];

    // The current step: its index, the sample that ends it, and its sums,
    // the high band's and the low band's.
    unsigned long long _sampleIndex;
    unsigned long long _stepIndex;
    unsigned long long _stepEnd;
    VibeLanes _sums;
    unsigned _stepSamples;

    // Each step's mean energy in each band: two floats a millisecond, about
    // 29 MB an hour, kept until finish.
    std::vector<float> _highEnergy;
    std::vector<float> _lowEnergy;
}

- (instancetype)initWithSampleRate:(double)sampleRate {
    self = [super init];
    if (self) {
        _tempoAnalyzer = [[AudioBPMAnalyzer alloc] initWithSampleRate:sampleRate];
        // Below a sample a step, a step could hold no sample. Such a rate
        // finds nothing.
        if (sampleRate >= kEnvelopeStepsPerSecond) {
            _sampleRate = sampleRate;
            // The low band is a fourth-order Butterworth low-pass, as two
            // sections.
            _stages[0] = VibeBiquadPair(VibeBiquadPass(true, kHighBandLowHz, M_SQRT1_2, sampleRate),
                                        VibeBiquadPass(false, kLowBandHz, 0.54119610, sampleRate));
            _stages[1] = VibeBiquadPair(VibeBiquadPass(false, kHighBandHighHz, M_SQRT1_2, sampleRate),
                                        VibeBiquadPass(false, kLowBandHz, 1.30656296, sampleRate));
            _stepEnd = VibeEndOfStep(0, sampleRate);
        }
    }
    return self;
}

- (void)appendMonoSamples:(const float *)samples frameCount:(NSUInteger)frameCount {
    if (_sampleRate <= 0 || _finished || frameCount == 0) {
        return;
    }
    [_tempoAnalyzer appendMonoSamples:samples frameCount:frameCount];
    // Each sample runs through the filters on its own, in order, so how the
    // stream is split never reaches a result.
    VibeBiquadPair first = _stages[0], second = _stages[1];
    VibeLanes sums = _sums;
    NSUInteger i = 0;
    while (i < frameCount) {
        // The samples left in this block that fall in the current step.
        const NSUInteger run = (NSUInteger)std::min<unsigned long long>(frameCount - i, _stepEnd - _sampleIndex);
        for (NSUInteger end = i + run; i < end; i++) {
            const VibeLanes y = second.process(first.process(VibeFilterInput(samples[i])));
            sums += y * y;
        }
        _stepSamples += (unsigned)run;
        _sampleIndex += run;
        if (_sampleIndex == _stepEnd) {
            _highEnergy.push_back((float)(sums.x / _stepSamples));
            _lowEnergy.push_back((float)(sums.y / _stepSamples));
            sums = 0;
            _stepSamples = 0;
            _stepIndex++;
            _stepEnd = VibeEndOfStep(_stepIndex, _sampleRate);
        }
    }
    _stages[0] = first;
    _stages[1] = second;
    _sums = sums;
}

- (NSArray<AudioBeatGrid *> *)finish {
    if (_finished) {
        return @[];
    }
    _finished = YES;
    _tempo = [_tempoAnalyzer finish];
    const double seed = _tempoAnalyzer.firstBeatTime;
    if (_tempo <= 0 || seed < 0) {
        return @[];
    }
    const std::vector<float> high = VibeAttackEnvelope(_highEnergy);
    const std::vector<float> low = VibeAttackEnvelope(_lowEnergy);
    // Both bands' energy, as prefix sums, for where the music comes in.
    std::vector<double> energy(_highEnergy.size() + 1, 0.0);
    for (size_t m = 0; m < _highEnergy.size(); m++) {
        energy[m + 1] = energy[m] + (double)_highEnergy[m] + (double)_lowEnergy[m];
    }
    _highEnergy = {};
    _lowEnergy = {};

    VibeGridLine line = {seed, 60.0 / (double)_tempo};
    VibeFitLine(high, &line, kFitRounds, sizeof(kFitRounds) / sizeof(kFitRounds[0]));

    // Beat or offbeat: a line through a steady hat fits as well as one through
    // the kick, so the low band decides, by a clear margin only.
    const double onBeats = VibeLowBandOnBeats(low, line, 0.0);
    const double offBeats = VibeLowBandOnBeats(low, line, 0.5);
    if (offBeats > kOffbeatMargin * onBeats) {
        line.start += 0.5 * line.period;
        VibeFitLine(high, &line, kRefitRounds, sizeof(kRefitRounds) / sizeof(kRefitRounds[0]));
    }
    const double beatSide = std::max(onBeats, offBeats);
    const double sideShare = beatSide > 0 ? beatSide / (onBeats + offBeats) : 0.5;
    const double confidence = std::min(1.0, std::max(0.0, VibeShareOnLine(high, line) * sideShare));

    // Half tempo keeps every other beat: the even ones, which fall on the
    // line's start, or the odd ones, whichever have the stronger low band.
    VibeGridLine half = {line.start, 2.0 * line.period};
    if (VibeLowBandOnBeats(low, line, 0.0, 2, 1) > VibeLowBandOnBeats(low, line, 0.0, 2, 0)) {
        half.start += line.period;
    }
    const VibeGridLine twice = {line.start, 0.5 * line.period};
    const double entryTime = line.start + (double)VibeEntryBeat(energy, line) * line.period;

    NSMutableArray<AudioBeatGrid *> *grids = [NSMutableArray arrayWithCapacity:3];
    for (const VibeGridLine &grid : {line, half, twice}) {
        AudioBeatGrid *made = VibeGridOfLine(grid, entryTime, confidence);
        if (!made) {
            return @[];
        }
        [grids addObject:made];
    }
    return grids;
}

@end
