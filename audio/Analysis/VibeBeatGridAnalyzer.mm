//
//  VibeBeatGridAnalyzer.mm
//  vibe-libs
//

#import "VibeBeatGridAnalyzer.h"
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
    long openingBeats = 0;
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

// The bar. Each of the four places a bar could start scores a weighted sum
// of four cues, and the best place wins. The weights were fitted as a softmax
// over the four places, on half of three corpora with marked bars, and
// scored on the other half. This piece's AGENTS.md says how.
//
// The first cue is where the music comes in: the first beat whose energy
// reaches a share of the median beat's. A beat up to a tenth of a beat
// before 0 counts, since the grid's attack can sit a few ms before a track's
// first sample.
static const double kEntryShareOfMedian = 0.1;
static const double kEntryBeatsBefore0 = 0.1;
static const double kBarEntryWeight = 0.9094;
// The other three are means over the track's beats at each place of the bar,
// each as a share of their mean over the four places, less 1. Each table is
// weighted by place: the bar's first beat, its second, third, and fourth.
// The low band's attack: the kick is strongest on the first beat and weakest
// on the second.
static const double kBarLowAttackWeights[4] = {2.0038, -1.6280, 0.0395, -0.4153};
// The high band's attack: weakest on the first and third beats, strongest on
// the fourth, where a snare or a fill leads into the bar.
static const double kBarHighAttackWeights[4] = {-0.3039, 0.0220, -0.4152, 0.6971};
// How much both bands' levels change from the beat before: a new part
// starts on the bar's first beat.
static const double kBarChangeWeights[4] = {0.5049, -0.4810, 0.0456, -0.0694};
static const NSInteger kBeatsPerBar = 4;
// barConfidence is a logistic over the margin between the best place's
// score and the second's, fitted on the same half, so that a confidence of
// 0.8 is right about four times in five.
static const double kBarConfidenceSlope = 1.1282;
static const double kBarConfidenceOffset = -0.4983;
// A bar of three beats can't be told apart by a grid of four. When a
// three-beat cycle explains the low band's attacks this much better than a
// four-beat one, as a share of their spread, the bar is marked a guess. One
// four-beat bar in a hundred crosses it on the corpora, and half the waltzes.
static const double kTripleLimit = 0.0762;
// A bar marked a guess, and a track too short to weigh one.
static const double kGuessedBarConfidence = 0.25;
static const size_t kBarMinimumBeats = 8;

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
// opening beats or those within `reach` seconds of the track's middle.
// With both limits zero, search the whole track.
static std::vector<VibeBeatOnset> VibeOnsetsNearLine(const std::vector<float> &env, const VibeGridLine &line,
                                                     double span, double reach = 0, long openingBeats = 0) {
    std::vector<VibeBeatOnset> onsets;
    const double end = VibeEnvelopeSeconds(env);
    const double middle = end / 2;
    for (long k = VibeFirstBeat(line);; k++) {
        const double center = line.start + (double)k * line.period;
        if (center >= end || (openingBeats && k >= openingBeats)) {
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
            VibeOnsetsNearLine(env, fitted, rounds[round].span, rounds[round].reachSeconds,
                                rounds[round].openingBeats);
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

static inline long VibeModulo(long k, long m) {
    return ((k % m) + m) % m;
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
        if (VibeModulo(k, stride) != parity) {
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

// The mean of a value at each place of a cycle of `length` beats, where the
// first value is beat `firstBeat`'s.
static std::vector<double> VibePlaceMeans(const std::vector<double> &values, long firstBeat, long length) {
    std::vector<double> sum((size_t)length, 0.0), count((size_t)length, 0.0);
    for (size_t i = 0; i < values.size(); i++) {
        const size_t place = (size_t)VibeModulo(firstBeat + (long)i, length);
        sum[place] += values[i];
        count[place] += 1;
    }
    for (size_t p = 0; p < sum.size(); p++) {
        sum[p] = count[p] > 0 ? sum[p] / count[p] : 0.0;
    }
    return sum;
}

// Each place's mean as a share of the places' mean, less 1. All 0 when the
// mean is not above 0.
static std::vector<double> VibeShares(std::vector<double> means) {
    double mean = 0;
    for (double m : means) {
        mean += m / (double)means.size();
    }
    for (double &m : means) {
        m = mean > 0 ? m / mean - 1.0 : 0.0;
    }
    return means;
}

// The standard deviation of the values.
static double VibeSpread(const std::vector<double> &values) {
    double mean = 0, square = 0;
    for (double x : values) {
        mean += x / (double)values.size();
        square += x * x / (double)values.size();
    }
    return std::sqrt(std::max(0.0, square - mean * mean));
}

// How much of a value's spread over the beats a cycle of `length` beats
// explains: the spread of its means at each place of the cycle, over its own.
// Values that barely vary, such as a track with nothing in the low band,
// have no cycle, so rounding can't make one.
static double VibeCycleShare(const std::vector<double> &values, long firstBeat, long length) {
    const double spread = VibeSpread(values);
    return spread > 1e-6 ? VibeSpread(VibePlaceMeans(values, firstBeat, length)) / spread : 0.0;
}

// The high and low bands' energy summed over each whole beat on the
// envelopes, from beat `first`.
static void VibeBeatSums(const std::vector<float> &highEnergy, const std::vector<float> &lowEnergy,
                         const VibeGridLine &line, long first, std::vector<double> *highSums,
                         std::vector<double> *lowSums) {
    const double steps = (double)highEnergy.size();
    for (long k = first;; k++) {
        const double from = (line.start + (double)k * line.period) * kEnvelopeStepsPerSecond;
        const double to = from + line.period * kEnvelopeStepsPerSecond;
        if (to > steps) {
            break;
        }
        double h = 0, l = 0;
        for (size_t m = (size_t)std::max(0.0, from), end = (size_t)to; m < end; m++) {
            h += highEnergy[m];
            l += lowEnergy[m];
        }
        highSums->push_back(h);
        lowSums->push_back(l);
    }
}

struct VibeBar {
    long place;
    double confidence;
};

// Where the line's bars start: the place, from 0 to 3, of the line's beats
// that are each bar's first, with how sure that is. Each beat is read from
// a tenth of a beat before 0 to the last that ends on the envelopes.
static VibeBar VibeBarPlace(const std::vector<float> &high, const std::vector<float> &low,
                            const std::vector<float> &highEnergy, const std::vector<float> &lowEnergy,
                            const VibeGridLine &line) {
    const long first = (long)std::ceil((-kEntryBeatsBefore0 * line.period - line.start) / line.period - 1e-9);
    std::vector<double> highSums, lowSums;
    VibeBeatSums(highEnergy, lowEnergy, line, first, &highSums, &lowSums);
    const size_t beats = highSums.size();
    if (beats < kBarMinimumBeats) {
        return {VibeModulo(first, kBeatsPerBar), kGuessedBarConfidence};
    }

    // Where the music comes in.
    std::vector<double> both(beats);
    for (size_t i = 0; i < beats; i++) {
        both[i] = highSums[i] + lowSums[i];
    }
    const double threshold = kEntryShareOfMedian * VibeMedian(both);
    long entry = first;
    for (size_t i = 0; i < beats; i++) {
        if (both[i] > 0 && both[i] >= threshold) {
            entry = first + (long)i;
            break;
        }
    }

    // The attacks on each beat, and the change in both bands' levels from
    // the beat before.
    auto attackAt = [](const std::vector<float> &env, double from, double to) {
        double time, weight;
        return VibeStrongestAttack(env, from, to, &time, &weight) ? weight : 0.0;
    };
    std::vector<double> lowAttacks(beats), highAttacks(beats), changes;
    for (size_t i = 0; i < beats; i++) {
        const double at = line.start + (double)(first + (long)i) * line.period;
        lowAttacks[i] = attackAt(low, at - kOffbeatWindowBefore * line.period, at + kOffbeatWindowAfter * line.period);
        highAttacks[i] = attackAt(high, at - kConfidenceSpan * line.period, at + kConfidenceSpan * line.period);
        if (i > 0) {
            changes.push_back(std::hypot(std::log10(highSums[i] + 1e-12) - std::log10(highSums[i - 1] + 1e-12),
                                         std::log10(lowSums[i] + 1e-12) - std::log10(lowSums[i - 1] + 1e-12)));
        }
    }

    const std::vector<double> lows = VibeShares(VibePlaceMeans(lowAttacks, first, kBeatsPerBar));
    const std::vector<double> highs = VibeShares(VibePlaceMeans(highAttacks, first, kBeatsPerBar));
    const std::vector<double> moves = VibeShares(VibePlaceMeans(changes, first + 1, kBeatsPerBar));
    long best = 0;
    double bestScore = -INFINITY, second = -INFINITY;
    for (long p = 0; p < kBeatsPerBar; p++) {
        double score = p == VibeModulo(entry, kBeatsPerBar) ? kBarEntryWeight : 0.0;
        for (long j = 0; j < kBeatsPerBar; j++) {
            const size_t place = (size_t)((p + j) % kBeatsPerBar);
            score += kBarLowAttackWeights[j] * lows[place] + kBarHighAttackWeights[j] * highs[place] +
                     kBarChangeWeights[j] * moves[place];
        }
        if (score > bestScore) {
            second = bestScore;
            bestScore = score;
            best = p;
        } else {
            second = std::max(second, score);
        }
    }
    double confidence =
        1.0 / (1.0 + std::exp(-(kBarConfidenceSlope * (bestScore - second) + kBarConfidenceOffset)));

    // A three-beat bar the grid can't hold, read from the low band's attacks.
    std::vector<double> logLows(beats);
    for (size_t i = 0; i < beats; i++) {
        logLows[i] = std::log(lowAttacks[i] + 1e-3);
    }
    if (VibeCycleShare(logLows, first, 3) - VibeCycleShare(logLows, first, 4) > kTripleLimit) {
        confidence = std::min(confidence, kGuessedBarConfidence);
    }
    return {best, confidence};
}

static double VibeMeanEnergy(const std::vector<float> &energy) {
    double sum = 0;
    for (float value : energy) {
        sum += value;
    }
    return energy.empty() ? 0 : sum / energy.size();
}

// A bass entrance can fall outside the fit's search window. Use it only
// after silence, when the high band misses the attack and the bass holds.
static bool VibeBassEntry(const std::vector<float> &high, const std::vector<float> &low, double *time) {
    const size_t window = 50; // ms
    if (low.size() < 2 * window) {
        return false;
    }
    const double bass = VibeMeanEnergy(low), treble = VibeMeanEnergy(high);
    if (bass <= 0 || treble <= 0) {
        return false;
    }

    // Both bands start at least 20 dB below their track means.
    size_t start = 0;
    while (start < low.size() && low[start] < bass * 0.01 && high[start] < treble * 0.01) {
        start++;
    }
    if (start < window || start + window > low.size()) {
        return false;
    }
    double lowSum = 0, highSum = 0;
    size_t entry = start + window;
    for (size_t i = start; i < start + window; i++) {
        lowSum += low[i];
        highSum += high[i];
        if (low[i] >= bass && i < entry) {
            entry = i;
        }
    }
    if (entry == start + window || lowSum < window * bass || highSum > window * treble * 0.01) {
        return false;
    }
    *time = VibeTimeOfStep(entry);
    return true;
}

// A steady offbeat can fit as well as the beat. Compare the levels of
// adjacent bars at every sixteenth note. Give the two bands equal weight.
static const long kSixteenthsPerBar = 4 * kBeatsPerBar;
// Shorter arrangements also have strong changes, but in tests their
// opening more often disagreed with the marked bars.
static const size_t kSectionMinimumBars = 192;
static const double kSectionMinimumShare = 0.25;
// On the development tracks, 81 of 83 corrections put a majority of
// the marked downbeats first in the bar. Round down to a tenth.
static const double kSectionBarConfidence = 0.9;

// A pickup need not fall on the downbeat. For a strong fit, also
// compare one beat, two bars, and four bars on each side of a change.
static const size_t kConsensusMinimumBars = 128;
static const double kConsensusMinimumConfidence = 0.4;

static std::vector<double> VibeSectionLevels(const std::vector<float> &energy, double mean, double first, double step) {
    // Prefix sums of log energy let each pair of windows take three reads.
    // The offset keeps levels below a tenth of the mean near zero.
    std::vector<double> levels = {0};
    size_t from = (size_t)std::lround(first);
    for (long i = 1;; i++) {
        const size_t to = (size_t)std::lround(first + i * step);
        if (to > energy.size()) {
            break;
        }
        double sum = 0;
        for (size_t j = from; j < to; j++) {
            sum += energy[j];
        }
        levels.push_back(levels.back() + std::log1p(10 * sum / (step * mean)));
        from = to;
    }

    return levels;
}

static void VibeSectionChanges(const std::vector<double> &levels, size_t span, double *scores) {
    const size_t bar = kSixteenthsPerBar;
    double change[bar] = {}, total = 0;
    for (size_t i = span; i + span < levels.size(); i++) {
        const double difference = levels[i + span] - 2 * levels[i] + levels[i - span];
        // Emphasize section changes over small variations between bars.
        const double square = difference * difference;
        change[i % bar] += square * square;
        total += square * square;
    }
    if (total > 0) {
        for (size_t i = 0; i < bar; i++) {
            scores[i] += change[i] / total;
        }
    }
}

// A tie gives no evidence to move a grid.
static long VibeSectionPlace(const std::vector<double> &high, const std::vector<double> &low, size_t span) {
    double scores[kSixteenthsPerBar] = {};
    VibeSectionChanges(high, span, scores);
    VibeSectionChanges(low, span, scores);
    const double *best = std::max_element(scores, scores + kSixteenthsPerBar);
    return std::count(scores, scores + kSixteenthsPerBar, *best) == 1 ? best - scores : -1;
}

static size_t VibeEnergyEntry(const std::vector<float> &high, const std::vector<float> &low,
                              double treble, double bass, double fraction) {
    size_t start = 0;
    while (start < low.size() && low[start] < bass * fraction && high[start] < treble * fraction) {
        start++;
    }
    return start;
}

// A fit at three beats for two or four for three can put the opening
// in place yet miss the pulse. Keep the old grid if the slower pulse
// explains both more high attacks and more low attack weight per beat.
static bool VibeSlowerPulseFitsBetter(const std::vector<float> &high, const std::vector<float> &low,
                                     const VibeGridLine &line, double share, double onBeats) {
    for (double ratio : {3.0 / 2, 4.0 / 3}) {
        const VibeGridLine slower = {line.start, line.period * ratio};
        if (VibeShareOnLine(high, slower) > share && ratio * VibeLowBandOnBeats(low, slower, 0.0) > onBeats) {
            return true;
        }
    }
    return false;
}

static VibeGridLine VibeFitFromAttack(const std::vector<float> &attacks, double entry, double period) {
    const VibeFitRound rounds[] = {{0.1, 0, 32}, {0.08, 0, 64}, {0.08, 0, 128}, {0.08, 0, 256},
                                   {0.08, 0}, {0.08, 0}};
    VibeGridLine trial = {entry, period};
    VibeFitLine(attacks, &trial, rounds, sizeof(rounds) / sizeof(rounds[0]));
    return trial;
}

// A small error in the period can accumulate to a whole beat or more.
// Start a second fit at the opening and double its reach each round
// before testing it against all the attacks in the track.
static bool VibeOpeningFit(const std::vector<float> &high, const std::vector<float> &low,
                           const std::vector<float> &attacks, double period, VibeGridLine *line) {
    if (VibeEnvelopeSeconds(high) < kConsensusMinimumBars * kBeatsPerBar * line->period) {
        return false;
    }
    const double bass = VibeMeanEnergy(low), treble = VibeMeanEnergy(high);
    if (bass <= 0 || treble <= 0) {
        return false;
    }
    const size_t start = VibeEnergyEntry(high, low, treble, bass, 0.001);
    const double entry = VibeTimeOfStep(start);
    const double miss = std::fabs(std::remainder(entry - line->start, line->period));
    if (entry >= period || miss <= kFitRounds[0].span * line->period) {
        return false;
    }

    // Reject noise or a fade before the first clear attack.
    const size_t end = std::min(high.size(), start + (size_t)VibeStepOfTime(kConfidenceSpan * period));
    size_t rise = start;
    while (rise < end && high[rise] < treble * 0.1 && low[rise] < bass * 0.1) {
        rise++;
    }
    if (rise == end) {
        return false;
    }

    const VibeGridLine trial = VibeFitFromAttack(attacks, entry, period);
    if (trial.start < 0 || std::fabs(trial.start - entry) > kConfidenceSpan * trial.period ||
        std::fabs(trial.period - period) > 0.01 * period) {
        return false;
    }
    *line = trial;
    return true;
}

static void VibeSectionVotes(const std::vector<float> &high, const std::vector<float> &low,
                             double treble, double bass, double first, double step, int *votes) {
    const auto upper = VibeSectionLevels(high, treble, VibeStepOfTime(first), step);
    const auto lower = VibeSectionLevels(low, bass, VibeStepOfTime(first), step);
    for (long span : {kSixteenthsPerBar / 4, kSixteenthsPerBar, 2 * kSixteenthsPerBar, 4 * kSixteenthsPerBar}) {
        const long place = VibeSectionPlace(upper, lower, span);
        if (place >= 0) {
            votes[place]++;
        }
    }
}

// A sharp hat can mark every offbeat more clearly than the kick marks
// the beat. Compare the body of the kick as well as its attack.
static double VibeKickEnergy(const std::vector<float> &low, double first, double period) {
    double total = 0;
    for (long i = 0;; i++) {
        const double at = first + i * period;
        const size_t end = (size_t)std::lround(at + period / 4);
        if (end > low.size()) {
            break;
        }
        for (size_t j = (size_t)std::lround(at); j < end; j++) {
            total += low[j];
        }
    }
    return total;
}

static bool VibeKickPhase(const std::vector<float> &high, const std::vector<float> &low,
                          const VibeGridLine &line, double *barTime) {
    const double period = VibeStepOfTime(line.period);
    if (low.size() < kConsensusMinimumBars * kBeatsPerBar * period) {
        return false;
    }
    const double first = VibeStepOfTime(line.start + VibeFirstBeat(line) * line.period);
    if (VibeKickEnergy(low, first + period / 2, period) <= kOffbeatMargin * VibeKickEnergy(low, first, period)) {
        return false;
    }
    const double bass = VibeMeanEnergy(low), treble = VibeMeanEnergy(high);
    if (bass <= 0 || treble <= 0) {
        return false;
    }
    const double step = period / 4;
    int votes[kSixteenthsPerBar] = {};
    VibeSectionVotes(high, low, treble, bass, VibeTimeOfStep(first), step, votes);
    const long winner = std::max_element(votes, votes + kSixteenthsPerBar) - votes;
    const double start = VibeEnergyEntry(high, low, treble, bass, 0.1);
    const long subdivision = std::lround((start - first) / step);
    const long entry = VibeModulo(subdivision, kSixteenthsPerBar);
    const bool aligned = std::fabs(start - first - subdivision * step) <= kConfidenceSpan * period;
    // The bass settles which side of the beat to use. Three windows
    // must agree on the bar, or one must agree with the entrance.
    // When the first kick precedes the first fitted beat, keep it.
    const bool consensus = votes[winner] >= 3 && winner % 4 == 2;
    const bool entrance = aligned && entry % 4 == 2;
    long place;
    if (consensus) {
        place = entrance && subdivision < 0 ? entry : winner;
    } else if (entrance && votes[entry] > 0) {
        place = entry;
    } else {
        return false;
    }
    *barTime = VibeTimeOfStep(first + place * step);
    return true;
}

// A quiet pickup or a fade can hide the downbeat. Fit from the first
// clear sound in the first bar. Let later changes choose the downbeat
// independently, even if the fit has followed an offbeat.
static bool VibeSectionFit(const std::vector<float> &high, const std::vector<float> &low,
                            const std::vector<float> &attacks, const std::vector<float> &kicks,
                            double period, double share, VibeGridLine *line) {
    if (VibeEnvelopeSeconds(high) < kConsensusMinimumBars * kBeatsPerBar * line->period) {
        return false;
    }
    const double bass = VibeMeanEnergy(low), treble = VibeMeanEnergy(high);
    if (bass <= 0 || treble <= 0) {
        return false;
    }
    const size_t start = VibeEnergyEntry(high, low, treble, bass, 0.1);
    const double entry = VibeTimeOfStep(start);
    // A steady offbeat can have sharper attacks than the beat. Keep
    // a supported line when a clear entrance already falls on it.
    const double entryMiss = std::fabs(std::remainder(entry - line->start, line->period));
    if (share >= kSectionMinimumShare && entryMiss <= kFitRounds[0].span * line->period) {
        return false;
    }
    if (entry >= kBeatsPerBar * period) {
        return false;
    }
    const VibeGridLine trial = VibeFitFromAttack(attacks, entry, period);
    if (std::fabs(trial.period - period) > 0.01 * period) {
        return false;
    }
    const double first = trial.start + VibeFirstBeat(trial) * trial.period;
    const double step = VibeStepOfTime(trial.period) / 4;
    int votes[kSixteenthsPerBar] = {};
    VibeSectionVotes(high, low, treble, bass, first, step, votes);
    const long winner = std::max_element(votes, votes + kSixteenthsPerBar) - votes;
    const double downbeat = std::fmod(first + winner * trial.period / 4, kBeatsPerBar * trial.period);
    const double miss = std::fabs(std::remainder(downbeat - line->start, line->period));
    if (votes[winner] < 3 || miss < kFitRounds[0].span * line->period) {
        return false;
    }
    // Require a better fit to high attacks. If less than half their
    // weight lands on the new line, all four comparisons must agree.
    const VibeGridLine result = {downbeat, trial.period};
    const double hit = VibeShareOnLine(attacks, result);
    if (hit <= share + 0.1 || (votes[winner] < 4 && hit < 0.5)) {
        return false;
    }
    const double on = VibeLowBandOnBeats(kicks, result, 0.0);
    if (VibeLowBandOnBeats(kicks, result, 0.5) > kOffbeatMargin * on ||
        VibeSlowerPulseFitsBetter(attacks, kicks, result, hit, on)) {
        return false;
    }
    *line = result;
    return true;
}

static bool VibeSectionEntry(const std::vector<float> &high, const std::vector<float> &low,
                             const VibeGridLine &line, const VibeBar &bar, double confidence, double *barTime) {
    const double period = VibeStepOfTime(line.period);
    const bool longTrack = low.size() >= kSectionMinimumBars * kBeatsPerBar * period;
    const bool strong = confidence >= kConsensusMinimumConfidence &&
                        low.size() >= kConsensusMinimumBars * kBeatsPerBar * period;
    if (!longTrack && !strong) {
        return false;
    }
    const double bass = VibeMeanEnergy(low), treble = VibeMeanEnergy(high);
    if (bass <= 0 || treble <= 0) {
        return false;
    }
    const size_t start = VibeEnergyEntry(high, low, treble, bass, 0.001);
    const long firstBeat = VibeFirstBeat(line);
    const double first = VibeStepOfTime(line.start + firstBeat * line.period);
    const double step = period / 4;
    const long subdivision = std::lround((start - first) / step);
    const long current = 4 * VibeModulo(bar.place - firstBeat, kBeatsPerBar);
    const bool aligned = std::fabs(start - (first + subdivision * step)) <= kConfidenceSpan * period;
    const long entry = aligned ? VibeModulo(subdivision, kSixteenthsPerBar) : -1;
    // Do not project a late entrance back through silent bars on a shorter track.
    if (entry == current || (!strong && entry < 0) || (!longTrack && subdivision >= kSixteenthsPerBar)) {
        return false;
    }

    const auto upper = VibeSectionLevels(high, treble, first, step);
    const auto lower = VibeSectionLevels(low, bass, first, step);
    const long place = VibeSectionPlace(upper, lower, kSixteenthsPerBar);
    if (place < 0 || place == current) {
        return false;
    }
    if (!longTrack || place != entry) {
        // A pickup can shift the bar number, but only an entrance
        // on the proposed downbeat can shift the fitted beats.
        const bool pickup = start + kConfidenceSpan * period < first;
        const bool barOnly = place % 4 == 0 && (longTrack || pickup);
        if (!strong || (place != entry && !barOnly)) {
            return false;
        }
        for (long span : {kSixteenthsPerBar / 4, 2 * kSixteenthsPerBar, 4 * kSixteenthsPerBar}) {
            if (VibeSectionPlace(upper, lower, span) != place) {
                return false;
            }
        }
    }
    *barTime = VibeTimeOfStep(first + place * step);
    return true;
}

// A fill can peak a sixteenth before the downbeat. Once the beat
// times are settled, let a clear entrance resolve that ambiguity.
static bool VibeSectionBar(const std::vector<float> &high, const std::vector<float> &low,
                           const VibeGridLine &line, const VibeBar &bar, double *barTime) {
    const double period = VibeStepOfTime(line.period);
    if (low.size() < kConsensusMinimumBars * kBeatsPerBar * period) {
        return false;
    }
    const double bass = VibeMeanEnergy(low), treble = VibeMeanEnergy(high);
    if (bass <= 0 || treble <= 0) {
        return false;
    }
    const long firstBeat = VibeFirstBeat(line);
    const double first = line.start + firstBeat * line.period;
    int votes[kSixteenthsPerBar] = {};
    VibeSectionVotes(high, low, treble, bass, first, period / 4, votes);
    const double entry = VibeEnergyEntry(high, low, treble, bass, 0.1) - VibeStepOfTime(first);
    const long beat = std::lround(entry / period);
    long place = VibeModulo(beat, kBeatsPerBar);
    const long at = 4 * place;
    const int nearby = votes[VibeModulo(at - 1, kSixteenthsPerBar)] + votes[at] + votes[at + 1];
    const long current = VibeModulo(bar.place - firstBeat, kBeatsPerBar);
    // A later entrance can be a pickup. Require every window to
    // support it. At the first fitted beat two windows suffice.
    const bool aligned = std::fabs(entry - beat * period) <= kConfidenceSpan * period;
    if (!aligned || nearby < (beat == 0 ? 2 : 4)) {
        // If the opening was taken for beat one, an exact consensus
        // can identify a pickup that starts in the first bar.
        if (current != 0 || beat < 0 || beat >= kBeatsPerBar) {
            return false;
        }
        const long winner = std::max_element(votes, votes + kSixteenthsPerBar) - votes;
        if (votes[winner] != 4 || winner % 4 != 0) {
            return false;
        }
        place = winner / 4;
    }
    if (place == current) {
        return false;
    }
    *barTime = first + place * line.period;
    return true;
}

// The attacks can follow a repeated subdivision even when the bass
// changes on the downbeat. Check the bass alone at all four scales.
static bool VibeBassSections(const std::vector<float> &high, const std::vector<float> &low,
                             VibeGridLine *line, double *barTime) {
    const double period = VibeStepOfTime(line->period);
    if (low.size() < 96 * kBeatsPerBar * period) {
        return false;
    }
    const double bass = VibeMeanEnergy(low), treble = VibeMeanEnergy(high);
    if (bass <= 0 || treble <= 0) {
        return false;
    }
    const double first = VibeStepOfTime(line->start + VibeFirstBeat(*line) * line->period);
    const double entry = VibeEnergyEntry(high, low, treble, bass, 0.1) - first;
    if (std::fabs(std::remainder(entry, period)) <= period / 8) {
        return false;
    }
    const auto lower = VibeSectionLevels(low, bass, first, period / 4);
    const long place = VibeSectionPlace({}, lower, kSixteenthsPerBar);
    if (place < 0 || place % 4 == 0) {
        return false;
    }
    const double offset = place * period / 4;
    const double distance = std::fabs(std::remainder(entry - offset, kBeatsPerBar * period));
    // A pickup or a soft first kick can put the entrance one beat
    // either side of the downbeat. Require a closer match there.
    const bool opening = distance <= 2 * kConfidenceSpan * period;
    const bool adjacent = std::fabs(distance - period) <= period / 16;
    if (!opening && !adjacent) {
        return false;
    }
    const auto upper = VibeSectionLevels(high, treble, first, period / 4);
    int support = 0;
    for (long span : {kSixteenthsPerBar / 4, kSixteenthsPerBar, 2 * kSixteenthsPerBar, 4 * kSixteenthsPerBar}) {
        if (span != kSixteenthsPerBar && VibeSectionPlace({}, lower, span) != place) {
            return false;
        }
        if (VibeSectionPlace(upper, lower, span) == place) {
            support++;
        }
    }
    // Section changes alone can follow a syncopated bass line.
    // Preserve the beat if the kick energy clearly favors it.
    if (support < 2 || VibeKickEnergy(low, first, period) >
                           kOffbeatMargin * VibeKickEnergy(low, first + std::fmod(offset, period), period)) {
        return false;
    }
    *barTime = VibeTimeOfStep(first + offset);
    line->start += std::remainder(*barTime - line->start, line->period);
    return true;
}

// A faint introduction can leave the first clear attack several
// bars into the track. A new tempo fit needs strong attack support.
// Otherwise keep the period and only test the opposite half-beat.
static bool VibeWeakFit(const std::vector<float> &high, const std::vector<float> &low,
                        const std::vector<float> &attacks, const std::vector<float> &kicks,
                        double period, VibeGridLine *line) {
    const double length = VibeEnvelopeSeconds(low);
    if (length < 96 * kBeatsPerBar * line->period) {
        return false;
    }
    const double bass = VibeMeanEnergy(low), treble = VibeMeanEnergy(high);
    if (bass <= 0 || treble <= 0) {
        return false;
    }
    const double entry = VibeTimeOfStep(VibeEnergyEntry(high, low, treble, bass, 0.1));
    const double miss = std::fabs(std::remainder(entry - line->start, line->period));
    if (miss > kFitRounds[0].span * line->period && entry < 4 * kBeatsPerBar * period) {
        const VibeGridLine trial = VibeFitFromAttack(attacks, entry, period);
        const double first = trial.start + VibeFirstBeat(trial) * trial.period;
        const double step = VibeStepOfTime(trial.period);
        if (std::fabs(trial.period - period) <= 0.01 * period &&
            VibeShareOnLine(attacks, trial) >= 0.9 &&
            VibeLowBandOnBeats(kicks, trial, 0) > VibeLowBandOnBeats(kicks, trial, 0.5) &&
            VibeKickEnergy(low, VibeStepOfTime(first), step) > VibeKickEnergy(low, VibeStepOfTime(first) + step / 2, step)) {
            int votes[kSixteenthsPerBar] = {};
            VibeSectionVotes(high, low, treble, bass, first, step / 4, votes);
            if (votes[0] >= 3) {
                *line = {first, trial.period};
                return true;
            }
        }
    }
    if (entry < kBeatsPerBar * period || length < kConsensusMinimumBars * kBeatsPerBar * line->period) {
        return false;
    }
    const double first = line->start + VibeFirstBeat(*line) * line->period;
    const double step = VibeStepOfTime(line->period);
    int votes[kSixteenthsPerBar] = {};
    VibeSectionVotes(high, low, treble, bass, first, step / 4, votes);
    const long winner = std::max_element(votes, votes + kSixteenthsPerBar) - votes;
    if (winner % 4 != 2 || votes[winner] < 3 ||
        VibeKickEnergy(low, VibeStepOfTime(first), step) >
            kOffbeatMargin * VibeKickEnergy(low, VibeStepOfTime(first) + step / 2, step)) {
        return false;
    }
    const auto lower = VibeSectionLevels(low, bass, VibeStepOfTime(first), step / 4);
    int support = 0;
    for (long span : {kSixteenthsPerBar / 4, kSixteenthsPerBar, 2 * kSixteenthsPerBar, 4 * kSixteenthsPerBar}) {
        if (VibeSectionPlace({}, lower, span) == winner) {
            support++;
        }
    }
    if (support < 3) {
        return false;
    }
    line->start = first + winner * line->period / 4;
    return true;
}

// A whole-track fit can put the opening downbeat just before zero.
// Restore it only when the attack and later sections support that bar.
static double VibeOpeningDownbeat(const std::vector<float> &high, const std::vector<float> &low,
                                  const VibeGridLine &line, double barTime) {
    const double first = line.start + VibeFirstBeat(line) * line.period;
    const double previous = first - line.period;
    if (previous < -kConfidenceSpan * line.period ||
        VibeModulo(std::lround((barTime - previous) / line.period), kBeatsPerBar) != 0 ||
        VibeEnvelopeSeconds(low) < kConsensusMinimumBars * kBeatsPerBar * line.period) {
        return -1;
    }
    const double bass = VibeMeanEnergy(low), treble = VibeMeanEnergy(high);
    if (bass <= 0 || treble <= 0) {
        return -1;
    }
    const double entry = VibeTimeOfStep(VibeEnergyEntry(high, low, treble, bass, 0.1));
    if (entry > line.period / 8) {
        return -1;
    }
    int votes[kSixteenthsPerBar] = {};
    VibeSectionVotes(high, low, treble, bass, first, VibeStepOfTime(line.period) / 4, votes);
    const long at = kSixteenthsPerBar - 4;
    if (!votes[at] && votes[at - 1] + votes[at + 1] < 2) {
        return -1;
    }
    // Within the attack window, keep the fitted time as close as
    // possible to the line. A later attack has a distinct start.
    return entry - previous <= kConfidenceSpan * line.period ? 0 : entry;
}

// Anchor the fitted line on its first beat at or after zero. Its bars
// start on the line's beat at barTime, a time when a bar starts, so the three
// grids start their bars together. A half-tempo grid whose beats skip
// barTime starts its bars on the beat half its beat before it.
static VibeBeatGrid *_Nullable VibeGridOfLine(const VibeGridLine &line, double barTime, double confidence,
                                               double barConfidence, double opening) {
    const long first = VibeFirstBeat(line);
    const long bar = std::lround((barTime - line.start) / line.period - 0.25);
    const NSInteger barBeat = (NSInteger)VibeModulo(first - bar, kBeatsPerBar);
    const double time = line.start + (double)first * line.period;
    // A half-tempo grid may skip this downbeat. Leave its beats alone.
    const bool restore = opening >= 0 && barBeat == 1 && time - opening > line.period / 2;
    VibeBeatGridAnchor *anchor =
        [[VibeBeatGridAnchor alloc] initWithTime:time
                                             beat:(restore ? 1 : 0)
                                          barBeat:barBeat
                                      beatsPerBar:kBeatsPerBar];
    if (!anchor) {
        return nil;
    }
    NSArray<VibeBeatGridAnchor *> *anchors;
    if (restore) {
        // Resume the original fit on the very next beat.
        VibeBeatGridAnchor *start =
            [[VibeBeatGridAnchor alloc] initWithTime:opening beat:0 barBeat:0 beatsPerBar:kBeatsPerBar];
        if (!start) {
            return nil;
        }
        anchors = @[start, anchor];
    } else {
        anchors = @[anchor];
    }
    return [[VibeBeatGrid alloc] initWithAnchors:anchors
                                       finalTempo:60.0 / line.period
                                       confidence:confidence
                                    barConfidence:barConfidence];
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

@implementation VibeBeatGridAnalyzer {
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

- (NSArray<VibeBeatGrid *> *)finish {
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

    VibeGridLine line = {seed, 60.0 / (double)_tempo};
    VibeFitLine(high, &line, kFitRounds, sizeof(kFitRounds) / sizeof(kFitRounds[0]));

    // Beat or offbeat: a line through a steady hat fits as well as one through
    // the kick, so the low band decides, by a clear margin only.
    double onBeats = VibeLowBandOnBeats(low, line, 0.0);
    double offBeats = VibeLowBandOnBeats(low, line, 0.5);
    if (offBeats > kOffbeatMargin * onBeats) {
        line.start += 0.5 * line.period;
        VibeFitLine(high, &line, kRefitRounds, sizeof(kRefitRounds) / sizeof(kRefitRounds[0]));
    }

    // Keep the fitted tempo. Only reconsider phase when less than a tenth
    // of the high attack weight lands on the line. A pickup can precede
    // the first downbeat, so the bar scorer must agree with the entrance.
    double share = VibeShareOnLine(high, line);
    // Bass rises slowly. Keep the fit if its search window already
    // covers the entrance, even when the high band is weak.
    double entry;
    if (share < 0.1 && VibeBassEntry(_highEnergy, _lowEnergy, &entry) &&
        std::fabs(std::remainder(entry - line.start, line.period)) > kFitRounds[0].span * line.period) {
        const VibeGridLine alternative = {entry, line.period};
        if (VibeBarPlace(high, low, _highEnergy, _lowEnergy, alternative).place == 0) {
            line = alternative;
            share = VibeShareOnLine(high, line);
            onBeats = VibeLowBandOnBeats(low, line, 0.0);
            offBeats = VibeLowBandOnBeats(low, line, 0.5);
        }
    }

    auto beatConfidence = [](double hit, double on, double off) {
        const double total = on + off;
        const double sideShare = total > 0 ? std::max(on, off) / total : 0.5;
        return std::min(1.0, std::max(0.0, hit * sideShare));
    };

    // Accept the new fit only when it improves the whole track.
    VibeGridLine opening = line;
    bool recovered = false;
    if (share < kSectionMinimumShare &&
        VibeOpeningFit(_highEnergy, _lowEnergy, high, 60.0 / (double)_tempo, &opening)) {
        const double hit = VibeShareOnLine(high, opening);
        const double on = VibeLowBandOnBeats(low, opening, 0.0);
        const double off = VibeLowBandOnBeats(low, opening, 0.5);
        if (hit >= 0.35 && beatConfidence(hit, on, off) >= 0.3 &&
            !VibeSlowerPulseFitsBetter(high, low, opening, hit, on)) {
            line = opening;
            share = hit;
            onBeats = on;
            offBeats = off;
            recovered = true;
        }
    }

    // The opening fit starts its first bar at the attack. In development
    // 19 of 19 such grids put most marked downbeats on beat one.
    const VibeBar bar = recovered ? VibeBar{0, 0.9} : VibeBarPlace(high, low, _highEnergy, _lowEnergy, line);
    double barTime = line.start + (double)bar.place * line.period;
    double barConfidence = bar.confidence;
    const double fit = beatConfidence(share, onBeats, offBeats);
    if (!recovered && share >= kSectionMinimumShare &&
        (VibeSectionEntry(_highEnergy, _lowEnergy, line, bar, fit, &barTime) ||
         (fit >= kConsensusMinimumConfidence && VibeKickPhase(_highEnergy, _lowEnergy, line, &barTime)))) {
        // Preserve the fitted phase exactly when only the bar changes.
        const double shift = std::remainder(barTime - line.start, line.period);
        if (std::fabs(shift) > 0.125 * line.period) {
            line.start += shift;
            share = VibeShareOnLine(high, line);
            onBeats = VibeLowBandOnBeats(low, line, 0.0);
            offBeats = VibeLowBandOnBeats(low, line, 0.5);
        }
        barConfidence = kSectionBarConfidence;
    } else if (!recovered && fit < kConsensusMinimumConfidence &&
               (VibeSectionFit(_highEnergy, _lowEnergy, high, low, 60.0 / (double)_tempo, share, &line) ||
                (fit < 0.3 && VibeWeakFit(_highEnergy, _lowEnergy, high, low, 60.0 / (double)_tempo, &line)))) {
        share = VibeShareOnLine(high, line);
        onBeats = VibeLowBandOnBeats(low, line, 0.0);
        offBeats = VibeLowBandOnBeats(low, line, 0.5);
        barTime = line.start;
        barConfidence = kSectionBarConfidence;
    } else if (!recovered && fit >= kConsensusMinimumConfidence &&
               VibeSectionBar(_highEnergy, _lowEnergy, line, bar, &barTime)) {
        barConfidence = kSectionBarConfidence;
    } else if (!recovered && fit >= 0.3 && VibeBassSections(_highEnergy, _lowEnergy, &line, &barTime)) {
        share = VibeShareOnLine(high, line);
        onBeats = VibeLowBandOnBeats(low, line, 0.0);
        offBeats = VibeLowBandOnBeats(low, line, 0.5);
        barConfidence = kSectionBarConfidence;
    }
    const double confidence = beatConfidence(share, onBeats, offBeats);

    // Half tempo keeps every other beat: the even ones, which fall on the
    // line's start, or the odd ones, whichever have the stronger low band.
    VibeGridLine half = {line.start, 2.0 * line.period};
    if (VibeLowBandOnBeats(low, line, 0.0, 2, 1) > VibeLowBandOnBeats(low, line, 0.0, 2, 0)) {
        half.start += line.period;
    }
    const VibeGridLine twice = {line.start, 0.5 * line.period};
    const double downbeat = VibeOpeningDownbeat(_highEnergy, _lowEnergy, line, barTime);
    _highEnergy = {};
    _lowEnergy = {};

    NSMutableArray<VibeBeatGrid *> *grids = [NSMutableArray arrayWithCapacity:3];
    for (const VibeGridLine &grid : {line, half, twice}) {
        VibeBeatGrid *made = VibeGridOfLine(grid, barTime, confidence, barConfidence, downbeat);
        if (!made) {
            return @[];
        }
        [grids addObject:made];
    }
    return grids;
}

@end
