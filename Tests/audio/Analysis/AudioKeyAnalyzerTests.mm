//
//  AudioKeyAnalyzerTests.mm
//  vibe-libs
//

#import <XCTest/XCTest.h>
#import "AudioKeyAnalyzer+Debug.h"
#include <algorithm>
#include <vector>
#include <cmath>

static const double kTestSampleRate = 44100.0;

// A sustained A minor triad — A3, C4, E4 — over a root-octave bass, which is
// the shape the chromagram and the bass chroma are built for.
static std::vector<float> VibeTestAMinorChord(double seconds) {
    const size_t total = (size_t)(kTestSampleRate * seconds);
    std::vector<float> out(total);
    for (size_t i = 0; i < total; i++) {
        double t = (double)i / kTestSampleRate;
        out[i] = (float)(0.30 * std::sin(2 * M_PI * 220.00 * t) +   // A3
                         0.25 * std::sin(2 * M_PI * 261.63 * t) +   // C4
                         0.20 * std::sin(2 * M_PI * 329.63 * t) +   // E4
                         0.20 * std::sin(2 * M_PI * 110.00 * t));   // A2, the bass
    }
    return out;
}

static VibeMusicalKey VibeTestAnalyzeKey(const std::vector<float> &audio,
                                         const std::vector<size_t> &chunks,
                                         double rate = kTestSampleRate, double *tuningCents = nullptr) {
    AudioKeyAnalyzer *analyzer = [[AudioKeyAnalyzer alloc] initWithSampleRate:rate];
    size_t offset = 0, index = 0;
    while (offset < audio.size()) {
        size_t take = std::min(chunks[index++ % chunks.size()], audio.size() - offset);
        [analyzer appendMonoSamples:audio.data() + offset frameCount:take];
        offset += take;
    }
    const VibeMusicalKey key = [analyzer finish];
    if (tuningCents) {
        *tuningCents = analyzer.tuningCents;
    }
    return key;
}

static std::vector<float> VibeTestChromaticFloor(double seconds) {
    std::vector<float> audio((size_t)(kTestSampleRate * seconds));
    for (size_t i = 0; i < audio.size(); i++) {
        double t = 2 * M_PI * i / kTestSampleRate;
        for (int k = 0; k < 12; k++) {
            audio[i] += 0.03 * std::sin(t * 440 * std::exp2(k / 12.0));
        }
    }
    return audio;
}

@interface AudioKeyAnalyzerTests : XCTestCase
@end

@implementation AudioKeyAnalyzerTests

- (void)testDetectsASustainedMinorTriad {
    std::vector<float> audio = VibeTestAMinorChord(20.0);
    XCTAssertEqual(VibeTestAnalyzeKey(audio, {65536}), VibeMusicalKeyMake(9, 1)); // A minor
}

// The note weights are one set for every tonic, so each key must read alike.
- (void)testEveryTriadReadsAsItsKey {
    for (int tonic = 0; tonic < 12; tonic++) {
        for (int minor = 0; minor <= 1; minor++) {
            const double root = 130.81 * std::exp2(tonic / 12.0);
            const double third = root * std::exp2((minor ? 3 : 4) / 12.0), fifth = root * std::exp2(7 / 12.0);
            std::vector<float> audio((size_t)(kTestSampleRate * 8));
            for (size_t i = 0; i < audio.size(); i++) {
                const double t = 2 * M_PI * i / kTestSampleRate;
                for (int harmonic = 1; harmonic <= 4; harmonic++) {
                    audio[i] += 0.1 / harmonic * (std::sin(t * root * harmonic) + std::sin(t * third * harmonic)
                                                  + std::sin(t * fifth * harmonic) + std::sin(t * root / 2 * harmonic));
                }
            }
            XCTAssertEqual(VibeTestAnalyzeKey(audio, {65536}), VibeMusicalKeyMake(tonic, minor), @"%d %d", tonic, minor);
        }
    }
}

- (void)testMinorThirdAgainstTheRootsFifthHarmonic {
    // A weak A minor triad above a chromatic floor. The fifth harmonic
    // of the bass falls close to C sharp, the competing major third.
    std::vector<float> audio = VibeTestChromaticFloor(5);
    for (size_t i = 0; i < audio.size(); i++) {
        double t = 2 * M_PI * i / kTestSampleRate;
        audio[i] += 0.01 * (3 * std::sin(110 * t) + std::sin(261.63 * t)
                           + 3 * std::sin(329.63 * t) + 2 * std::sin(550 * t));
    }
    XCTAssertEqual(VibeTestAnalyzeKey(audio, {audio.size()}), VibeMusicalKeyMake(9, YES));
    XCTAssertEqual(VibeTestAnalyzeKey(audio, {4096, 7}), VibeMusicalKeyMake(9, YES));
}

- (void)testMovingNotesKeepTheirMajorKey {
    // The notes of a D major sixth chord, one at a time. They average to a
    // weak pattern, which a steady chord would have corrected to B minor.
    const double notes[4] = {146.83, 369.99, 220.0, 246.94};
    const double levels[4] = {0.12, 0.08, 0.08, 0.04};
    std::vector<float> audio = VibeTestChromaticFloor(12);
    for (size_t i = 0; i < audio.size(); i++) {
        int note = (int)(i / (kTestSampleRate * 1.5)) % 4;
        audio[i] += levels[note] * std::sin(2 * M_PI * notes[note] * i / kTestSampleRate);
    }
    XCTAssertEqual(VibeTestAnalyzeKey(audio, {audio.size()}), VibeMusicalKeyMake(2, NO));
    XCTAssertEqual(VibeTestAnalyzeKey(audio, {4096, 7}), VibeMusicalKeyMake(2, NO));
}

