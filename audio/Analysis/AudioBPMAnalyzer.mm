//
//  AudioBPMAnalyzer.mm
//  vibe-libs
//

#import "AudioBPMAnalyzer.h"
#import "AnalysisFramerMath.h"
#import <Accelerate/Accelerate.h>
#import <os/lock.h>
#include <vector>
#include <cmath>
#include <algorithm>

// 1024-sample analysis frames with a 512 hop give about 86 envelope samples
// per second at 44.1kHz. The envelope's resolution sets the raw lag
// granularity, roughly 2.8 BPM near 120, and the interpolated fine pass
// recovers sub-BPM precision from it. A 256 hop cost twice the FFTs and was
// no more accurate over the seven corpora (AGENTS.md, Measuring).
static const int kLog2FrameSize = 10;
static const NSUInteger kFrameSize = 1 << kLog2FrameSize;
static const NSUInteger kHopSize = 512;

// The frame and hop are in samples and the method was tuned at 44.1 kHz, so a
// file at twice the 44.1/48 kHz family or more is decimated by a power of two
// first: an onset envelope at 192 kHz costs four times the FFTs and finds the
// same tempo. This piece's AGENTS.md has the accuracy measurement. The
// anti-alias filter is a Blackman-windowed sinc cut at 90% of the decimated
// Nyquist, kDecimationTapsPerFactor taps per unit of the factor, plus one.
static const double kDecimatedMinRate = 44100.0;
static const NSUInteger kDecimationTapsPerFactor = 16;

static const float kMinBPM = 60.0f;
static const float kMaxBPM = 200.0f;
// Comb harmonics reach 3x the base lag, so autocorrelation is computed out to
// 3x the slowest tempo's lag.
static const int kCombHarmonics = 3;
// Below this much audio the autocorrelation has too few beat periods to mean
// anything: about 15 beats at 120 BPM.
static const double kMinAnalysisSeconds = 8.0;
// The peak-prominence gate. The winning comb score must beat the mean score by
// this factor, or the track is reported as having no detectable tempo.
static const float kMinConfidence = 1.3f;

// The picker's weights, one per feature of VibePickerFeatures, in its order.
// Each phase-comb candidate scores the weighted sum of its grid's features,
// and the highest score wins. The weights were fitted on seven public corpora
// together, as a softmax over each track's candidates, with their hip-hop
// counted six times. A feature that is the
// same for every candidate of a track cannot change the pick, so none is
// kept. This piece's AGENTS.md says how they were fitted and scored.
static const size_t kPickerFeatureCount = 19;
static const double kPickerWeights[kPickerFeatureCount] = {
    4.004085, -1.279517, -0.907683, -2.986066, 0.867033, 2.142997, -0.032532,
    0.554906, 0.003473, -0.147193, -1.911621, 0.417969, 0.820845, 3.829840,
    1.175081, -1.058214, 0.633371, 1.114031, -0.148316,
};

// The phase comb's inner sweep: the best-aligned grid of period L, scored over
// `winLen` envelope samples. Both passes in finish share one reformulation. A
// phase offset is an integer, so a grid index round(p + k*L) is exactly
// p + round(k*L): every phase reads the same beat offsets, shifted. Scoring
// them a beat at a time rather than a phase at a time therefore makes each beat
// one vDSP add of an envelope slice onto the running phase scores, and scores
// every phase at once. A phase's own terms are summed in k order, in double:
// the order is accuracy-bearing.
//
// Later phases run off the end of the window first, so each beat's slice is a
// prefix of the phase range.
//
// `acc` is caller-owned scratch reused across sweeps. `bestPhase` receives the
// winning phase.
static double VibeCombPhaseBest(const double *env, size_t winLen, double L,
                                std::vector<double> &acc, size_t *bestPhase) {
    const size_t phases = (size_t)L;
    acc.assign(phases, 0.0);
    for (size_t k = 0;; k++) {
        const long offset = (long)llround((double)k * L);
        long len = (long)winLen - 1 - offset;
        if (len <= 0) {
            break;
        }
        len = std::min(len, (long)phases);
        vDSP_vaddD(acc.data(), 1, env + offset, 1, acc.data(), 1, (vDSP_Length)len);
    }
    double best = 0;
    vDSP_Length index = 0;
    vDSP_maxviD(acc.data(), 1, &best, &index, phases);
    *bestPhase = (size_t)index;
    return best;
}

// The same sweep with linearly interpolated envelope samples and no tolerance
// window. The interpolation weights depend on the fractional part of k*L alone,
// which the integer phase offset leaves untouched, so each beat is two scaled
// adds of a slice.
static double VibeCombPhaseBestInterpolated(const double *env, size_t winLen, double L,
                                            std::vector<double> &acc) {
    const size_t phases = (size_t)L;
    acc.assign(phases, 0.0);
    for (size_t k = 0;; k++) {
        const double pos = (double)k * L;
        const long offset = (long)pos;
        long len = (long)winLen - 1 - offset;
        if (len <= 0) {
            break;
        }
        len = std::min(len, (long)phases);
        double upper = pos - (double)offset, lower = 1.0 - upper;
        vDSP_vsmaD(env + offset, 1, &lower, acc.data(), 1, acc.data(), 1, (vDSP_Length)len);
        vDSP_vsmaD(env + offset + 1, 1, &upper, acc.data(), 1, acc.data(), 1, (vDSP_Length)len);
    }
    double best = 0;
    vDSP_maxvD(acc.data(), 1, &best, phases);
    return best;
}

