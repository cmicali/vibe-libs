//
//  AudioKeyAnalyzer.mm
//  vibe-libs
//

#import "AudioKeyAnalyzer.h"
#import "AnalysisFramerMath.h"
#import <Accelerate/Accelerate.h>
#import <simd/simd.h>
#include <vector>
#include <cmath>

// The band that votes: the 72 semitones from A1 to G sharp 7. Below it the FFT
// bins pack too many semitones each and kick drums dominate. Above it there is
// little tonal energy left and cymbal noise smears every pitch class evenly.
static const int kLowestNote = 33;  // A1, 55 Hz
static const int kOctaves = 6;
static const double kMinBandHz = 55.0;
static const double kMaxBandHz = 3520.0;

// A bin only votes when it sits within this many cents of a semitone center.
// The complement is FFT leakage and inharmonic content, which would smear the
// chroma floor upward and dilute the profile correlation.
static const double kMaxCentsFromSemitone = 35.0;

// The tuning estimate. A peak of the track's mean spectrum counts when it
// stands this many times above the median of the bins around it. Broadband
// energy has no such peaks, and a mean over every bin reads it as in tune.
static const double kTuningPeakRatio = 1.5;
static const size_t kTuningMedianReach = 25;
static const double kTuningMinHz = 110.0;
static const size_t kTuningMinPeaks = 3;
// The peaks' agreement, from 0 for none to 1 for all. Below it the track is
// read as in tune.
static const double kTuningMinAgreement = 0.2;
// A track nearer than this to equal temperament is read as in tune.
static const double kTuningMinCents = 10.0;

// Half a semitone, as a ratio: how far the outermost notes reach past their
// centers, and the most a track can be out of tune.
static const double kHalfSemitone = 1.0293022366434921;

// Below this much accumulated audio the chroma is a handful of frames and one
// sustained chord can pass for a key.
static const double kMinAnalysisSeconds = 3.0;

// The confidence gate: the winning profile correlation. Tonal music
// correlates far above this; drum loops, noise and speech sit below it.
static const double kMinCorrelation = 0.55;

// How much of a peak's energy is credited to the fundamentals it could be a
// harmonic of, rather than to its own pitch class alone. A peak may be the
// 3rd harmonic of the note a fifth below it, or the 5th harmonic of the note
// a major third below; the latter is why unweighted chroma drifts major,
// since every note manufactures its own major third. The 3rd-harmonic share
// is this weight, the 5th-harmonic share its square. 0 disables it.
static const double kHarmonicWeight = 0.5;

// Key profiles, indexed by interval above the tonic. Sha'ath's EDM-tuned
// revision of the Krumhansl-Schmuckler probe-tone profiles ("Estimation of
// key in digital music recordings", 2011) — numeric constants from the
// published thesis, chosen because dance music's sparse harmony flattens the
// classical profiles' minor-mode assumptions.
static const double kMajorProfile[12] =
        {6.6, 2.0, 3.5, 2.3, 4.6, 4.0, 2.5, 5.2, 2.4, 3.7, 2.3, 3.4};
static const double kMinorProfile[12] =
        {6.5, 2.7, 3.5, 5.4, 2.6, 3.5, 2.5, 5.2, 4.0, 2.7, 4.3, 3.2};

// Pearson correlation of a 12-bin chroma against a profile rotated so that
// `tonic` lines up with profile index 0.
static double VibeChromaCorrelation(const double *chroma, const double *profile, int tonic) {
    double meanC = 0, meanP = 0;
    for (int i = 0; i < 12; i++) {
        meanC += chroma[i];
        meanP += profile[i];
    }
    meanC /= 12.0;
    meanP /= 12.0;
    double num = 0, denC = 0, denP = 0;
    for (int i = 0; i < 12; i++) {
        double c = chroma[(tonic + i) % 12] - meanC;
        double p = profile[i] - meanP;
        num += c * p;
        denC += c * c;
        denP += p * p;
    }
    double den = std::sqrt(denC * denP);
    return den > 0 ? num / den : 0;
}

