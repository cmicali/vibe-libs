//
//  AudioBPMAnalyzerTests.mm
//  vibe-libs
//

#import <XCTest/XCTest.h>
#import "AudioBPMAnalyzer.h"
#include <vector>
#include <cmath>

// The analyzer frames the stream itself from whatever buffers the decoder
// hands it; a result that depended on the split would make a file's tempo
// depend on its codec's packet size.

static const double kTestSampleRate = 44100.0;

// A click track: one short decaying burst per beat over a quiet tone, which is
// enough onset structure for the envelope and the phase comb. `offbeat` adds a
// click of that relative level halfway between the beats.
static std::vector<float> VibeTestClickTrack(double bpm, double seconds, double rate = kTestSampleRate,
                                             double offbeat = 0.0) {
    const size_t total = (size_t)(rate * seconds);
    const double period = 60.0 / bpm * rate;
    const double scale = kTestSampleRate / rate; // the same sound at any rate
    std::vector<float> out(total);
    for (size_t i = 0; i < total; i++) {
        double sinceBeat = std::fmod((double)i, period);
        double level = 1.0;
        if (sinceBeat >= period / 2) {
            sinceBeat -= period / 2;
            level = offbeat;
        }
        double click = level * std::exp(-sinceBeat * scale / 200.0) * std::sin((double)i * scale * 0.7);
        out[i] = (float)(0.9 * click + 0.05 * std::sin((double)i * scale * 0.03));
    }
    return out;
}

static float VibeTestAnalyze(const std::vector<float> &audio, const std::vector<size_t> &chunks,
                             double rate = kTestSampleRate) {
    AudioBPMAnalyzer *analyzer = [[AudioBPMAnalyzer alloc] initWithSampleRate:rate];
    size_t offset = 0, index = 0;
    while (offset < audio.size()) {
        size_t take = std::min(chunks[index++ % chunks.size()], audio.size() - offset);
        [analyzer appendMonoSamples:audio.data() + offset frameCount:take];
        offset += take;
    }
    return [analyzer finish];
}

@interface AudioBPMAnalyzerTests : XCTestCase
@end

@implementation AudioBPMAnalyzerTests

- (void)testDetectsSteadyClickTrackTempo {
    std::vector<float> audio = VibeTestClickTrack(128.0, 30.0);
    float bpm = VibeTestAnalyze(audio, {65536});
    XCTAssertEqualWithAccuracy(bpm, 128.0f, 1.0f);
}

// Past the phase comb's 40 s, the whole track sets the tempo.
- (void)testALongTrackReadsToAHundredth {
    for (double bpm : {124.7, 130.03, 97.37, 128.0, 92.5}) {
        XCTAssertEqualWithAccuracy(VibeTestAnalyze(VibeTestClickTrack(bpm, 320.0), {65536}), bpm, 0.008, @"%g", bpm);
    }
}

- (void)testALongTrackSnapsOnlyToATempoItsBeatsKeep {
    XCTAssertEqual(VibeTestAnalyze(VibeTestClickTrack(126.0, 320.0), {65536}), 126.0f);
    XCTAssertEqual(VibeTestAnalyze(VibeTestClickTrack(92.5, 320.0), {65536}), 92.5f);
    XCTAssertNotEqual(VibeTestAnalyze(VibeTestClickTrack(130.03, 320.0), {65536}), 130.0f);
    XCTAssertNotEqual(VibeTestAnalyze(VibeTestClickTrack(124.97, 320.0), {65536}), 125.0f);
}

// The tempo changes outside the middle 40 s, which keep their own.
- (void)testAChangingTempoKeepsTheMiddles {
    std::vector<float> audio = VibeTestClickTrack(120.0, 80.0);
    for (double bpm : {126.0, 120.0}) {
        std::vector<float> part = VibeTestClickTrack(bpm, bpm == 126.0 ? 130.0 : 80.0);
        audio.insert(audio.end(), part.begin(), part.end());
    }
    XCTAssertEqualWithAccuracy(VibeTestAnalyze(audio, {65536}), 126.0, 0.05);
}

- (void)testALongTracksTempoIsIndependentOfBufferSizes {
    std::vector<float> audio = VibeTestClickTrack(124.7, 200.0);
    float reference = VibeTestAnalyze(audio, {audio.size()});
    for (const std::vector<size_t> &chunks : std::vector<std::vector<size_t>>{{1023}, {7, 1500, 63, 4096, 1}, {65536}}) {
        XCTAssertEqual(VibeTestAnalyze(audio, chunks), reference, @"first chunk size %zu", chunks.front());
    }
}

// Sizes below, around and above the 1024-sample analysis frame.
- (void)testResultIsIndependentOfBufferSizes {
    std::vector<float> audio = VibeTestClickTrack(128.0, 30.0);
    float reference = VibeTestAnalyze(audio, {audio.size()});
    XCTAssertGreaterThan(reference, 0.0f);

    const std::vector<std::vector<size_t>> chunkings = {
        {1}, {255}, {256}, {257}, {1023}, {1024}, {1025},
        {7, 1500, 63, 4096, 1}, {512, 1}, {65536}, {100000},
    };
    for (const std::vector<size_t> &chunks : chunkings) {
        float bpm = VibeTestAnalyze(audio, chunks);
        XCTAssertEqualWithAccuracy(bpm, reference, 0.001f,
                                   @"first chunk size %zu", chunks.front());
    }
}