// The widening pass. The phase comb's window is 40 s at most, and its fine pass
// leaves a tempo good to a few hundredths of a BPM. Over a longer span the same
// misfit moves the beats further, so each wider window fixes the tempo closer.
// The reaches are half-windows in seconds, and the last is the whole track.
//
// TRAP: a fit over the comb's own 40 s made some tempos worse. Where the drums
// change partway, their attacks sit a few ms apart, and a short fit reads that
// as a slope. For the same reason, a window that fails does not end the pass:
// the next one averages over more of the track.
static const double kWidenReaches[] = {40, 80, INFINITY};
// One measured offset per this many beats.
static const long kWidenGroupBeats = 8;
// How far from its predicted place a group is looked for, as a share of a beat.
static const double kWidenSearch = 0.15;
// The weakest share of groups, which are breaks and quiet passages, is left out.
static const double kWidenWeakestShare = 0.2;
// A wider window counts only when this share of its groups lands this near the
// line. A tempo that drifts or steps misses it, and keeps the narrower answer.
static const double kWidenToleranceSeconds = 0.01;
static const double kWidenShareInPhase = 0.9;
static const size_t kWidenMinimumGroups = 5;
// The reported tempo moves to a whole or half BPM only when it is this near,
// over a window at least this long, and only when its beats stay this close to
// the line's to both ends of the window that was checked.
static const double kSnapBPM = 0.012;
static const double kSnapToleranceSeconds = 0.025;
static const double kSnapMinimumSeconds = 150;

// A grid over the envelope: the beat at `phase`, one every `lag` samples, and
// the span of samples it was checked over.
struct VibeTempoLine {
    double lag;
    double phase;
    double span;
};

// Fits the line's lag and phase to the envelope within `reach` samples of its
// middle. It leaves the line alone when the beats there don't keep to one tempo,
// or when too few of them sound to tell.
static void VibeFitTempoLine(const std::vector<float> &env, double fps, double reach, VibeTempoLine *line) {
    const double middle = env.size() / 2.0;
    const double from = std::max(0.0, middle - reach), to = std::min((double)env.size() - 2, middle + reach);
    const double L = line->lag;
    const long firstBeat = (long)std::ceil((from - line->phase) / L), lastBeat = (long)std::floor((to - line->phase) / L);
    const int steps = (int)std::ceil(kWidenSearch * L * 4); // quarter samples each way
    struct Group { double beat, offset, strength; };
    std::vector<Group> groups;
    std::vector<double> sums(2 * steps + 1);
    for (long k = firstBeat; k + kWidenGroupBeats - 1 <= lastBeat; k += kWidenGroupBeats) {
        std::fill(sums.begin(), sums.end(), 0.0);
        for (long b = k; b < k + kWidenGroupBeats; b++) {
            // Every fourth quarter sample sits at the same fraction between two.
            for (int quarter = 0; quarter < 4; quarter++) {
                const double at = line->phase + b * L + (quarter - steps) * 0.25;
                const long first = (long)std::floor(at);
                const double fraction = at - first;
                const long skipped = std::max(0L, -first);
                const long count = std::min((2 * steps - quarter) / 4 + 1L, (long)env.size() - 1 - first);
                const float *here = env.data() + first;
                for (long i = skipped; i < count; i++) {
                    sums[quarter + 4 * i] += here[i] + fraction * (here[i + 1] - here[i]);
                }
            }
        }
        const size_t best = std::max_element(sums.begin(), sums.end()) - sums.begin();
        // The center of the onset's own peak: the sums above half its height.
        double weight = 0, moment = 0;
        const double half = sums[best] / 2;
        auto add = [&](size_t i) {
            weight += sums[i] - half;
            moment += (sums[i] - half) * i;
        };
        for (size_t i = best; i < sums.size() && sums[i] > half; i++) {
            add(i);
        }
        for (size_t i = best; i-- > 0 && sums[i] > half;) {
            add(i);
        }
        if (weight > 0) {
            groups.push_back({k + (kWidenGroupBeats - 1) / 2.0, (moment / weight - steps) * 0.25, sums[best]});
        }
    }
    std::sort(groups.begin(), groups.end(), [](const Group &a, const Group &b) { return a.strength > b.strength; });
    groups.resize((size_t)std::ceil(groups.size() * (1 - kWidenWeakestShare)));
    if (groups.size() < kWidenMinimumGroups) {
        return;
    }
    double a = 0, b = 0;
    std::vector<double> misses;
    std::vector<Group> kept = groups;
    for (int pass = 0; pass < 3; pass++) {
        double n = 0, sx = 0, sy = 0, sxx = 0, sxy = 0;
        for (const Group &g : kept) {
            n++; sx += g.beat; sy += g.offset; sxx += g.beat * g.beat; sxy += g.beat * g.offset;
        }
        const double spread = n * sxx - sx * sx;
        if (n < kWidenMinimumGroups || spread <= 0) {
            return;
        }
        b = (n * sxy - sx * sy) / spread;
        a = (sy - b * sx) / n;
        misses.clear();
        for (const Group &g : groups) {
            misses.push_back(std::fabs(g.offset - a - b * g.beat));
        }
        std::vector<double> sorted = misses;
        std::nth_element(sorted.begin(), sorted.begin() + sorted.size() / 2, sorted.end());
        const double limit = 4 * sorted[sorted.size() / 2] + 0.1;
        kept.clear();
        for (size_t i = 0; i < groups.size(); i++) {
            if (misses[i] <= limit) {
                kept.push_back(groups[i]);
            }
        }
    }
    const double tolerance = kWidenToleranceSeconds * fps;
    const size_t inPhase = std::count_if(misses.begin(), misses.end(), [&](double m) { return m <= tolerance; });
    if (inPhase < kWidenShareInPhase * misses.size()) {
        return;
    }
    *line = {L + b, line->phase + a, to - from};
}

// The line fitted over each wider window in turn, up to the whole track.
static VibeTempoLine VibeWidenedTempoLine(const std::vector<float> &env, double fps, VibeTempoLine line) {
    for (double reach : kWidenReaches) {
        VibeFitTempoLine(env, fps, reach * fps, &line);
        if (reach * fps >= env.size() / 2.0) {
            break;
        }
    }
    return line;
}