- (void)testResultIsIndependentOfBufferSizes {
    std::vector<float> audio = VibeTestAMinorChord(20.0);
    VibeMusicalKey reference = VibeTestAnalyzeKey(audio, {audio.size()});
    XCTAssertNotEqual(reference, VibeMusicalKeyNone);

    const std::vector<std::vector<size_t>> chunkings = {
        {1}, {4096}, {16383}, {16384}, {16385}, {32767}, {32768}, {32769},
        {7, 40000, 63, 4096, 1}, {65536}, {200000},
    };
    for (const std::vector<size_t> &chunks : chunkings) {
        XCTAssertEqual(VibeTestAnalyzeKey(audio, chunks), reference,
                       @"first chunk size %zu", chunks.front());
    }
}

// Telling the analyzer a rate scaled by the detuning plays the audio sharp or
// flat with no resampler in the way.
- (void)testADetunedChordKeepsItsKey {
    std::vector<float> audio = VibeTestAMinorChord(20.0);
    srand48(1);
    for (float &sample : audio) {
        sample += 0.05 * (drand48() - 0.5);
    }
    for (double cents : {-45.0, -30.0, -15.0, 0.0, 15.0, 30.0, 45.0}) {
        for (size_t chunk : {audio.size(), (size_t)4096, (size_t)32769, (size_t)7001}) {
            double tuning = 0;
            XCTAssertEqual(VibeTestAnalyzeKey(audio, {chunk}, kTestSampleRate * std::exp2(cents / 1200), &tuning),
                           VibeMusicalKeyMake(9, 1), @"%g cents, chunk %zu", cents, chunk);
            XCTAssertEqualWithAccuracy(tuning, cents, 2, @"chunk %zu", chunk);
        }
    }
}

- (void)testNoiseReportsNoTuning {
    std::vector<float> audio((size_t)(kTestSampleRate * 20));
    srand48(1);
    for (float &sample : audio) {
        sample = 0.5 * (drand48() - 0.5);
    }
    double tuning = 1;
    VibeTestAnalyzeKey(audio, {audio.size()}, kTestSampleRate, &tuning);
    XCTAssertEqual(tuning, 0);
}

// Vibe's fit-key-weights.py reads the notes in this order.
- (void)testNoteEnergiesRunByOctaveFromA1ThenPitchClassFromC {
    std::vector<float> audio = VibeTestAMinorChord(20.0);
    AudioKeyAnalyzer *analyzer = [[AudioKeyAnalyzer alloc] initWithSampleRate:kTestSampleRate];
    [analyzer appendMonoSamples:audio.data() frameCount:audio.size()];
    [analyzer finish];
    NSArray<NSNumber *> *energies = analyzer.debugNoteEnergies;
    XCTAssertEqual(energies.count, 72u);
    NSNumber *loudest = [energies valueForKeyPath:@"@max.self"];
    XCTAssertEqual([energies indexOfObject:loudest], 2u * 12 + 9); // A3
}

- (void)testUnalignedInputMatchesAlignedInput {
    std::vector<float> audio = VibeTestAMinorChord(10.0);
    std::vector<float> shifted(audio.size() + 1);
    std::copy(audio.begin(), audio.end(), shifted.begin() + 1);
    for (double rate : {8000.0, kTestSampleRate, 96000.0}) {
        AudioKeyAnalyzer *aligned = [[AudioKeyAnalyzer alloc] initWithSampleRate:rate];
        AudioKeyAnalyzer *unaligned = [[AudioKeyAnalyzer alloc] initWithSampleRate:rate];
        [aligned appendMonoSamples:audio.data() frameCount:audio.size()];
        [unaligned appendMonoSamples:shifted.data() + 1 frameCount:audio.size()];
        XCTAssertEqual([aligned finish], [unaligned finish]);
        XCTAssertEqual(aligned.tuningCents, unaligned.tuningCents);
    }
}

- (void)testTooShortAudioReportsNoKey {
    std::vector<float> audio = VibeTestAMinorChord(1.0);
    XCTAssertEqual(VibeTestAnalyzeKey(audio, {4096}), VibeMusicalKeyNone);
}

- (void)testSilenceReportsNoKey {
    std::vector<float> silence(kTestSampleRate * 20, 0.0f);
    XCTAssertEqual(VibeTestAnalyzeKey(silence, {65536}), VibeMusicalKeyNone);
}

- (void)testInvalidSampleRateReportsNoKey {
    AudioKeyAnalyzer *analyzer = [[AudioKeyAnalyzer alloc] initWithSampleRate:0];
    std::vector<float> audio = VibeTestAMinorChord(20.0);
    [analyzer appendMonoSamples:audio.data() frameCount:audio.size()];
    XCTAssertEqual([analyzer finish], VibeMusicalKeyNone);
    XCTAssertEqual(analyzer.tuningCents, 0);
}

@end