// What each note adds to a key's score, by mode, octave from A1, and interval
// above the tonic. A note counts as the square root of its energy, as a share of
// the mean note's. The same note is different evidence in the bass and two
// octaves up, which one chroma for all octaves loses. The correlation weighs 1.
// Fitted by Vibe's fit-key-weights.py on half of GiantSteps, half of GTZAN, and
// plain chords (this piece's AGENTS.md).
static const double kNoteWeights[2][kOctaves][12] = {
    {
        {0.0727, -0.0380, 0.0059, -0.0077, 0.0196, 0.0158, -0.0062, 0.0184, -0.0029, -0.0358, -0.0215, -0.0203},
        {0.0996, -0.0393, 0.0001, -0.0448, 0.0335, 0.0160, -0.0376, 0.0590, 0.0023, -0.0524, -0.0273, -0.0092},
        {0.1018, -0.0380, -0.0037, 0.0068, 0.0657, 0.0084, -0.0481, 0.0331, 0.0208, -0.0625, -0.0579, -0.0264},
        {0.0852, -0.0679, 0.0395, -0.0037, 0.0518, -0.0078, -0.0516, 0.0416, -0.0138, -0.0033, -0.0619, -0.0081},
        {0.0193, -0.0347, 0.0333, -0.0281, 0.0515, -0.0459, -0.0289, 0.0393, -0.0241, 0.0125, -0.0158, 0.0215},
        {-0.0109, -0.0066, 0.0314, -0.0165, 0.0510, -0.0174, -0.0085, -0.0050, -0.0022, -0.0198, -0.0056, 0.0099},
    },
    {
        {0.0797, 0.0742, -0.0228, -0.0211, -0.0011, -0.0005, -0.0221, -0.0627, 0.0032, -0.0036, -0.0393, 0.0161},
        {0.0836, 0.0456, -0.0683, -0.0140, -0.0154, -0.0320, 0.0043, 0.0485, -0.0206, -0.0181, -0.0105, -0.0031},
        {0.1076, 0.0062, -0.0023, 0.0379, 0.0088, -0.0509, 0.0343, 0.0160, -0.0654, -0.0614, -0.0283, -0.0025},
        {0.0393, 0.0273, -0.0224, 0.0678, 0.0378, -0.0522, 0.0342, -0.0127, -0.0844, -0.0359, -0.0081, 0.0091},
        {-0.0077, -0.0138, -0.0339, 0.0539, 0.0039, -0.0428, -0.0002, 0.0031, -0.0252, -0.0171, 0.0266, 0.0531},
        {-0.0683, -0.0158, -0.0220, -0.0063, 0.0372, 0.0180, 0.0281, -0.0218, -0.0219, 0.0243, 0.0176, 0.0309},
    },
};
static const double kMinorBias = 0.2537;

// Each pitch class's energy, with its share credited to the notes it could be
// a harmonic of: a fifth below is pc - 7, and a major third below pc - 4,
// both mod 12. Spreading a pitch class's whole energy at once is the same sum
// as spreading each bin's.
static void VibeCreditHarmonics(const double *raw, double *chroma) {
    for (int pc = 0; pc < 12; pc++) {
        chroma[pc] = raw[pc] + kHarmonicWeight * raw[(pc + 7) % 12]
                + kHarmonicWeight * kHarmonicWeight * raw[(pc + 4) % 12];
    }
}

// How much a bin at `hz` votes for its nearest note, counted from A1, or 0
// outside the band and between semitones.
static double VibeNoteWeight(double hz, int *note) {
    const double midi = 69.0 + 12.0 * std::log2(hz / 440.0);
    const double nearest = std::round(midi);
    const double cents = std::fabs(midi - nearest) * 100.0;
    *note = (int)nearest - kLowestNote;
    return *note >= 0 && *note < 12 * kOctaves && cents <= kMaxCentsFromSemitone ? 1.0 - cents / 50.0 : 0;
}

@implementation AudioKeyAnalyzer {
    double _sampleRate;
    vDSP_DFT_Setup _dftSetup;
    NSUInteger _frameSize;
    NSUInteger _hopSize;

    // Mono samples not yet consumed by a full analysis frame. Only the frames
    // straddling a buffer boundary are read out of it, so it holds fewer than
    // _frameSize floats between calls and twice that within one.
    std::vector<float> _pending;
    // Scratch, reused across frames.
    std::vector<float> _window;      // Hann coefficients
    std::vector<float> _magnitudes;  // the band's magnitudes
    std::vector<float> _splitReal;
    std::vector<float> _splitImag;

    NSUInteger _bandFirst;
    NSUInteger _bandCount;
    std::vector<float> _binWeight;  // 0 outside the band and between semitones

    // The band's spectrum, summed over the track, each frame scaled to one vote.
    std::vector<double> _spectrum;
    double _tuningCents;
    double _notes[kOctaves][12];  // by octave from A1, and pitch class from C
    NSUInteger _framesAccumulated;
}