// The whole or half BPM beside `bpm`, when the beats can't tell them apart over
// the `seconds` they were checked. Most dance music is made at one.
static double VibeSnappedBPM(double bpm, double seconds) {
    const double round = std::round(bpm * 2) / 2;
    const double drift = std::fabs(round / bpm - 1) * seconds / 2;
    return seconds >= kSnapMinimumSeconds && std::fabs(round - bpm) <= kSnapBPM && drift <= kSnapToleranceSeconds
            ? round : bpm;
}

// The envelope at a grid position, rounded as the phase sweep rounds it. Like
// the sweep, it never reads the window's last sample.
static double VibeEnvelopeAt(const double *env, size_t winLen, double pos) {
    const long i = lround(pos);
    return (i >= 0 && (size_t)i < winLen - 1) ? env[i] : 0.0;
}

// The mean envelope a fixed offset after each beat of the grid with period L
// and phase p.
static double VibeGridMeanAt(const double *env, size_t winLen, double L, double p, double offset) {
    double sum = 0;
    long count = 0;
    for (long k = 0; p + k * L + offset < (double)winLen - 1; k++) {
        sum += VibeEnvelopeAt(env, winLen, p + k * L + offset);
        count++;
    }
    return count ? sum / count : 0;
}

// What the picker weighs for one phase-comb candidate: what its best-aligned
// grid of period L and phase p sees. `tempo` is log2(BPM / 120). The offbeat
// terms tell a slow tempo's strong in-between beats from a fast tempo's own
// beats. The beat correlations tell a bar's pattern from a half-bar's.
static void VibePickerFeatures(const double *env, size_t winLen, double L, double p,
                               double sum, size_t gridCount, double combRatio, double bpm,
                               double onsetsPerSecond, double *f) {
    const double eps = 1e-12;
    std::vector<double> beats;
    for (long k = 0; p + k * L < (double)winLen - 1; k++) {
        beats.push_back(VibeEnvelopeAt(env, winLen, p + k * L));
    }
    double on = 0;
    for (double b : beats) {
        on += b;
    }
    on = beats.empty() ? 0 : on / beats.size();
    double var = 0;
    for (double b : beats) {
        var += (b - on) * (b - on);
    }
    var = beats.empty() ? 0 : var / beats.size();
    auto correlation = [&](size_t lag) {
        double s = 0;
        size_t n = 0;
        for (size_t k = 0; k + lag < beats.size(); k++, n++) {
            s += beats[k] * beats[k + lag];
        }
        return n ? s / n : 0;
    };
    const double ac0 = correlation(0) + eps;
    double swingBest = -1, swingOffset = L / 2;
    for (double d = L / 2; d <= 0.75 * L; d += 1.0) {
        const double s = VibeGridMeanAt(env, winLen, L, p, d);
        if (s > swingBest) {
            swingBest = s;
            swingOffset = d;
        }
    }

    const double tempo = std::log2(bpm / 120.0);
    const double offbeat = VibeGridMeanAt(env, winLen, L, p, L / 2) / (on + eps);
    const double spread = std::sqrt(var) / (on + eps);
    const double ac2 = correlation(2) / ac0, ac4 = correlation(4) / ac0;
    const double features[kPickerFeatureCount] = {
        std::log(sum + 1e-9),                  // the grid's envelope sum
        std::log((double)gridCount),           // its beat count
        tempo,
        tempo * tempo,
        std::log(std::max(combRatio, 1e-3)),   // the harmonic comb score, over the best's
        offbeat,                               // half a beat on, over the beats
        VibeGridMeanAt(env, winLen, L, p, L / 4) / (on + eps),
        VibeGridMeanAt(env, winLen, L, p, 3 * L / 4) / (on + eps),
        swingOffset / L - 0.5,                 // where the strongest offbeat falls
        swingBest / (on + eps),                // and its strength
        spread,                                // the beats' coefficient of variation
        correlation(1) / ac0,                  // beat-to-beat correlation at 1, 2, and 4
        ac2,
        ac4,
        std::log(onsetsPerSecond + 0.1) * tempo,
        offbeat * tempo,
        ac4 * tempo,
        ac2 * tempo,
        spread * tempo,
    };
    std::copy(features, features + kPickerFeatureCount, f);
}

// What pass 2 hands to passes 3 and 4: the harmonic comb score over the lag
// range, the range itself, and the strongest lag in it.
struct VibeBPMComb {
    std::vector<float> score;
    int minLag = 0;
    int maxLag = 0;
    int bestLag = 0;
};

// The passes, declared so finish: can read top-down. Every one of them is
// pure: state in, numbers out, no ivar written.
// A candidate's period after the phase comb, the picker's score for it, and
// its grid's phase in the comb's window.
struct VibeScoredLag {
    double score;
    double lag;
    size_t phase;
};

// How many tempos finishRanked answers, and how far apart they must be.
static const size_t kMaxRankedTempos = 5;
static const double kRankedTempoSpacing = 0.04;

@interface AudioBPMAnalyzer ()
- (std::vector<float>)detrendedEnvelopeWithFPS:(double)fps;
- (BOOL)buildCombScore:(VibeBPMComb *)comb
         fromDetrended:(const std::vector<float> &)detrended
                   fps:(double)fps;
- (std::vector<int>)candidateLagsFromComb:(const VibeBPMComb &)comb;
- (void)buildPhaseEnvelopesFrom:(const float *)env
                         length:(size_t)winLen
                           wide:(std::vector<double> &)envWide
                          exact:(std::vector<double> &)envExact;
- (std::vector<VibeScoredLag>)scoredLagsByPhaseCombForCandidates:(const std::vector<int> &)candidates
                                                            comb:(const VibeBPMComb &)comb
                                                         envWide:(const std::vector<double> &)envWide
                                                        envExact:(const std::vector<double> &)envExact
                                                       winLength:(size_t)winLen
                                                             fps:(double)fps;
- (double)refinedLag:(double)lag
   withExactEnvelope:(const std::vector<double> &)envExact
           winLength:(size_t)winLen;