// A file at twice the 44.1/48 kHz family or more is decimated first; the
// filter's history crosses appends, so the split still never reaches the result.
- (void)testHighRatesFindTheTempoWhateverTheBufferSizes {
    for (double rate : {96000.0, 192000.0}) {
        std::vector<float> audio = VibeTestClickTrack(128.0, 30.0, rate);
        float reference = VibeTestAnalyze(audio, {audio.size()}, rate);
        XCTAssertEqualWithAccuracy(reference, 128.0f, 1.0f, @"at %.0f Hz", rate);
        for (const std::vector<size_t> &chunks : std::vector<std::vector<size_t>>{{1}, {3, 1025, 64}, {65536}}) {
            XCTAssertEqual(VibeTestAnalyze(audio, chunks, rate), reference, @"at %.0f Hz, first chunk %zu",
                           rate, chunks.front());
        }
    }
}

// The case of slow hip-hop: quieter eighth notes between the beats must not
// double it. Offbeats at half the beats' level, of the same sound, read as an
// accented pattern at twice the tempo, which is a fair reading of that signal.
- (void)testSlowBeatWithOffbeatsReadsAtItsTempo {
    for (double offbeat : {0.0, 0.3}) {
        std::vector<float> audio = VibeTestClickTrack(88.0, 30.0, kTestSampleRate, offbeat);
        XCTAssertEqualWithAccuracy(VibeTestAnalyze(audio, {65536}), 88.0f, 1.0f, @"offbeats at %.1f", offbeat);
    }
}

// A comb score still rising at the edge of the range is no tempo, but the
// half of a tempo past the range is.
- (void)testTempoPastTheRangeReadsAtItsHalf {
    std::vector<float> audio = VibeTestClickTrack(220.0, 30.0);
    XCTAssertEqualWithAccuracy(VibeTestAnalyze(audio, {65536}), 110.0f, 1.0f);
}

// The first is the tempo, and the octave above or below it is among the
// rest, each as precise as the first.
- (void)testRankedTemposLeadWithTheTempoAndOfferItsRelatives {
    std::vector<float> audio = VibeTestClickTrack(88.0, 30.0, kTestSampleRate, 0.3);
    AudioBPMAnalyzer *analyzer = [[AudioBPMAnalyzer alloc] initWithSampleRate:kTestSampleRate];
    [analyzer appendMonoSamples:audio.data() frameCount:audio.size()];
    NSArray<NSNumber *> *ranked = [analyzer finishRanked];

    XCTAssertGreaterThan(ranked.count, 1u);
    XCTAssertLessThanOrEqual(ranked.count, 5u);
    XCTAssertEqualWithAccuracy(ranked[0].floatValue, 88.0f, 0.1f);
    XCTAssertEqual(ranked[0].floatValue, VibeTestAnalyze(audio, {65536}));
    BOOL offersDouble = NO;
    for (NSNumber *tempo in ranked) {
        offersDouble = offersDouble || std::fabs(tempo.floatValue - 176.0f) < 0.2f;
        for (NSNumber *other in ranked) {
            if (other != tempo) {
                XCTAssertGreaterThan(std::fabs(other.floatValue / tempo.floatValue - 1.0f), 0.039f);
            }
        }
    }
    XCTAssertTrue(offersDouble, @"%@", ranked);
}

// Each weighed candidate carries its tempo and every picker feature, and the
// ranked tempos are drawn from them.
- (void)testWeighedCandidatesCarryEachTempoAndItsFeatures {
    std::vector<float> audio = VibeTestClickTrack(88.0, 30.0, kTestSampleRate, 0.3);
    AudioBPMAnalyzer *analyzer = [[AudioBPMAnalyzer alloc] initWithSampleRate:kTestSampleRate];
    XCTAssertEqual(analyzer.weighedCandidates.count, 0u);
    [analyzer appendMonoSamples:audio.data() frameCount:audio.size()];
    NSArray<NSNumber *> *ranked = [analyzer finishRanked];

    NSArray<NSArray<NSNumber *> *> *weighed = analyzer.weighedCandidates;
    XCTAssertGreaterThanOrEqual(weighed.count, ranked.count);
    NSUInteger width = weighed.firstObject.count;
    XCTAssertGreaterThan(width, 1u);
    for (NSArray<NSNumber *> *candidate in weighed) {
        XCTAssertEqual(candidate.count, width);
    }
    for (NSNumber *tempo in ranked) {
        NSUInteger near = [weighed indexOfObjectPassingTest:^BOOL(NSArray<NSNumber *> *c, NSUInteger i, BOOL *stop) {
            return std::fabs(c[0].floatValue / tempo.floatValue - 1.0f) < 0.04f;
        }];
        XCTAssertNotEqual(near, NSNotFound, @"%@", tempo);
    }
}