- (instancetype)initWithSampleRate:(double)sampleRate {
    self = [super init];
    if (self) {
        _sampleRate = sampleRate;
        if (sampleRate <= 0) {
            return self; // finish() reports none; appends are ignored
        }
        // A ~0.75-second frame regardless of sample rate, so the bin spacing
        // in Hz — what separates neighboring semitones down at A1 — does not
        // degrade for 88.2/96k files.
        double bins = 0.74 * sampleRate;
        int log2FrameSize = (int)std::lround(std::log2(bins));
        log2FrameSize = std::max(13, std::min(17, log2FrameSize));
        _frameSize = (NSUInteger)1 << log2FrameSize;
        _hopSize = _frameSize / 2;
        _dftSetup = vDSP_DFT_zrop_CreateSetup(NULL, _frameSize, vDSP_DFT_FORWARD);
        if (!_dftSetup) {
            return self; // finish() reports none; appends are ignored
        }
        _pending.reserve(_frameSize * 2);
        _window.resize(_frameSize);
        vDSP_hann_window(_window.data(), _frameSize, vDSP_HANN_NORM);
        _splitReal.resize(_frameSize / 2);
        _splitImag.resize(_frameSize / 2);

        const double binHz = sampleRate / (double)_frameSize;
        // Keep absolute FFT bin indices, but omit the unused high frequencies.
        // Both edges leave room for a track half a semitone out of tune.
        const double reach = kHalfSemitone * kHalfSemitone;
        const NSUInteger end = (NSUInteger)std::min((double)(_frameSize / 2),
                                                    std::ceil(kMaxBandHz * reach / binHz) + 1);
        _bandFirst = std::max((NSUInteger)1, (NSUInteger)std::floor(kMinBandHz / reach / binHz));
        if (end <= _bandFirst) {
            return self; // a rate too low to hold the band
        }
        _bandCount = end - _bandFirst;
        _magnitudes.assign(end, 0.0f);
        _spectrum.assign(end, 0.0);
        _binWeight.assign(end, 0.0f);
        for (NSUInteger k = _bandFirst; k < end; k++) {
            int note;
            _binWeight[k] = (float)VibeNoteWeight(k * binHz, &note);
        }
    }
    return self;
}

- (void)dealloc {
    if (_dftSetup) {
        vDSP_DFT_DestroySetup(_dftSetup);
    }
}

- (double)tuningCents {
    return _tuningCents;
}

- (NSArray<NSNumber *> *)noteEnergies {
    NSMutableArray<NSNumber *> *energies = [NSMutableArray array];
    for (const auto &octave : _notes) {
        for (double energy : octave) {
            [energies addObject:@(energy)];
        }
    }
    return energies;
}

- (void)appendMonoSamples:(const float *)samples frameCount:(NSUInteger)frameCount {
    if (!_dftSetup || _bandCount == 0 || frameCount == 0) {
        return;
    }
    VibeAnalysisFrameStream(_pending, samples, frameCount, _frameSize, _hopSize,
                            [self](const float *frame) { [self processFrame:frame]; });
}

- (void)processFrame:(const float *)frame {
    // The real DFT takes even and odd samples in separate arrays.
    // Apply the window while splitting to avoid a full frame of scratch.
    DSPSplitComplex split = { _splitReal.data(), _splitImag.data() };
    const float *window = _window.data();
    // Frame sizes are powers of two. The input can be unaligned.
    const NSUInteger size = _frameSize;
#pragma clang loop unroll_count(4)
    for (NSUInteger i = 0; i < size; i += 8) {
        simd_float8 samples, weights;
        memcpy(&samples, frame + i, sizeof(samples));
        memcpy(&weights, window + i, sizeof(weights));
        simd_float8 values = samples * weights;
        simd_float4 even = values.even, odd = values.odd;
        memcpy(split.realp + i / 2, &even, sizeof(even));
        memcpy(split.imagp + i / 2, &odd, sizeof(odd));
    }
    // vDSP_DFT beats vDSP_fft_zrip by about a third at this frame size, where
    // for the BPM analyzer's 1024-point frames it loses; the crossover is why
    // the two analyzers do not use the same call.
    vDSP_DFT_Execute(_dftSetup, split.realp, split.imagp, split.realp, split.imagp);

    // Only the band's magnitudes are ever read, and it is a sixth of the
    // spectrum, so the square root runs over that slice alone. Bin 0, where DC
    // and Nyquist arrive packed together, is below the band and never voted.
    DSPSplitComplex band = { split.realp + _bandFirst, split.imagp + _bandFirst };
    vDSP_zvabs(&band, 1, _magnitudes.data() + _bandFirst, 1, _bandCount);

    // Each frame casts one equally weighted vote, normalized so a loud passage
    // counts no more than a quiet one. Deliberately linear: log-compressing
    // here was measurably worse across the whole compression range, and
    // compressing the raw magnitudes makes the compression depend on level,
    // the opposite of the intent.
    float total = 0;
    vDSP_dotpr(_magnitudes.data() + _bandFirst, 1, _binWeight.data() + _bandFirst, 1, &total, _bandCount);
    if (total <= 0 || !std::isfinite(total)) {
        return; // silence, or a corrupt decode — no vote
    }
    const double vote = 1.0 / total;
    for (size_t k = _bandFirst; k < _spectrum.size(); k++) {
        _spectrum[k] += _magnitudes[k] * vote;
    }
    _framesAccumulated++;
}