@end

@implementation AudioBPMAnalyzer {
    NSMutableArray<NSArray<NSNumber *> *> *_weighedCandidates;
    double _firstBeatTime;
    double _sampleRate;  // the analyzed rate, after any decimation
    FFTSetup _fftSetup;

    // Decimation, when the file's rate is twice the family's or more: the
    // factor, the filter, and the input it has not yet consumed, which keeps
    // the filter's history across appends.
    NSUInteger _decimation;
    std::vector<float> _decimationFilter;
    std::vector<float> _decimationInput;
    std::vector<float> _decimated;

    // The tail of earlier buffers, from the next frame's first sample on. Only
    // the frames straddling a buffer boundary are read out of it, so it holds
    // fewer than kFrameSize floats between calls and twice that within one.
    std::vector<float> _pending;
    // Scratch, reused across frames.
    std::vector<float> _window;      // Hann coefficients
    std::vector<float> _windowed;    // windowed frame
    std::vector<float> _magnitudes;  // current frame magnitude spectrum
    std::vector<float> _prevMagnitudes;
    std::vector<float> _binDelta;    // per-bin magnitude change since the last frame
    std::vector<float> _splitReal;
    std::vector<float> _splitImag;

    // One float per hop: about 2.5 MB per hour at 44.1 kHz.
    std::vector<float> _onsetEnvelope;
}

- (instancetype)initWithSampleRate:(double)sampleRate {
    self = [super init];
    if (self) {
        _firstBeatTime = -1;
        _decimation = 1;
        while (sampleRate / (double)(_decimation * 2) >= kDecimatedMinRate) {
            _decimation *= 2;
        }
        _sampleRate = sampleRate / (double)_decimation;
        if (_decimation > 1) {
            NSUInteger taps = kDecimationTapsPerFactor * _decimation + 1;
            _decimationFilter.resize(taps);
            const double cutoff = 0.9 * 0.5 / (double)_decimation; // cycles per input sample
            const double center = (double)(taps - 1) / 2.0;
            double sum = 0;
            for (NSUInteger i = 0; i < taps; i++) {
                double x = (double)i - center;
                double sinc = x == 0 ? 2.0 * cutoff : std::sin(2.0 * M_PI * cutoff * x) / (M_PI * x);
                double w = 0.42 - 0.5 * std::cos(2.0 * M_PI * (double)i / (double)(taps - 1))
                        + 0.08 * std::cos(4.0 * M_PI * (double)i / (double)(taps - 1));
                _decimationFilter[i] = (float)(sinc * w);
                sum += sinc * w;
            }
            for (float &tap : _decimationFilter) {
                tap = (float)(tap / sum);
            }
            _decimationInput.reserve(taps + 65536);
        }
        _fftSetup = vDSP_create_fftsetup(kLog2FrameSize, kFFTRadix2);
        _pending.reserve(kFrameSize * 2);
        _window.resize(kFrameSize);
        vDSP_hann_window(_window.data(), kFrameSize, vDSP_HANN_NORM);
        _windowed.resize(kFrameSize);
        _magnitudes.assign(kFrameSize / 2, 0.0f);
        _prevMagnitudes.assign(kFrameSize / 2, 0.0f);
        _binDelta.resize(kFrameSize / 2);
        _splitReal.resize(kFrameSize / 2);
        _splitImag.resize(kFrameSize / 2);
    }
    return self;
}

- (void)dealloc {
    if (_fftSetup) {
        vDSP_destroy_fftsetup(_fftSetup);
    }
}

- (void)appendMonoSamples:(const float *)samples frameCount:(NSUInteger)frameCount {
    if (!_fftSetup || frameCount == 0) {
        return;
    }
    // Already mono. A waveform loader downmixes each decode buffer once and
    // shares it with its chunker.
    if (_decimation > 1) {
        const size_t taps = _decimationFilter.size();
        const size_t held = _decimationInput.size();
        _decimationInput.resize(held + frameCount);
        memcpy(_decimationInput.data() + held, samples, frameCount * sizeof(float));
        const size_t available = _decimationInput.size();
        if (available < taps) {
            return;
        }
        const size_t outputs = (available - taps) / _decimation + 1;
        _decimated.resize(outputs);
        vDSP_desamp(_decimationInput.data(), (vDSP_Stride)_decimation, _decimationFilter.data(),
                    _decimated.data(), outputs, taps);
        const size_t consumed = outputs * _decimation;
        memmove(_decimationInput.data(), _decimationInput.data() + consumed, (available - consumed) * sizeof(float));
        _decimationInput.resize(available - consumed);
        samples = _decimated.data();
        frameCount = outputs;
    }
    VibeAnalysisFrameStream(_pending, samples, frameCount, kFrameSize, kHopSize,
                            [self](const float *frame) { [self processFrame:frame]; });
}

- (void)processFrame:(const float *)frame {
    vDSP_vmul(frame, 1, _window.data(), 1, _windowed.data(), 1, kFrameSize);

    DSPSplitComplex split = { _splitReal.data(), _splitImag.data() };
    vDSP_ctoz((const DSPComplex *)_windowed.data(), 2, &split, 1, kFrameSize / 2);
    vDSP_fft_zrip(_fftSetup, &split, 1, kLog2FrameSize, kFFTDirection_Forward);

    // The power spectrum. Bin 0 holds DC and Nyquist packed together, so zero
    // it: neither drives onsets. The magnitudes are squared rather than
    // linear, because energy weighting keeps the envelope driven by the kick
    // and snare hits that mark the beat. With linear magnitudes a broadband
    // transient such as hi-hat noise sums across every bin and drowns out a
    // concentrated low-frequency kick many times its energy.
    split.imagp[0] = 0;
    split.realp[0] = 0;
    vDSP_zvmags(&split, 1, _magnitudes.data(), 1, kFrameSize / 2);

    // Spectral flux: the half-wave-rectified magnitude increase since the last
    // frame, summed across bins. Increases in energy mark onsets, and
    // decreases, which are note tails, are ignored. Summing the changes and
    // their magnitudes gives twice that rectified sum, which keeps the whole
    // reduction inside vDSP: a per-bin loop costs several times the FFT, its
    // branch unpredictable and its single accumulator serialized on float-add
    // latency.
    vDSP_vsub(_prevMagnitudes.data(), 1, _magnitudes.data(), 1, _binDelta.data(), 1, kFrameSize / 2);
    float signedSum = 0, absSum = 0;
    vDSP_sve(_binDelta.data() + 1, 1, &signedSum, kFrameSize / 2 - 1);
    vDSP_svemg(_binDelta.data() + 1, 1, &absSum, kFrameSize / 2 - 1);
    float flux = 0.5f * (signedSum + absSum);
    if (!std::isfinite(flux)) {
        flux = 0; // corrupt decode (NaN/Inf samples) — drop the frame's onset
    }
    _onsetEnvelope.push_back(flux);
    std::swap(_magnitudes, _prevMagnitudes);
}