- (void)testTooShortAudioReportsNoTempo {
    std::vector<float> audio = VibeTestClickTrack(128.0, 4.0);
    XCTAssertEqual(VibeTestAnalyze(audio, {4096}), 0.0f);
}

- (void)testEmptyInputReportsNoTempo {
    AudioBPMAnalyzer *analyzer = [[AudioBPMAnalyzer alloc] initWithSampleRate:kTestSampleRate];
    float silence[512] = {0};
    [analyzer appendMonoSamples:silence frameCount:0];
    XCTAssertEqual([analyzer finish], 0.0f);
}

- (void)testNoTempoRanksNothing {
    std::vector<float> audio = VibeTestClickTrack(128.0, 4.0);
    AudioBPMAnalyzer *analyzer = [[AudioBPMAnalyzer alloc] initWithSampleRate:kTestSampleRate];
    [analyzer appendMonoSamples:audio.data() frameCount:audio.size()];
    XCTAssertEqual([analyzer finishRanked].count, 0u);
}

#pragma mark - Genre octave

- (void)testFastHipHopAndRAndBAreHalvedHoweverTheTagIsWritten {
    for (NSString *genre in @[@"Hip-Hop", @"Hip Hop/Rap", @"Rap & Hip-Hop", @"rap", @"Old School Hip Hop",
                              @"R&B", @"R& B", @"RnB", @"funk-r-and-b", @"R&B/Neo-Soul", @"Soul"]) {
        XCTAssertEqual([AudioBPMAnalyzer tempo:184.0f atOctaveForGenre:genre], 92.0f, @"%@", genre);
    }
}

- (void)testSlowDrumAndBassAndHouseAreDoubled {
    for (NSString *genre in @[@"Drum & Bass", @"Drum'n'Bass", @"drum-and-bass", @"D&B", @"DnB", @"Jungle",
                              @"Intelligent Drum & Bass"]) {
        XCTAssertEqual([AudioBPMAnalyzer tempo:87.0f atOctaveForGenre:genre], 174.0f, @"%@", genre);
    }
    for (NSString *genre in @[@"Deep House", @"tech-house", @"Techno", @"Psy-Trance", @"UK Garage"]) {
        XCTAssertEqual([AudioBPMAnalyzer tempo:64.0f atOctaveForGenre:genre], 128.0f, @"%@", genre);
    }
}

- (void)testATempoInsideItsGenresBoundsIsKept {
    XCTAssertEqual([AudioBPMAnalyzer tempo:134.0f atOctaveForGenre:@"Hip-Hop"], 134.0f);
    XCTAssertEqual([AudioBPMAnalyzer tempo:172.0f atOctaveForGenre:@"Drum & Bass"], 172.0f);
    XCTAssertEqual([AudioBPMAnalyzer tempo:124.0f atOctaveForGenre:@"House"], 124.0f);
}

- (void)testOtherGenresAndLookalikesAreLeftAlone {
    for (NSString *genre in @[@"Trap", @"Pop", @"Other", @"", @"Dubstep", @"Hardcore / Hard Techno", @"Rapture"]) {
        XCTAssertEqual([AudioBPMAnalyzer tempo:184.0f atOctaveForGenre:genre], 184.0f, @"%@", genre);
        XCTAssertEqual([AudioBPMAnalyzer tempo:70.0f atOctaveForGenre:genre], 70.0f, @"%@", genre);
    }
    XCTAssertEqual([AudioBPMAnalyzer tempo:70.0f atOctaveForGenre:nil], 70.0f);
}

- (void)testNoTempoStaysNone {
    XCTAssertEqual([AudioBPMAnalyzer tempo:0.0f atOctaveForGenre:@"Drum & Bass"], 0.0f);
}

// Each genre's parse is kept, and the kept one never changes an answer: not
// for a string changed after its call, and not once more genres than the
// cache keeps have passed through it.
- (void)testAKeptGenreGivesTheSameAnswer {
    NSMutableString *genre = [NSMutableString stringWithString:@"Hip-Hop"];
    XCTAssertEqual([AudioBPMAnalyzer tempo:184.0f atOctaveForGenre:genre], 92.0f);
    [genre setString:@"Pop"];
    XCTAssertEqual([AudioBPMAnalyzer tempo:184.0f atOctaveForGenre:genre], 184.0f);
    XCTAssertEqual([AudioBPMAnalyzer tempo:184.0f atOctaveForGenre:@"Hip-Hop"], 92.0f);
    for (NSUInteger i = 0; i < 5000; i++) {
        NSString *other = [NSString stringWithFormat:@"Genre %lu", (unsigned long)i];
        XCTAssertEqual([AudioBPMAnalyzer tempo:70.0f atOctaveForGenre:other], 70.0f);
    }
    XCTAssertEqual([AudioBPMAnalyzer tempo:87.0f atOctaveForGenre:@"Drum & Bass"], 174.0f);
    XCTAssertEqual([AudioBPMAnalyzer tempo:184.0f atOctaveForGenre:@"Hip-Hop"], 92.0f);
}

@end