// How far the track sits from equal temperament at A 440, in cents, or 0 when
// its peaks don't agree. The mean is circular, since 50 cents sharp of one
// semitone is 50 flat of the next.
- (double)estimatedTuningCents {
    const double binHz = _sampleRate / (double)_frameSize;
    const size_t reach = kTuningMedianReach;
    const size_t first = std::max((size_t)_bandFirst + reach, (size_t)(kTuningMinHz / binHz));
    double x = 0, y = 0, weight = 0;
    size_t peaks = 0;
    std::vector<double> around(2 * reach + 1);
    for (size_t k = first; k + reach < _spectrum.size(); k++) {
        const double before = _spectrum[k - 1], here = _spectrum[k], after = _spectrum[k + 1];
        if (here <= before || here < after) {
            continue;
        }
        // Counting tells whether the peak clears the median. Most don't, and
        // finding the median itself costs far more.
        size_t below = 0;
        for (size_t i = k - reach; i <= k + reach; i++) {
            below += kTuningPeakRatio * _spectrum[i] < here;
        }
        if (below <= reach || before <= 0 || after <= 0) {
            continue;
        }
        std::copy(_spectrum.begin() + (k - reach), _spectrum.begin() + (k + reach + 1), around.begin());
        std::nth_element(around.begin(), around.begin() + reach, around.end());
        const double median = around[reach];
        // A Hann window's peak is close to a parabola in log magnitude.
        const double a = std::log(before), b = std::log(here), c = std::log(after);
        const double offset = 0.5 * (a - c) / (a - 2 * b + c);
        const double semitones = 12 * std::log2((k + offset) * binHz / 440.0);
        const double angle = 2 * M_PI * semitones;
        x += (here - median) * std::cos(angle);
        y += (here - median) * std::sin(angle);
        weight += here - median;
        peaks++;
    }
    if (peaks < kTuningMinPeaks || std::hypot(x, y) < kTuningMinAgreement * weight) {
        return 0;
    }
    return std::atan2(y, x) * 100.0 / (2 * M_PI);
}

- (VibeMusicalKey)finish {
    if (_sampleRate <= 0 || _framesAccumulated == 0) {
        return VibeMusicalKeyNone;
    }
    double seconds = (double)_framesAccumulated * (double)_hopSize / _sampleRate;
    if (seconds < kMinAnalysisSeconds) {
        return VibeMusicalKeyNone;
    }

    // Fold the spectrum onto the notes at the track's own tuning.
    _tuningCents = [self estimatedTuningCents];
    const double cents = std::fabs(_tuningCents) >= kTuningMinCents ? _tuningCents : 0;
    const double binHz = _sampleRate / (double)_frameSize / std::exp2(cents / 1200.0);
    double raw[12] = {0};
    double total = 0;
    for (size_t k = _bandFirst; k < _spectrum.size(); k++) {
        int note;
        const double weight = VibeNoteWeight(k * binHz, &note);
        if (weight > 0) {
            const int pitchClass = (note + kLowestNote) % 12;
            _notes[note / 12][pitchClass] += _spectrum[k] * weight;
            raw[pitchClass] += _spectrum[k] * weight;
            total += _spectrum[k] * weight;
        }
    }
    double chroma[12];
    VibeCreditHarmonics(raw, chroma);

    VibeMusicalKey best = VibeMusicalKeyNone;
    double bestScore = -INFINITY;
    double bestCorrelation = -1;
    for (int tonic = 0; tonic < 12; tonic++) {
        for (int minor = 0; minor <= 1; minor++) {
            const double correlation = VibeChromaCorrelation(chroma, minor ? kMinorProfile : kMajorProfile, tonic);
            double score = correlation + (minor ? kMinorBias : 0);
            for (int octave = 0; octave < kOctaves; octave++) {
                for (int i = 0; i < 12; i++) {
                    score += kNoteWeights[minor][octave][i]
                            * std::sqrt(_notes[octave][(tonic + i) % 12] * 12 * kOctaves / total);
                }
            }
            bestCorrelation = std::max(bestCorrelation, correlation);
            if (score > bestScore) {
                bestScore = score;
                best = VibeMusicalKeyMake(tonic, minor);
            }
        }
    }
    // The gate stays on the correlation, which answers "is this tonal at all".
    // The weights only say which key, once there is one.
    return bestCorrelation >= kMinCorrelation ? best : VibeMusicalKeyNone;
}

@end