// Tempo, in six passes, each its own method below and each named for what it
// answers. In order: flatten the envelope to onset spikes, find the lags whose
// harmonics line up, list that lag's whole metrical family, ask which family
// member's grid actually lands on the onsets, refine that period against the
// envelope without a tolerance window, and then, on a track longer than the
// comb's window, against more of the track (VibeFitTempoLine).
//
// Every early return is a refusal to guess. No tempo at all beats a wrong one,
// because an app may act on the tempo, as with skips by the bar.
- (float)finish {
    return [self finishRanked].firstObject.floatValue;
}

- (NSArray<NSArray<NSNumber *> *> *)weighedCandidates {
    return [_weighedCandidates copy] ?: @[];
}

// The beat at envelope sample `index`, in seconds of the input, carried back
// by whole periods of `lag` envelope samples to within one beat of 0. An
// envelope sample is timed at its frame's center, where the flux between two
// frames peaks. A decimated file's samples are late by the filter's center.
- (double)firstBeatTimeOfPhase:(size_t)index lag:(double)lag {
    const double inputRate = _sampleRate * (double)_decimation;
    const double filterDelay = _decimation > 1 ? (double)(_decimationFilter.size() - 1) / 2.0 / inputRate : 0.0;
    const double beat = ((double)index * kHopSize + kFrameSize / 2) / _sampleRate + filterDelay;
    const double period = lag * kHopSize / _sampleRate;
    return beat - std::floor(beat / period) * period;
}

- (NSArray<NSNumber *> *)finishRanked {
    _weighedCandidates = [NSMutableArray array];
    _firstBeatTime = -1;
    const double fps = _sampleRate / (double)kHopSize; // envelope samples/sec
    const size_t n = _onsetEnvelope.size();
    if (_sampleRate <= 0 || n < (size_t)(kMinAnalysisSeconds * fps)) {
        return @[];
    }

    std::vector<float> detrended = [self detrendedEnvelopeWithFPS:fps];

    VibeBPMComb comb;
    if (![self buildCombScore:&comb fromDetrended:detrended fps:fps]) {
        return @[];
    }

    std::vector<int> candidates = [self candidateLagsFromComb:comb];

    // The phase comb is scored over a bounded window, because a fixed grid
    // over many minutes magnifies any period error, and real music's tempo
    // wobble, into cumulative drift that walks the grid off the onsets.
    const size_t winLen = std::min(n, (size_t)(40.0 * fps));
    const float *env = detrended.data() + (n - winLen) / 2;
    std::vector<double> envWide, envExact;
    [self buildPhaseEnvelopesFrom:env length:winLen wide:envWide exact:envExact];

    std::vector<VibeScoredLag> scored = [self scoredLagsByPhaseCombForCandidates:candidates
                                                                            comb:comb
                                                                         envWide:envWide
                                                                        envExact:envExact
                                                                       winLength:winLen
                                                                             fps:fps];
    // Each tempo is refined on its own, so an alternative an app offers is
    // as precise as the winner. A lag within the spacing of a likelier one
    // is the same tempo found twice.
    NSMutableArray<NSNumber *> *ranked = [NSMutableArray array];
    std::vector<double> kept;
    for (const VibeScoredLag &candidate : scored) {
        bool repeated = false;
        for (double lag : kept) {
            repeated = repeated || std::fabs(candidate.lag - lag) <= kRankedTempoSpacing * lag;
        }
        if (repeated) {
            continue;
        }
        kept.push_back(candidate.lag);
        double lag = [self refinedLag:candidate.lag withExactEnvelope:envExact winLength:winLen];
        double bpm = 60.0 * fps / lag;
        if (n > winLen) {
            const VibeTempoLine line = VibeWidenedTempoLine(detrended, fps,
                    {lag, (double)((n - winLen) / 2 + candidate.phase), (double)winLen});
            lag = line.lag;
            bpm = VibeSnappedBPM(60.0 * fps / lag, line.span / fps);
        }
        [ranked addObject:@((float)bpm)];
        if (kept.size() == 1) {
            _firstBeatTime = [self firstBeatTimeOfPhase:(n - winLen) / 2 + candidate.phase lag:lag];
        }
        if (kept.size() == kMaxRankedTempos) {
            break;
        }
    }
    return ranked;
}

#pragma mark - Pass 1: flatten to onset spikes

