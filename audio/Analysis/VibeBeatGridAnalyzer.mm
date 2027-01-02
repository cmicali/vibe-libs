//
//  VibeBeatGridAnalyzer.mm
//  vibe-libs
//

#import "VibeBeatGridAnalyzer.h"
#import "AudioBPMAnalyzer.h"
#include <iterator>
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
// tempo can be 0.15 BPM off. Carried over three minutes, that is a third of a
// beat.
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

static const NSInteger kBeatsPerBar = 4;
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
static std::vector<float> VibeAttackEnvelope(const std::vector<float> &energy, double *mean) {
    const size_t n = energy.size();
    std::vector<double> smoothed(n);
    double sum = 0, loudest = 0, total = 0;
    for (size_t m = 0; m < n; m++) {
        total += energy[m];
        sum += energy[m];
        if (m >= kSmoothingSteps) {
            sum -= energy[m - kSmoothingSteps];
        }
        smoothed[m] = std::max(0.0, sum) / (double)std::min(m + 1, kSmoothingSteps);
        loudest = std::max(loudest, smoothed[m]);
    }
    *mean = n ? total / n : 0;
    std::vector<float> attack(n, 0.0f);
    if (loudest <= 0) {
        return attack;
    }
    const double floor = loudest * 1e-8;
    for (size_t m = 1; m < n; m++) {
        if (smoothed[m] > smoothed[m - 1]) {
            const double rise = 10.0 * std::log10((smoothed[m] + floor) / (smoothed[m - 1] + floor));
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

// An attack's time to a fraction of a step, by a parabola through its
// neighbors.
static double VibePeakTime(const std::vector<float> &env, size_t m) {
    const double y0 = env[m - 1], y1 = env[m], y2 = env[m + 1];
    const double denom = y0 - 2.0 * y1 + y2;
    const double offset = denom != 0 ? 0.5 * (y0 - y2) / denom : 0.0;
    return VibeTimeOfStep((double)m + std::max(-0.5, std::min(0.5, offset)));
}

// The strongest attack within [from, to] seconds, at its time. False when the window is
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
    if (env[best] <= 0) {
        return false;
    }
    *time = VibePeakTime(env, (size_t)best);
    *weight = env[best];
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
// beats within `reach` seconds of the track's middle, or all for a reach of 0.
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

static inline long VibeModulo(long k, long m) {
    return ((k % m) + m) % m;
}

// The low band's strongest attack in the window around a line's beat, 0 for
// none. The beat can be a fraction.
static double VibeLowAttackAt(const std::vector<float> &low, const VibeGridLine &line, double beat) {
    const double center = line.start + beat * line.period;
    double time, weight;
    return VibeStrongestAttack(low, center - kOffbeatWindowBefore * line.period,
                               center + kOffbeatWindowAfter * line.period, &time, &weight) ? weight : 0.0;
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
        sum += VibeLowAttackAt(low, line, (double)k + offset);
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

// The low band's strongest attack on each of a line's beats from `first`.
static std::vector<double> VibeLowAttacks(const std::vector<float> &low, const VibeGridLine &line, long first,
                                          size_t beats) {
    std::vector<double> attacks(beats);
    for (size_t i = 0; i < beats; i++) {
        attacks[i] = VibeLowAttackAt(low, line, (double)(first + (long)i));
    }
    return attacks;
}

// Whether the low band's attacks fit a three-beat bar, which the grid can't
// hold.
static bool VibeBarOfThree(std::vector<double> lowAttacks) {
    for (double &attack : lowAttacks) {
        attack = std::log(attack + 1e-3);
    }
    return VibeCycleShare(lowAttacks, 0, 3) - VibeCycleShare(lowAttacks, 0, 4) > kTripleLimit;
}

struct VibeGridEnergy {
    const std::vector<float> &high;
    const std::vector<float> &low;
    double treble = 0;
    double bass = 0;
};

// The bar's cues are read at its sixteenth notes.
static const long kSixteenthsPerBar = 4 * kBeatsPerBar;

// A band's level at each sixteenth from step `first`, as prefix sums, and its
// mean energy there in `means` when given.
static std::vector<double> VibeSectionLevels(const std::vector<float> &energy, double mean, double first, double step,
                                             std::vector<double> *means = nullptr) {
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
        if (means) {
            means->push_back(sum / (double)(to - from));
        }
        levels.push_back(levels.back() + (mean > 0 ? std::log1p(10 * sum / (step * mean)) : 0.0));
        from = to;
    }

    return levels;
}

// How much the level changes across each sixteenth of the bar, between the
// windows of `span` sixteenths on each side of it, as a share of the mean
// over the bar, less 1. The fourth power puts a new part over small
// variations between bars. In a track that never changes, what is left is
// rounding, and its shares would be as large as a new part's. So the share is
// taken of the mean and a small change, which nearly all music is well over.
static const double kSmallChange = 1.0 / kSixteenthsPerBar;
static std::vector<double> VibeSectionChanges(const std::vector<double> &levels, size_t span) {
    std::vector<double> change(kSixteenthsPerBar, 0.0);
    double total = 0, count = 0;
    for (size_t i = span; i + span < levels.size(); i++) {
        const double difference = levels[i + span] - 2 * levels[i] + levels[i - span];
        const double square = difference * difference;
        change[i % kSixteenthsPerBar] += square * square;
        total += square * square;
        count += 1;
    }
    const double small = kSmallChange * (double)(span * span) * count;
    for (double &c : change) {
        c = count > 0 ? (c * kSixteenthsPerBar - total) / (total + small) : 0.0;
    }
    return change;
}

// Where the music comes in: the first step where either band passes a share
// of its track mean, and the sound goes on. A click or a pop before the music
// is over in a few ms, and one with a low thump rings in the low band's filter
// for about 20. So 30 of the next 100 steps must stay within 10 dB of that
// share. They need not be in a row, since a faint bass entrance wavers at the
// share. A silent band's mean is 0, and its steps never pass it.
static const size_t kEntryHoldSteps = 100;
static const double kEntryHoldPart = 0.3;
static const double kEntryHoldShare = 0.1;
static size_t VibeEnergyEntry(const VibeGridEnergy &bands, double fraction) {
    const auto &[high, low, treble, bass] = bands;
    const size_t n = low.size();
    const double held = kEntryHoldShare * fraction;
    for (size_t start = 0; start < n; start++) {
        if (low[start] <= bass * fraction && high[start] <= treble * fraction) {
            continue;
        }
        const size_t end = std::min(n, start + kEntryHoldSteps);
        size_t sounding = 0;
        for (size_t m = start; m < end; m++) {
            sounding += low[m] > bass * held || high[m] > treble * held;
        }
        if ((double)sounding >= kEntryHoldPart * (double)(end - start)) {
            return start;
        }
    }
    return n;
}

// A track this long gets its line from the whole track at once.
static const double kLongTrackBars = 96;

// The whole-track line: the period, within 1% of the tempo analyzer's, and
// the phase that the most attack weight falls on. A fit that starts from one
// place can settle on a wrong tempo and walk off the beat, and this can't. Its
// phase is only good to a part of the beat, since a steady hat can hold more
// attacks than the kick.
static const double kLinePeriodReach = 0.01;
static const double kLineAttacksPerSecond = 12;
static const double kLineBinSeconds = 0.0025;
// Each step of the period moves the searched stretch's ends by 6 ms, so one
// step falls within 3 ms of any line, inside the 10 ms a line is scored over.
static const double kLineStepSeconds = 0.012;
// The stretch searched, around the track's middle. The line is then fitted
// over twice as much each round, so an hour-long mix costs little more.
static const double kLineSearchSeconds = 600;

struct VibeAttackPeak {
    double time;
    double weight;
};

// The strongest local maxima, in order of time, each to a fraction of a step.
static std::vector<VibeAttackPeak> VibeAttackPeaks(const std::vector<float> &env) {
    std::vector<size_t> steps;
    for (size_t m = 1; m + 1 < env.size(); m++) {
        if (env[m] > env[m - 1] && env[m] >= env[m + 1]) {
            steps.push_back(m);
        }
    }
    const size_t most = (size_t)(kLineAttacksPerSecond * VibeEnvelopeSeconds(env));
    if (steps.size() > most) {
        std::nth_element(steps.begin(), steps.begin() + most, steps.end(),
                         [&env](size_t a, size_t b) { return env[a] != env[b] ? env[a] > env[b] : a < b; });
        steps.resize(most);
        std::sort(steps.begin(), steps.end());
    }
    std::vector<VibeAttackPeak> peaks;
    peaks.reserve(steps.size());
    for (size_t m : steps) {
        peaks.push_back({VibePeakTime(env, m), env[m]});
    }
    return peaks;
}

// The weighted least-squares line through the peaks within `tolerance` of the
// line, over those within `reach` of the track's middle, where time 0 is. The
// line's start stays near it, so a small change of period can't move it far.
static void VibeRefineLine(const std::vector<VibeAttackPeak> &peaks, double reach, double tolerance,
                           VibeGridLine *line) {
    std::vector<VibeBeatOnset> onsets;
    for (const VibeAttackPeak &peak : peaks) {
        const long k = std::lround((peak.time - line->start) / line->period);
        if (std::fabs(peak.time) <= reach &&
            std::fabs(peak.time - line->start - (double)k * line->period) < tolerance) {
            onsets.push_back({k, peak.time, peak.weight});
        }
    }
    VibeWeightedLine(onsets, line);
}

static bool VibeWholeTrackLine(const std::vector<float> &attacks, double tempoPeriod, VibeGridLine *line) {
    std::vector<VibeAttackPeak> peaks = VibeAttackPeaks(attacks);
    if (peaks.size() < kFitMinimumBeats) {
        return false;
    }
    const double middle = peaks.back().time / 2;
    const double reach = std::min(middle, kLineSearchSeconds / 2);
    const double step = kLineStepSeconds * tempoPeriod / (2 * reach);
    std::vector<VibeAttackPeak> searched;
    for (VibeAttackPeak &peak : peaks) {
        peak.time -= middle;
        if (std::fabs(peak.time) <= reach) {
            searched.push_back(peak);
        }
    }
    VibeGridLine best = {0, tempoPeriod};
    double most = -1;
    std::vector<double> bins;
    for (long i = 0, steps = (long)(2 * kLinePeriodReach * tempoPeriod / step); i <= steps; i++) {
        const double period = tempoPeriod * (1.0 - kLinePeriodReach) + (double)i * step;
        const size_t count = (size_t)(period / kLineBinSeconds);
        bins.assign(count, 0.0);
        const double rate = 1.0 / period;
        for (const VibeAttackPeak &peak : searched) {
            const double beats = peak.time * rate;
            bins[std::min(count - 1, (size_t)((beats - std::floor(beats)) * (double)count))] += peak.weight;
        }
        // Four bins, 10 ms, around each bin's start.
        for (size_t j = 0; j < count; j++) {
            const double sum = bins[(j + count - 2) % count] + bins[(j + count - 1) % count] + bins[j] +
                               bins[(j + 1) % count];
            if (sum > most) {
                most = sum;
                best = {(double)j * period / (double)count, period};
            }
        }
    }
    double within = reach;
    do {
        VibeRefineLine(peaks, within, 0.008, &best);
        within *= 2;
    } while (within < middle);
    VibeRefineLine(peaks, middle, 0.005, &best);
    VibeRefineLine(peaks, middle, 0.005, &best);
    *line = {best.start + middle, best.period};
    return true;
}

// The bar. Each place it could start scores a weighted sum, and the best wins.
// A long track's line can run through a hat, so any of the bar's 16 sixteenths
// can start it, and one choice settles the beat, the offbeat, and the bar. A
// short track's line is already on the beat, so only its four beats can. The
// weights are one softmax over both, fitted on half of each of five sets. This
// piece's AGENTS.md says how.
//
// The level's changes, over a beat and over a bar. A change can only speak for
// its own place, so these weights were held at 0 or more. Left free, they
// offset each other, and a track with one clear change lost its bar.
static const struct {
    size_t span;
    double high, low;
} kChangeWeights[] = {{kSixteenthsPerBar / 4, 0.2071, 0.3277}, {kSixteenthsPerBar, 0.1258, 0.4416}};
// Where the music comes in, by the share of the track's mean it is read at.
static const struct {
    double share, weight;
} kEntryWeights[] = {{0.001, 1.5221}, {0.1, 0.6898}};
// How near the entrance counts as on a sixteenth, in sixteenths.
static const double kEntryWidth = 0.4;
// Each band's level this many sixteenths after the bar's start: the kick is
// strongest on the first beat, and the snare and the hats on the second and
// the fourth.
static const struct {
    long ahead;
    double high, low;
} kLevelWeights[] = {{0, 0.3041, 0.9195}, {2, 0, -0.2747}, {4, 0.1961, -0.2997}, {8, -0.5362, 0.4061}, {12, 0.4442, 0.3166}};

// Moves the line's start to a bar's first beat, and answers how sure that is:
// the softmax's share for the best place. Every `stride`th sixteenth can start
// the bar.
static double VibeFindBar(const VibeGridEnergy &bands, const std::vector<float> &lowAttack, long stride,
                          VibeGridLine *line) {
    const auto &[high, low, treble, bass] = bands;
    const double sixteenth = line->period / 4;
    line->start = std::fmod(line->start, line->period);
    if (line->start < 0) {
        line->start += line->period;
    }
    const double start = VibeStepOfTime(line->start), step = VibeStepOfTime(sixteenth);
    double scores[kSixteenthsPerBar] = {};
    auto add = [&scores](double weight, const std::vector<double> &values, long ahead = 0) {
        for (long p = 0; p < kSixteenthsPerBar; p++) {
            scores[p] += weight * values[(size_t)((p + ahead) % kSixteenthsPerBar)];
        }
    };

    std::vector<double> highMeans, lowMeans;
    const std::vector<double> upper = VibeSectionLevels(high, treble, start, step, &highMeans);
    const std::vector<double> lower = VibeSectionLevels(low, bass, start, step, &lowMeans);
    for (const auto &weights : kChangeWeights) {
        add(weights.high, VibeSectionChanges(upper, weights.span));
        add(weights.low, VibeSectionChanges(lower, weights.span));
    }
    for (const auto &[share, weight] : kEntryWeights) {
        const double entry = ((double)VibeEnergyEntry(bands, share) - start) / step;
        std::vector<double> near(kSixteenthsPerBar);
        for (long p = 0; p < kSixteenthsPerBar; p++) {
            const double miss = std::remainder((double)p - entry, (double)kSixteenthsPerBar) / kEntryWidth;
            near[(size_t)p] = std::exp(-0.5 * miss * miss);
        }
        add(weight, near);
    }
    const std::vector<double> highLevels = VibeShares(VibePlaceMeans(highMeans, 0, kSixteenthsPerBar));
    const std::vector<double> lowLevels = VibeShares(VibePlaceMeans(lowMeans, 0, kSixteenthsPerBar));
    for (const auto &weights : kLevelWeights) {
        add(weights.high, highLevels, weights.ahead);
        add(weights.low, lowLevels, weights.ahead);
    }

    long best = 0;
    for (long p = stride; p < kSixteenthsPerBar; p += stride) {
        if (scores[p] > scores[best]) {
            best = p;
        }
    }
    double total = 0;
    for (long p = 0; p < kSixteenthsPerBar; p += stride) {
        total += std::exp(scores[p] - scores[best]);
    }
    line->start += (double)best * sixteenth;

    const long first = VibeFirstBeat(*line);
    const double beats = std::max(0.0, (VibeEnvelopeSeconds(low) - line->start) / line->period - (double)first);
    const bool guess = beats < (double)kBarMinimumBeats ||
                       VibeBarOfThree(VibeLowAttacks(lowAttack, *line, first, (size_t)beats));
    return guess ? std::min(1.0 / total, kGuessedBarConfidence) : 1.0 / total;
}

// A short track's line. Its phase starts from the tempo analyzer's.
static void VibeFitShortTrack(const std::vector<float> &highAttack, const std::vector<float> &lowAttack,
                              VibeGridLine *line) {
    VibeFitLine(highAttack, line, kFitRounds, std::size(kFitRounds));

    // Beat or offbeat: a line through a steady hat fits as well as one
    // through the kick, so the low band decides, by a clear margin only.
    if (VibeLowBandOnBeats(lowAttack, *line, 0.5) > kOffbeatMargin * VibeLowBandOnBeats(lowAttack, *line, 0.0)) {
        line->start += 0.5 * line->period;
        VibeFitLine(highAttack, line, kRefitRounds, std::size(kRefitRounds));
    }
}

// Anchor the fitted line on its first beat at or after zero. Its bars
// start on the line's beat at barTime, a time when a bar starts, so the three
// grids start their bars together. A half-tempo grid whose beats skip
// barTime starts its bars on the beat half its beat before it.
static VibeBeatGrid *_Nullable VibeGridOfLine(const VibeGridLine &line, double barTime, double confidence,
                                               double barConfidence) {
    const long first = VibeFirstBeat(line);
    const long bar = std::lround((barTime - line.start) / line.period - 0.25);
    const NSInteger barBeat = (NSInteger)VibeModulo(first - bar, kBeatsPerBar);
    const double time = line.start + (double)first * line.period;
    VibeBeatGridAnchor *anchor =
        [[VibeBeatGridAnchor alloc] initWithTime:time beat:0 barBeat:barBeat beatsPerBar:kBeatsPerBar];
    if (!anchor) {
        return nil;
    }
    return [[VibeBeatGrid alloc] initWithAnchors:@[anchor]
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
    VibeGridEnergy bands{_highEnergy, _lowEnergy};
    const std::vector<float> high = VibeAttackEnvelope(_highEnergy, &bands.treble);
    const std::vector<float> low = VibeAttackEnvelope(_lowEnergy, &bands.bass);

    const double tempoPeriod = 60.0 / (double)_tempo;
    VibeGridLine line = {seed, tempoPeriod};
    const bool isLong = VibeEnvelopeSeconds(high) >= kLongTrackBars * kBeatsPerBar * tempoPeriod &&
                        bands.treble > 0 && bands.bass > 0 && VibeWholeTrackLine(high, tempoPeriod, &line);
    if (!isLong) {
        VibeFitShortTrack(high, low, &line);
    }
    const double barConfidence = VibeFindBar(bands, low, isLong ? 1 : kSixteenthsPerBar / kBeatsPerBar, &line);

    // The line starts on a bar, so its even beats are the bar's first and third.
    const double evenBeats = VibeLowBandOnBeats(low, line, 0.0, 2, 0);
    const double oddBeats = VibeLowBandOnBeats(low, line, 0.0, 2, 1);
    const double onBeats = evenBeats + oddBeats;
    const double offBeats = VibeLowBandOnBeats(low, line, 0.5);
    const double sideShare = onBeats + offBeats > 0 ? std::max(onBeats, offBeats) / (onBeats + offBeats) : 0.5;
    const double confidence = std::min(1.0, std::max(0.0, VibeShareOnLine(high, line) * sideShare));

    // Half tempo keeps every other beat: the even ones, which fall on the
    // line's start, or the odd ones, whichever have the stronger low band.
    VibeGridLine half = {line.start, 2.0 * line.period};
    if (oddBeats > evenBeats) {
        half.start += line.period;
    }
    const VibeGridLine twice = {line.start, 0.5 * line.period};
    _highEnergy = {};
    _lowEnergy = {};

    NSMutableArray<VibeBeatGrid *> *grids = [NSMutableArray arrayWithCapacity:3];
    for (const VibeGridLine &grid : {line, half, twice}) {
        VibeBeatGrid *made = VibeGridOfLine(grid, line.start, confidence, barConfidence);
        if (!made) {
            return @[];
        }
        [grids addObject:made];
    }
    return grids;
}

@end