// Detrends the onset envelope and half-wave rectifies it, leaving only the
// transient spikes every later pass reads.
- (std::vector<float>)detrendedEnvelopeWithFPS:(double)fps {
    const size_t n = _onsetEnvelope.size();
    // Detrend by subtracting a moving average of about 0.5 seconds and
    // half-wave rectifying, which leaves only transient onset spikes. Slow
    // loudness swells otherwise dominate the autocorrelation with a huge
    // low-lag ramp.
    const size_t meanWin = (size_t)(fps * 0.5);
    std::vector<float> detrended(n);
    {
        std::vector<double> cumsum(n + 1, 0.0);
        for (size_t i = 0; i < n; i++) {
            cumsum[i + 1] = cumsum[i] + _onsetEnvelope[i];
        }
        for (size_t i = 0; i < n; i++) {
            size_t lo = i > meanWin / 2 ? i - meanWin / 2 : 0;
            size_t hi = std::min(n, i + meanWin / 2 + 1);
            float localMean = (float)((cumsum[hi] - cumsum[lo]) / (double)(hi - lo));
            float v = _onsetEnvelope[i] - localMean;
            detrended[i] = v > 0 ? v : 0;
        }
    }
    return detrended;
}

#pragma mark - Pass 2: which lags have harmonics

// Autocorrelation plus the harmonic comb, and the confidence gate on the
// result. NO means there is no periodicity worth reporting, and the caller
// must answer 0.
- (BOOL)buildCombScore:(VibeBPMComb *)comb
         fromDetrended:(const std::vector<float> &)detrended
                   fps:(double)fps {
    const size_t n = detrended.size();
    // Autocorrelation over lags covering 60-200 BPM plus the comb's harmonic
    // reach, normalized by overlap length so that long lags are not penalized.
    const int minLag = std::max(1, (int)std::floor(60.0 * fps / kMaxBPM));
    const int maxLag = (int)std::ceil(60.0 * fps / kMinBPM);
    const int maxCombLag = maxLag * kCombHarmonics;
    if ((size_t)maxCombLag + 1 >= n) {
        return NO;
    }
    std::vector<float> ac(maxCombLag + 1, 0.0f);
    for (int lag = minLag; lag <= maxCombLag; lag++) {
        // The comb reads lag, 2*lag and 3*lag for lag in [minLag, maxLag]:
        // past maxLag only the multiples of 2 or 3 are read.
        if (lag > maxLag && lag % 2 != 0 && lag % 3 != 0) {
            continue;
        }
        float sum = 0;
        vDSP_dotpr(detrended.data(), 1, detrended.data() + lag, 1, &sum, n - (size_t)lag);
        ac[lag] = sum / (float)(n - (size_t)lag);
    }

    // The harmonic comb score rewards the lag whose multiples also align with
    // the envelope. It narrows the field but cannot by itself separate a tempo
    // from its metrical relatives, 2:1 and 3:2, on a dense 8th-note grid. The
    // time-domain phase comb below settles those.
    std::vector<float> score(maxLag + 1, 0.0f);
    double totalScore = 0;
    for (int lag = minLag; lag <= maxLag; lag++) {
        // maxCombLag is kCombHarmonics, 3, times maxLag, so 2*lag and 3*lag
        // always fit in ac[].
        float s = ac[lag] + 0.5f * ac[2 * lag] + 0.33f * ac[3 * lag];
        score[lag] = s;
        totalScore += s;
    }
    // The strongest local maximum. A score still rising at the range's edge is
    // not a maximum. It is usually a tempo past the range, whose relatives
    // inside it the candidates still list.
    int bestLag = 0;
    for (int lag = minLag + 1; lag < maxLag; lag++) {
        if (score[lag] >= score[lag - 1] && score[lag] >= score[lag + 1] &&
            (bestLag == 0 || score[lag] > score[bestLag])) {
            bestLag = lag;
        }
    }
    if (bestLag == 0) {
        return NO;
    }

    // Confidence. A real tempo shows up as a prominent peak, whereas a flat
    // score curve means there is no periodicity worth reporting.
    float meanScore = (float)(totalScore / (double)(maxLag - minLag + 1));
    if (meanScore <= 0 || score[bestLag] < kMinConfidence * meanScore) {
        return NO;
    }

    comb->minLag = minLag;
    comb->maxLag = maxLag;
    comb->bestLag = bestLag;
    comb->score = std::move(score);
    return YES;
}

#pragma mark - Pass 3: the whole metrical family

// The comb score's local maxima, strongest first, plus each top candidate's
// metrical relatives.
- (std::vector<int>)candidateLagsFromComb:(const VibeBPMComb &)comb {
    const int minLag = comb.minLag, maxLag = comb.maxLag, bestLag = comb.bestLag;
    const std::vector<float> &score = comb.score;
    // Keep the strongest local maxima before adding their metrical relatives.
    std::vector<int> candidates;
    for (int lag = minLag + 1; lag < maxLag; lag++) {
        if (score[lag] >= score[lag - 1] && score[lag] >= score[lag + 1] &&
            score[lag] >= 0.4f * score[bestLag]) {
            candidates.push_back(lag);
        }
    }
    std::sort(candidates.begin(), candidates.end(),
              [&](int a, int b) { return score[a] > score[b]; });
    if (candidates.size() > 6) {
        candidates.resize(6);
    }

    // The comb can leave the true tempo out of the local-maximum list
    // entirely. Alternating beat emphasis — a kick against a kick and clap on
    // 2 and 4 — makes the two-beat lag dominate while the one-beat lag never
    // even peaks. Add each top candidate's metrical relatives, so that the
    // phase comb below judges the whole family rather than only the lags
    // autocorrelation happened to favor.
    {
        const size_t seedCount = std::min(candidates.size(), (size_t)3);
        const double factors[] = {0.5, 2.0, 2.0 / 3.0, 1.5};
        std::vector<int> relatives;
        for (size_t i = 0; i < seedCount; i++) {
            for (double f : factors) {
                int rel = (int)llround((double)candidates[i] * f);
                if (rel < minLag + 1 || rel > maxLag - 1) {
                    continue;
                }
                bool dup = false;
                for (int existing : candidates) {
                    if (std::abs(existing - rel) <= 2) { dup = true; break; }
                }
                for (int existing : relatives) {
                    if (std::abs(existing - rel) <= 2) { dup = true; break; }
                }
                if (!dup) {
                    relatives.push_back(rel);
                }
            }
        }
        candidates.insert(candidates.end(), relatives.begin(), relatives.end());
    }
    return candidates;
}

#pragma mark - Pass 4: which grid lands on the onsets

// The two envelopes the phase sweeps read, in double because their sums are.
// The coarse one carries the ±1-sample neighborhood maximum that absorbs onset
// jitter, taken once here rather than per candidate per lag and per phase. Its
// last element is never addressed: a beat is only scored when the sample after
// it is in the window too.
- (void)buildPhaseEnvelopesFrom:(const float *)env
                         length:(size_t)winLen
                           wide:(std::vector<double> &)envWide
                          exact:(std::vector<double> &)envExact {
    envWide.assign(winLen, 0.0);
    envExact.resize(winLen);
    {
        std::vector<float> pairMax(winLen), wide(winLen);
        vDSP_vmax(env, 1, env + 1, 1, pairMax.data(), 1, winLen - 1);
        wide[0] = pairMax[0];
        vDSP_vmax(pairMax.data() + 1, 1, env, 1, wide.data() + 1, 1, winLen - 2);
        vDSP_vspdp(wide.data(), 1, envWide.data(), 1, winLen - 1);
        vDSP_vspdp(env, 1, envExact.data(), 1, winLen);
    }
}

// The best-aligned grid of each candidate, scored by the picker, highest
// first. Empty when none of them scores.
- (std::vector<VibeScoredLag>)scoredLagsByPhaseCombForCandidates:(const std::vector<int> &)candidates
                                                            comb:(const VibeBPMComb &)comb
                                                         envWide:(const std::vector<double> &)envWide
                                                        envExact:(const std::vector<double> &)envExact
                                                       winLength:(size_t)winLen
                                                             fps:(double)fps {
    // The time-domain phase comb. For each candidate, find the grid that lands
    // on the most onset energy. Unlike autocorrelation, this sees which grid
    // actually lands on the strong onsets: a 3:2 error alternates beats and
    // offbeats, giving a weak sum. The picker then weighs each grid's sum
    // against what falls between its beats, which settles half against double.
    //
    // The bounded window it is scored over, and why, is at the call site.
    std::vector<double> phaseScores;
    const std::vector<float> &score = comb.score;

    // Onsets per second: the peaks of the exact envelope that stand a
    // standard deviation above the coarse one's mean.
    double mean = 0, meanSquare = 0;
    for (size_t i = 0; i < winLen; i++) {
        mean += envWide[i];
        meanSquare += envWide[i] * envWide[i];
    }
    mean /= (double)winLen;
    const double threshold = mean + std::sqrt(std::max(0.0, meanSquare / (double)winLen - mean * mean));
    size_t peaks = 0;
    for (size_t i = 1; i + 1 < winLen; i++) {
        if (envExact[i] > envExact[i - 1] && envExact[i] >= envExact[i + 1] && envExact[i] > threshold) {
            peaks++;
        }
    }
    const double onsetsPerSecond = (double)peaks / ((double)winLen / fps);

    std::vector<VibeScoredLag> scored;
    for (int cLag : candidates) {
        // Parabolic refinement on the comb score seeds the fractional period.
        float y0 = score[cLag - 1], y1 = score[cLag], y2 = score[cLag + 1];
        float denom = y0 - 2 * y1 + y2;
        float offset = denom != 0 ? 0.5f * (y0 - y2) / denom : 0;
        if (offset > 0.5f || offset < -0.5f) {
            offset = 0;
        }
        double seedLag = (double)cLag + offset;

        // Refine the period against the envelope itself. A lag off by even
        // 0.2% drifts a full sample every few beats, enough to walk a
        // 40-second grid off the roughly one-sample-wide onset spikes and hand
        // the win to a slower relative that drifts proportionally less. The
        // neighborhood maximum of ±1 at each position absorbs the residual
        // jitter.
        double bestSum = 0;
        double bestLagF = seedLag;
        size_t bestPhase = 0;
        // A band of ±1.0 covers both the drift refinement and the rounding
        // error of the synthesized relative seeds, since a half-lag seed can
        // start about 0.75 off.
        for (double L = seedLag - 1.0; L <= seedLag + 1.0001; L += 0.03) {
            if (L < 2) {
                continue;
            }
            size_t phase = 0;
            double phaseBest = VibeCombPhaseBest(envWide.data(), winLen, L, phaseScores, &phase);
            if (phaseBest > bestSum) {
                bestSum = phaseBest;
                bestLagF = L;
                bestPhase = phase;
            }
        }

        size_t gridCount = (size_t)((double)winLen / bestLagF);
        if (gridCount < 4 || bestSum <= 0) {
            continue;
        }
        double features[kPickerFeatureCount];
        VibePickerFeatures(envWide.data(), winLen, bestLagF, (double)bestPhase, bestSum, gridCount,
                           score[cLag] / score[comb.bestLag], 60.0 * fps / bestLagF, onsetsPerSecond,
                           features);
        double picked = 0;
        NSMutableArray<NSNumber *> *weighed = [NSMutableArray arrayWithObject:@(60.0 * fps / bestLagF)];
        for (size_t i = 0; i < kPickerFeatureCount; i++) {
            picked += kPickerWeights[i] * features[i];
            [weighed addObject:@(features[i])];
        }
        [_weighedCandidates addObject:weighed];
        scored.push_back({picked, bestLagF, bestPhase});
    }
    // Stable, so a tie goes to the earlier candidate, the stronger comb peak.
    std::stable_sort(scored.begin(), scored.end(),
                     [](const VibeScoredLag &a, const VibeScoredLag &b) { return a.score > b.score; });
    return scored;
}

#pragma mark - Pass 5: refine the period

// The fine pass on the winner. The coarse sweep's ±1-frame neighborhood
// maximum is what makes the phase comb robust to onset jitter, but it also
// flattens the score into a plateau about ±0.05 frames wide around the true
// period, and the coarse winner lands anywhere on it, roughly ±0.1 BPM at 120.
// So re-score a narrow band around the winner with linearly interpolated
// envelope samples and no tolerance window: exact sampling turns any period
// error into real accumulated drift off the onset blobs, and the score then
// peaks at the true period rather than plateauing. The blobs themselves are
// about two frames wide, because spectral flux spreads each transient across
// overlapping frames, and that supplies all the jitter tolerance this final
// ±0.09-frame band still needs. Only the period is refined: an integer phase
// offset shifts every sampled beat equally and cannot bias the slope.
- (double)refinedLag:(double)lag
   withExactEnvelope:(const std::vector<double> &)envExact
           winLength:(size_t)winLen {
    std::vector<double> phaseScores;
    double bestSum = -1;
    double refined = lag;
    for (double L = lag - 0.09; L <= lag + 0.0901; L += 0.005) {
        if (L < 2) {
            continue;
        }
        double phaseBest = VibeCombPhaseBestInterpolated(envExact.data(), winLen, L, phaseScores);
        if (phaseBest > bestSum) {
            bestSum = phaseBest;
            refined = L;
        }
    }
    return refined;
}

// The tempos outside which a genre's track is read at the octave back into
// them. Measured on GiantSteps' Beatport genres, GTZAN, and a '90s hip-hop
// folder: each bound only corrects octave slips there. A range a genre
// "should" sit in broke more than it fixed, since annotations mark drum and
// bass at 87 and hip-hop at 134.
typedef struct {
    float slowest;
    float fastest;
} VibeGenreTempoBounds;

static const VibeGenreTempoBounds kVibeGenreAnyTempo = {0, INFINITY};

// TRAP: a genre tag is free text: "Hip-Hop/Rap", "R& B", "Drum'n'Bass",
// "funk-r-and-b". It is matched on its words, with "&", "+", and a lone or
// quoted "n" read as "and". A short alias must be a whole word, so "rap"
// never matches "Trap".
static VibeGenreTempoBounds VibeGenreTempoBoundsForGenre(NSString *genre) {
    if (genre.length == 0) {
        return kVibeGenreAnyTempo;
    }
    NSString *text = genre.lowercaseString;
    for (NSString *joiner in @[@"&", @"+", @"'n'", @"’n’", @"`n`"]) {
        text = [text stringByReplacingOccurrencesOfString:joiner withString:@" and "];
    }
    NSMutableArray<NSString *> *words = [NSMutableArray array];
    for (NSString *word in [text componentsSeparatedByCharactersInSet:NSCharacterSet.alphanumericCharacterSet.invertedSet]) {
        if (word.length > 0) {
            [words addObject:[word isEqualToString:@"n"] ? @"and" : word];
        }
    }
    NSString *spaced = [NSString stringWithFormat:@" %@ ", [words componentsJoinedByString:@" "]];
    NSString *squashed = [words componentsJoinedByString:@""];
    BOOL (^has)(NSArray<NSString *> *, NSArray<NSString *> *) = ^BOOL(NSArray *parts, NSArray *wholeWords) {
        for (NSString *part in parts) {
            if ([squashed containsString:part]) {
                return YES;
            }
        }
        for (NSString *word in wholeWords) {
            if ([spaced containsString:[NSString stringWithFormat:@" %@ ", word]]) {
                return YES;
            }
        }
        return NO;
    };
    // First match wins. Hard dance and dubstep come before techno and house
    // so their names take no bound.
    if (has(@[@"drumandbass", @"dnb", @"dandb"], @[@"jungle"])) {
        return (VibeGenreTempoBounds){120, INFINITY};
    }
    if (has(@[@"hardcore", @"harddance", @"hardstyle", @"gabber", @"hardtechno", @"dubstep"], @[])) {
        return kVibeGenreAnyTempo;
    }
    if (has(@[@"trance", @"techno", @"house"], @[@"garage", @"ukg"])) {
        return (VibeGenreTempoBounds){95, INFINITY};
    }
    if (has(@[@"hiphop", @"boombap", @"rnb", @"rhythmandblues", @"neosoul"], @[@"rap", @"r and b", @"soul"])) {
        return (VibeGenreTempoBounds){0, 150};
    }
    return kVibeGenreAnyTempo;
}

// Each genre's bounds, parsed once. An app can apply the rule to every row
// of a sort, where a library holds a few hundred genres, and the parse costs
// about 10 µs. Emptied when full, so odd tags can't grow it.
static VibeGenreTempoBounds VibeCachedGenreTempoBounds(NSString *genre) {
    static os_unfair_lock lock = OS_UNFAIR_LOCK_INIT;
    static NSMutableDictionary<NSString *, NSValue *> *cache;
    static const NSUInteger kMostGenres = 4096;
    VibeGenreTempoBounds bounds;
    os_unfair_lock_lock(&lock);
    NSValue *known = cache[genre];
    os_unfair_lock_unlock(&lock);
    if (known) {
        [known getValue:&bounds size:sizeof bounds];
        return bounds;
    }
    bounds = VibeGenreTempoBoundsForGenre(genre);
    NSValue *value = [NSValue valueWithBytes:&bounds objCType:@encode(VibeGenreTempoBounds)];
    NSString *key = [genre copy];
    os_unfair_lock_lock(&lock);
    if (!cache || cache.count >= kMostGenres) {
        cache = [NSMutableDictionary dictionary];
    }
    cache[key] = value;
    os_unfair_lock_unlock(&lock);
    return bounds;
}

+ (float)tempo:(float)tempo atOctaveForGenre:(NSString *)genre {
    if (genre.length == 0) {
        return tempo;
    }
    VibeGenreTempoBounds bounds = VibeCachedGenreTempoBounds(genre);
    if (tempo > bounds.fastest) {
        return tempo / 2;
    }
    if (tempo > 0 && tempo < bounds.slowest) {
        return tempo * 2;
    }
    return tempo;
}

@end
