//
//  VibeBeatGridAnalyzerTests.mm
//  vibe-libs
//

#import <XCTest/XCTest.h>
#import "VibeBeatGridAnalyzer.h"
#import "AudioBPMAnalyzer.h"
#import "AnalysisLineMath.h"
#include <vector>
#include <cmath>

static const double kTestRate = 44100.0;

// A drum track. On each beat from `first`, a kick, a low 60 Hz thump, and a
// click, a short 5 kHz burst. Between the beats, a hat, a 7 kHz burst. Each
// at its own level, 0 for none. The kick plays every `kickEvery` beats from
// beat `kickFrom`. Nothing sounds before `silentUntil`.
//
// Bars of `beatsPerBar` beats start on beat `barFrom`, and on every
// `beatsPerBar`th beat either side of it. The first beat of each bar adds
// `accent` to its kick. The second and fourth add a snare, a burst of noise
// with a 200 Hz body, at `snare`.
struct VibeTestDrums {
    double bpm = 128;
    double first = 0.237;
    double seconds = 60;
    double rate = kTestRate;
    double kick = 0.8;
    double click = 0.5;
    double hat = 0;
    long kickEvery = 1;
    long kickFrom = 0;
    double silentUntil = 0;
    long beatsPerBar = 4;
    long barFrom = 0;
    double accent = 0;
    double snare = 0;

    double period() const { return 60.0 / bpm; }
    double timeOfBeat(long n) const { return first + (double)n * period(); }
    long placeOfBeat(long n) const { return ((n - barFrom) % beatsPerBar + beatsPerBar) % beatsPerBar; }

    std::vector<float> render() const {
        const size_t total = (size_t)(rate * seconds);
        std::vector<float> out(total, 0.0f);
        const double p = period();
        for (long n = 0;; n++) {
            const double beat = timeOfBeat(n);
            if (beat >= seconds) {
                break;
            }
            if (beat < silentUntil) {
                continue;
            }
            const bool kicks = n >= kickFrom && (n - kickFrom) % kickEvery == 0;
            const long place = placeOfBeat(n);
            add(out, beat, (kicks ? kick : 0) + (place == 0 ? accent : 0), 60.0, 0.08);
            if (place == 1 || place == 3) {
                addNoise(out, beat, snare, 0.04);
                add(out, beat, snare, 200.0, 0.03);
            }
            add(out, beat, click, 5000.0, 0.004);
            add(out, beat + p / 2, hat, 7000.0, 0.004);
        }
        return out;
    }

    // Noise from a fixed generator, so every render is the same.
    void addNoise(std::vector<float> &out, double at, double level, double decay) const {
        const size_t start = (size_t)std::ceil(at * rate);
        const size_t end = std::min(out.size(), start + (size_t)(decay * 8 * rate));
        uint32_t state = 12345u + (uint32_t)start;
        for (size_t i = start; i < end; i++) {
            state = state * 1664525u + 1013904223u;
            const double t = (double)i / rate - at;
            out[i] += (float)(level * std::exp(-t / decay) * ((double)(state >> 8) / 8388608.0 - 1.0));
        }
    }

    void add(std::vector<float> &out, double at, double level, double hz, double decay) const {
        if (level == 0) {
            return;
        }
        const size_t start = (size_t)std::ceil(at * rate);
        const size_t end = std::min(out.size(), start + (size_t)(decay * 8 * rate));
        for (size_t i = start; i < end; i++) {
            const double t = (double)i / rate - at;
            out[i] += (float)(level * std::exp(-t / decay) * std::sin(2.0 * M_PI * hz * t));
        }
    }
};

static NSArray<VibeBeatGrid *> *VibeTestGrids(const std::vector<float> &audio, const std::vector<size_t> &chunks,
                                               double rate = kTestRate, float *tempo = nullptr) {
    VibeBeatGridAnalyzer *analyzer = [[VibeBeatGridAnalyzer alloc] initWithSampleRate:rate];
    size_t offset = 0, index = 0;
    while (offset < audio.size()) {
        size_t take = std::min(chunks[index++ % chunks.size()], audio.size() - offset);
        [analyzer appendMonoSamples:audio.data() + offset frameCount:take];
        offset += take;
    }
    NSArray<VibeBeatGrid *> *grids = [analyzer finish];
    if (tempo) {
        *tempo = analyzer.tempo;
    }
    return grids;
}

// How far a time is from the nearest beat of a steady grid.
static double VibeTestMiss(double time, double first, double period) {
    double off = std::fmod(time - first, period);
    if (off < 0) {
        off += period;
    }
    return std::min(off, period - off);
}

@interface VibeBeatGridAnalyzerTests : XCTestCase
@end

@implementation VibeBeatGridAnalyzerTests

// The grid lands on the beats to the millisecond, from the first beat to the
// last, and its tempo is the track's.
- (void)testFindsTheBeatsOfASteadyTrack {
    VibeTestDrums drums;
    NSArray<VibeBeatGrid *> *grids = VibeTestGrids(drums.render(), {65536});
    XCTAssertEqual(grids.count, 3u);
    VibeBeatGrid *grid = grids.firstObject;
    XCTAssertEqual(grid.anchors.count, 1u);
    XCTAssertEqualWithAccuracy(grid.finalTempo, drums.bpm, 0.002);
    XCTAssertEqualWithAccuracy([grid timeOfBeat:0], drums.first, 0.002);
    const NSInteger last = (NSInteger)((drums.seconds - drums.first) / drums.period()) - 1;
    XCTAssertEqualWithAccuracy([grid timeOfBeat:last], drums.timeOfBeat(last), 0.002);
    XCTAssertGreaterThan(grid.confidence, 0.8);
}

// Its tempo is exactly what the tempo analyzer answers for the same samples.
- (void)testTempoIsTheTempoAnalyzers {
    std::vector<float> audio = VibeTestDrums().render();
    float tempo = 0;
    VibeTestGrids(audio, {4096}, kTestRate, &tempo);
    AudioBPMAnalyzer *bpm = [[AudioBPMAnalyzer alloc] initWithSampleRate:kTestRate];
    [bpm appendMonoSamples:audio.data() frameCount:audio.size()];
    XCTAssertEqual(tempo, [bpm finish]);
}

// Sizes below, around, and above a millisecond's samples and the tempo
// analyzer's frame. The grids are identical, not merely close.
- (void)testResultIsIndependentOfBufferSizes {
    VibeTestDrums drums;
    drums.seconds = 20;
    drums.hat = 0.3;
    std::vector<float> audio = drums.render();
    NSArray<VibeBeatGrid *> *reference = VibeTestGrids(audio, {audio.size()});
    XCTAssertEqual(reference.count, 3u);
    const std::vector<std::vector<size_t>> chunkings = {
        {1}, {44}, {45}, {255}, {1023}, {1024}, {1025}, {7, 1500, 63, 4096, 1}, {65536},
    };
    for (const std::vector<size_t> &chunks : chunkings) {
        XCTAssertEqualObjects(VibeTestGrids(audio, chunks), reference, @"first chunk size %zu", chunks.front());
    }
}

// A loud hat between the beats is as steady as the kick, so a line fits it as
// well. The low band puts the grid back on the kick.
- (void)testOffbeatHatsLeaveTheGridOnTheKick {
    VibeTestDrums drums;
    drums.click = 0.1;
    drums.hat = 0.6;
    VibeBeatGrid *grid = VibeTestGrids(drums.render(), {65536}).firstObject;
    XCTAssertNotNil(grid);
    XCTAssertLessThan(VibeTestMiss([grid timeOfBeat:0], drums.first, drums.period()), 0.003);
    XCTAssertLessThan(VibeTestMiss([grid timeOfBeat:100], drums.first, drums.period()), 0.003);
}

// Half the tempo keeps the beats the kick lands on. Double adds the beats
// halfway between. A kick on every other beat may read at the clicks' tempo
// or at the kicks', so the grid at the kicks' is either the first or half.
- (void)testHalfAndDoubleKeepTheBeats {
    VibeTestDrums drums;
    drums.kickEvery = 2;
    drums.kickFrom = 1;
    NSArray<VibeBeatGrid *> *grids = VibeTestGrids(drums.render(), {65536});
    XCTAssertEqual(grids.count, 3u);
    VibeBeatGrid *grid = grids[0], *half = grids[1], *twice = grids[2];
    XCTAssertEqualWithAccuracy(half.finalTempo, grid.finalTempo / 2, 1e-9);
    XCTAssertEqualWithAccuracy(twice.finalTempo, grid.finalTempo * 2, 1e-9);
    XCTAssertEqual(half.confidence, grid.confidence);
    // Every half-tempo beat is a beat, and every beat is a double-tempo beat.
    const double halfOnGrid = [grid beatAtTime:[half timeOfBeat:0]];
    const double gridOnTwice = [twice beatAtTime:[grid timeOfBeat:0]];
    XCTAssertEqualWithAccuracy(halfOnGrid, std::round(halfOnGrid), 1e-6);
    XCTAssertEqualWithAccuracy(gridOnTwice, std::round(gridOnTwice), 1e-6);
    // The grid at the kicks' tempo has its beats on the kicks.
    VibeBeatGrid *kicks = grid.finalTempo < 100 ? grid : half;
    XCTAssertEqualWithAccuracy(kicks.finalTempo, drums.bpm / 2, 0.01);
    XCTAssertLessThan(VibeTestMiss([kicks timeOfBeat:0], drums.first + drums.period(), 2 * drums.period()), 0.002);
}

// The first kick is 25 ms late, and the high band starts a sixteenth late and
// rings across the kicks. Nothing changes through the track, so only that kick
// says where the bar starts.
- (void)testALateFirstKickLeavesANearbyBeatInPlace {
    VibeTestDrums drums;
    drums.click = 0;
    drums.seconds = 20;
    drums.first = 0.17;
    drums.bpm = 110;
    drums.silentUntil = drums.first + 0.025;
    std::vector<float> audio = drums.render();
    drums.add(audio, drums.silentUntil, drums.kick, 60, 0.08);
    for (long i = 0; drums.timeOfBeat(i) < drums.seconds; i++) {
        drums.addNoise(audio, drums.timeOfBeat(i) + drums.period() / 4, 0.5, 0.4);
    }
    VibeBeatGrid *grid = VibeTestGrids(audio, {4096}).firstObject;
    XCTAssertNotNil(grid);
    XCTAssertEqualWithAccuracy([grid timeOfBeat:0], drums.first, 0.012);
    XCTAssertEqual([grid barBeatOfBeat:0], 0);
}

// The middle runs a little slower and starts late. Fitting only
// around it first can put both ends of a steady track off the beat.
- (void)checkSlowerMiddleWithStretch:(double)stretch quietPickup:(BOOL)pickup firstKick:(long)firstKick {
    [self checkSlowerMiddleWithStretch:stretch quietPickup:pickup firstKick:firstKick pop:0];
}

// A pop 2 ms in, before the first kick: a 5 kHz burst, or one loud sample.
- (void)checkSlowerMiddleWithStretch:(double)stretch
                         quietPickup:(BOOL)pickup
                           firstKick:(long)firstKick
                                 pop:(int)pop {
    VibeTestDrums drums;
    drums.seconds = 380;
    std::vector<float> audio((size_t)(drums.seconds * drums.rate), 0.0f);
    const size_t popStart = (size_t)(0.002 * drums.rate);
    if (pop == 1) {
        drums.add(audio, 0.002, 0.5, 5000, 0.0003);
    } else if (pop == 2) {
        audio[popStart] = 0.9f;
    }
    if (pickup) {
        drums.add(audio, 0.04, 0.001, 5000, 0.004);
    }
    for (long i = firstKick; drums.timeOfBeat(i) < drums.seconds; i++) {
        double at = drums.timeOfBeat(i);
        const double gap = at - drums.seconds / 2;
        if (std::fabs(gap) < 12) {
            at += stretch * gap + 0.09;
        }
        const double level = (pickup || firstKick > 0) && (i / 32) % 2 ? 0.15 : 1;
        drums.add(audio, at, level * 0.4, 60, 0.08);
        drums.add(audio, at, level * 0.3, 5000, 0.004);
    }
    VibeBeatGrid *grid = VibeTestGrids(audio, {4096}).firstObject;
    XCTAssertNotNil(grid);
    XCTAssertEqualWithAccuracy(grid.finalTempo, drums.bpm, 0.01);
    XCTAssertEqualWithAccuracy([grid timeOfBeat:0], drums.first, 0.002);
    XCTAssertEqualWithAccuracy([grid timeOfBeat:800], drums.timeOfBeat(800), 0.002);
    XCTAssertEqual([grid barBeatOfBeat:0], 0);
}

- (void)testASlowerMiddleLeavesBothEndsOnTheBeat {
    [self checkSlowerMiddleWithStretch:0.003 quietPickup:NO firstKick:0];
}

// A pop before the music is not where the music comes in. The grid still
// starts at the first kick.
- (void)testAPopBeforeTheMusicLeavesTheGrid {
    for (int pop : {1, 2}) {
        [self checkSlowerMiddleWithStretch:0.003 quietPickup:NO firstKick:0 pop:pop];
    }
}

// A faint sound precedes the first kick. Every eight bars the level
// changes at beat one, confirming the timing of that kick.
- (void)testAQuietPickupLeavesTheGrid {
    [self checkSlowerMiddleWithStretch:0.0025 quietPickup:YES firstKick:0];
}

// The first two bars are silent. The changes every eight bars still fall on
// the bar.
- (void)testALateEntranceLeavesTheGrid {
    [self checkSlowerMiddleWithStretch:0.003 quietPickup:NO firstKick:8];
}

// Every four bars the drums switch between loud and quiet. A loud hat
// can pull the beat a sixteenth late. A loud second kick can move just
// the bar. In both cases the sections still start on the first kick.
- (void)testSectionChangesConfirmTheOpeningKick {
    VibeTestDrums drums;
    drums.seconds = 366;
    for (bool hat : {false, true}) {
        std::vector<float> audio((size_t)(drums.seconds * drums.rate), 0.0f);
        for (long i = 0; drums.timeOfBeat(i) < drums.seconds; i++) {
            const double level = (i / 16) % 2 ? 0.1 : 1;
            const double at = drums.timeOfBeat(i);
            drums.add(audio, at, level * 0.4, 60, 0.08);
            drums.add(audio, at, level * 0.3, 5000, 0.004);
            if (hat) {
                drums.add(audio, at + drums.period() / 4, level, 7000, 0.004);
            } else if (i % 4 == 1) {
                drums.add(audio, at, level * 0.6, 90, 0.05);
            }
        }
        VibeBeatGrid *grid = VibeTestGrids(audio, {4096}).firstObject;
        XCTAssertNotNil(grid);
        XCTAssertEqualWithAccuracy(grid.finalTempo, drums.bpm, 0.01);
        XCTAssertEqualWithAccuracy([grid timeOfBeat:0], drums.first, 0.002);
        XCTAssertEqualWithAccuracy([grid timeOfBeat:256], drums.timeOfBeat(256), 0.002);
        XCTAssertEqual([grid barBeatOfBeat:0], 0);
        XCTAssertGreaterThanOrEqual(grid.barConfidence, 0.5);
    }
}

// The fit through the rest of the track puts beat one 15 ms before zero,
// with or without a kick at zero. The grid keeps one anchor, on the first
// beat at or after zero, and that beat is the bar's second. A second anchor
// reads as a tempo change to an app.
- (void)testADownbeatJustBeforeZeroKeepsOneAnchor {
    VibeTestDrums drums;
    drums.seconds = 264;
    drums.first = -0.015;
    for (long start : {0, 1}) {
        std::vector<float> audio((size_t)(drums.seconds * drums.rate), 0.0f);
        for (long i = start; drums.timeOfBeat(i) < drums.seconds; i++) {
            const double level = (i / 32) % 2 ? 0.1 : 1;
            const double at = i == 0 ? 0 : drums.timeOfBeat(i);
            drums.add(audio, at, level * 0.4, 60, 0.08);
            drums.add(audio, at, level * 0.3, 5000, 0.004);
            if (i % 4 == 0) {
                drums.add(audio, at, level * 0.5, 90, 0.05);
            }
        }
        NSArray<VibeBeatGrid *> *grids = VibeTestGrids(audio, {4096});
        XCTAssertEqual(grids.count, 3u);
        for (VibeBeatGrid *each in grids) {
            XCTAssertEqual(each.anchors.count, 1u);
        }
        VibeBeatGrid *grid = grids.firstObject;
        XCTAssertEqualWithAccuracy(grid.finalTempo, drums.bpm, 0.01);
        XCTAssertEqualWithAccuracy([grid timeOfBeat:0], drums.timeOfBeat(1), 0.002);
        XCTAssertEqual([grid barBeatOfBeat:0], 1);
        XCTAssertEqualWithAccuracy([grid timeOfBeat:399], drums.timeOfBeat(400), 0.002);
        XCTAssertEqual([grid barBeatOfBeat:399], 0);
    }
}

// The music comes in a beat before the bar, and the loudest kick falls two
// beats before it. The section changes still find the bar.
- (void)testSectionChangesKeepTheBeatsWhenThePickupHasTheLoudestKick {
    VibeTestDrums drums;
    drums.seconds = 264;
    std::vector<float> audio((size_t)(drums.seconds * drums.rate), 0.0f);
    for (long i = 1; drums.timeOfBeat(i) < drums.seconds; i++) {
        const double level = ((i + 30) / 32) % 2 ? 1 : 0.1;
        const double at = drums.timeOfBeat(i);
        drums.add(audio, at, level * 0.4, 60, 0.08);
        drums.add(audio, at, level * 0.3, 5000, 0.004);
        if (i % 4 == 0) {
            drums.add(audio, at, level * 0.8, 90, 0.05);
        }
    }
    VibeBeatGrid *grid = VibeTestGrids(audio, {4096}).firstObject;
    XCTAssertNotNil(grid);
    XCTAssertEqualWithAccuracy(grid.finalTempo, drums.bpm, 0.01);
    XCTAssertEqualWithAccuracy([grid timeOfBeat:0], drums.first, 0.002);
    XCTAssertEqual([grid barBeatOfBeat:0], 2);
    XCTAssertEqualWithAccuracy([grid timeOfBeat:2], drums.timeOfBeat(2), 0.002);
    XCTAssertEqual([grid barBeatOfBeat:2], 0);
}

// Each hat has a brief bass attack louder than the kick. The kick
// lasts longer, and the section changes fall on it after a faint pickup.
- (void)testSustainedKicksOutweighShortOffbeatBassAttacks {
    // Just over the long path's 96 bars, and well over.
    for (double seconds : {204.0, 264.0}) {
        VibeTestDrums drums;
        drums.seconds = seconds;
        drums.first = 0.12;
        std::vector<float> audio((size_t)(drums.seconds * drums.rate), 0.0f);
        drums.add(audio, 0.02, 0.002, 6000, 0.004);
        for (long i = 0; drums.timeOfBeat(i) < drums.seconds; i++) {
            const double level = (i / 32) % 2 ? 0.1 : 1;
            const double at = drums.timeOfBeat(i);
            const double offbeat = at + drums.period() / 2;
            drums.add(audio, at, level * 0.32, 60, 0.08);
            drums.add(audio, offbeat, level * 0.8, 7000, 0.004);
            drums.add(audio, offbeat, level * 0.45, 90, 0.015);
        }
        VibeBeatGrid *grid = VibeTestGrids(audio, {4096}).firstObject;
        XCTAssertNotNil(grid);
        XCTAssertEqualWithAccuracy(grid.finalTempo, drums.bpm, 0.01);
        XCTAssertEqualWithAccuracy([grid timeOfBeat:0], drums.first, 0.002);
        XCTAssertEqual([grid barBeatOfBeat:0], 0);
    }
}

// Where every beat sounds the same, the bar's first beat is where the music
// comes in, after silence. The step out of silence is the change a new part
// makes, so the bar is sure.
- (void)testTheBarStartsWhereTheMusicComesIn {
    VibeTestDrums drums;
    drums.first = 0.09375;
    drums.silentUntil = 1.5;
    VibeBeatGrid *grid = VibeTestGrids(drums.render(), {65536}).firstObject;
    XCTAssertNotNil(grid);
    const NSInteger entry = (NSInteger)std::lround([grid beatAtTime:1.5]);
    XCTAssertEqualWithAccuracy([grid timeOfBeat:entry], 1.5, 0.002);
    XCTAssertEqual([grid barBeatOfBeat:entry], 0);
    XCTAssertEqual([grid barBeatOfBeat:entry + 4], 0);
    XCTAssertEqual([grid barBeatOfBeat:entry + 1], 1);
    XCTAssertGreaterThanOrEqual(grid.barConfidence, 0.5);
}

static VibeTestDrums VibeTestBackbeat(long barFrom) {
    VibeTestDrums drums;
    drums.kick = 0.4;
    drums.accent = 0.6;
    drums.snare = 0.3;
    drums.click = 0.3;
    drums.hat = 0.1;
    drums.barFrom = barFrom;
    return drums;
}

// A four-on-the-floor bar with a snare on its second and fourth beats, and its
// first kick louder. The bar starts on the loud kick wherever the track
// starts in the bar: on its first beat, or one, two, or three beats in.
- (void)testTheBarStartsOnItsFirstKickWhereverTheTrackStarts {
    for (long shift = 0; shift < 4; shift++) {
        const VibeTestDrums drums = VibeTestBackbeat((4 - shift) % 4);
        VibeBeatGrid *grid = VibeTestGrids(drums.render(), {65536}).firstObject;
        XCTAssertNotNil(grid);
        for (long n : {drums.barFrom, drums.barFrom + 4, drums.barFrom + 40}) {
            const NSInteger beat = (NSInteger)std::lround([grid beatAtTime:drums.timeOfBeat(n)]);
            XCTAssertEqual([grid barBeatOfBeat:beat], 0, @"%ld beats in, beat %ld", shift, n);
        }
        XCTAssertGreaterThanOrEqual(grid.barConfidence, 0.5, @"%ld beats in", shift);
    }
}

// A pop with a low thump, in the silence before a short track and a long one.
// The thump rings in the low band's filter, but it is not where the music
// comes in.
- (void)testAPopWithAThumpBeforeTheMusicLeavesTheBar {
    for (double seconds : {60.0, 264.0}) {
        VibeTestDrums drums;
        drums.seconds = seconds;
        drums.first = 1.4;
        std::vector<float> audio = drums.render();
        drums.add(audio, 0.1, 0.5, 5000, 0.0003);
        drums.add(audio, 0.1, 0.5, 90, 0.004);
        VibeBeatGrid *grid = VibeTestGrids(audio, {4096}).firstObject;
        XCTAssertNotNil(grid);
        const NSInteger entry = (NSInteger)std::lround([grid beatAtTime:drums.first]);
        XCTAssertEqualWithAccuracy([grid timeOfBeat:entry], drums.first, 0.002);
        XCTAssertEqual([grid barBeatOfBeat:entry], 0, @"%.0f s", seconds);
    }
}

// A pickup: one snare hit, the bar's last beat, before the first bar. The
// music comes in on the pickup, but the bar starts on the kick after it.
- (void)testAPickupBeforeTheFirstBarLeavesTheBarOnItsKick {
    VibeTestDrums drums = VibeTestBackbeat(4);
    drums.seconds = 366;
    drums.hat = 0;
    drums.silentUntil = drums.timeOfBeat(3) - 0.01;
    drums.kickFrom = 4;
    VibeBeatGrid *grid = VibeTestGrids(drums.render(), {65536}).firstObject;
    XCTAssertNotNil(grid);
    const NSInteger pickup = (NSInteger)std::lround([grid beatAtTime:drums.timeOfBeat(3)]);
    XCTAssertEqual([grid barBeatOfBeat:pickup], 3);
    XCTAssertEqual([grid barBeatOfBeat:pickup + 1], 0);
}

// A waltz: three beats a bar, its first kick louder. A grid of four beats a
// bar can't hold it, so the bar is marked a guess.
- (void)testAWaltzMarksTheBarAGuess {
    VibeTestDrums drums;
    drums.bpm = 100;
    drums.kick = 0.3;
    drums.accent = 0.6;
    drums.click = 0.3;
    drums.beatsPerBar = 3;
    VibeBeatGrid *grid = VibeTestGrids(drums.render(), {65536}).firstObject;
    XCTAssertNotNil(grid);
    XCTAssertEqualWithAccuracy(grid.finalTempo, drums.bpm, 0.01);
    XCTAssertLessThan(grid.barConfidence, 0.5);
}

// A waltz long enough for the long path, coming in on its bar's second
// beat, with the level changing every eight bars. Its bar stays a guess.
- (void)testALongWaltzStaysAGuess {
    VibeTestDrums drums;
    drums.bpm = 100;
    drums.seconds = 366;
    std::vector<float> audio((size_t)(drums.seconds * drums.rate), 0.0f);
    for (long i = 0; drums.timeOfBeat(i) < drums.seconds; i++) {
        const long beat = i + 1;
        const double level = (beat / 24) % 2 ? 0.15 : 1;
        const double at = drums.timeOfBeat(i);
        drums.add(audio, at, level * (beat % 3 == 0 ? 0.9 : 0.3), 60, 0.08);
        drums.add(audio, at, level * 0.3, 5000, 0.004);
    }
    VibeBeatGrid *grid = VibeTestGrids(audio, {4096}).firstObject;
    XCTAssertNotNil(grid);
    XCTAssertEqualWithAccuracy(grid.finalTempo, drums.bpm, 0.01);
    XCTAssertLessThan(grid.barConfidence, 0.5);
}

// The bar starts where the music comes in, even within the track's first bar,
// where less than a bar of silence comes before it.
- (void)testAnEntranceInTheFirstBarsStartsTheBar {
    for (long beats = 0; beats < 8; beats++) {
        VibeTestDrums drums;
        drums.first = 0.09375;
        drums.silentUntil = drums.timeOfBeat(beats) - 0.01;
        VibeBeatGrid *grid = VibeTestGrids(drums.render(), {65536}).firstObject;
        const NSInteger entry = (NSInteger)std::lround([grid beatAtTime:drums.timeOfBeat(beats)]);
        XCTAssertEqual([grid barBeatOfBeat:entry], 0, @"%ld beats in", beats);
        XCTAssertGreaterThanOrEqual(grid.barConfidence, 0.7, @"%ld beats in", beats);
    }
}

// A bar's pattern from the track's first sample. The level's changes must not
// read the first beats as a new part.
- (void)testALoopFromTheFirstSampleStartsItsBarThere {
    VibeTestDrums drums;
    drums.bpm = 110;
    drums.seconds = 35;
    std::vector<float> audio((size_t)(drums.rate * drums.seconds), 0.0f);
    const double sixteenth = drums.period() / 4;
    for (long i = 0; (double)i * sixteenth < drums.seconds; i++) {
        const double at = (double)i * sixteenth;
        const long place = i % 16;
        if (place == 0 || place == 8 || place == 10) {
            drums.add(audio, at, 0.8, 55, 0.08);
            drums.add(audio, at, 0.3, 4000, 0.004);
        }
        if (place == 4 || place == 12) {
            drums.addNoise(audio, at, 0.5, 0.04);
            drums.add(audio, at, 0.4, 200, 0.03);
        }
        if (i % 2 == 0) {
            drums.addNoise(audio, at, 0.15, 0.01);
        }
    }
    VibeBeatGrid *grid = VibeTestGrids(audio, {65536}).firstObject;
    const NSInteger fourth = (NSInteger)std::lround([grid beatAtTime:4 * drums.period()]);
    XCTAssertEqualWithAccuracy([grid timeOfBeat:fourth], 4 * drums.period(), 0.01);
    XCTAssertEqual([grid barBeatOfBeat:fourth], 0);
}

// Kicks a sixteenth before the second and after the third beat, on a long
// track, where any sixteenth can start the bar. The beats stay under the
// drums.
- (void)testSyncopatedKicksDontMoveALongTracksBeats {
    VibeTestDrums drums;
    drums.bpm = 140;
    drums.first = 0.2;
    drums.seconds = 190;
    std::vector<float> audio((size_t)(drums.rate * drums.seconds), 0.0f);
    const double sixteenth = drums.period() / 4;
    for (long i = 0; drums.first + (double)i * sixteenth < drums.seconds; i++) {
        const double at = drums.first + (double)i * sixteenth;
        const long place = i % 16;
        if (place == 0 || place == 7 || place == 10) {
            drums.add(audio, at, 0.8, 55, 0.08);
            drums.add(audio, at, 0.3, 4000, 0.004);
        }
        if (place == 8) {
            drums.addNoise(audio, at, 0.5, 0.04);
            drums.add(audio, at, 0.4, 200, 0.03);
        }
        if (i % 2 == 0) {
            drums.addNoise(audio, at, 0.15, 0.01);
        }
    }
    VibeBeatGrid *grid = VibeTestGrids(audio, {65536}).firstObject;
    XCTAssertLessThan(VibeTestMiss([grid timeOfBeat:100], drums.first, drums.period()), 0.01);
}

// The middle 10 minutes, where the whole-track line is searched, are 60 dB
// down. The noise around them has more attacks than the line reads.
- (void)testAQuietMiddleKeepsTheTempo {
    VibeTestDrums drums;
    drums.bpm = 120;
    drums.seconds = 900;
    drums.rate = 22050;
    std::vector<float> audio = drums.render();
    for (double at = 0; at < drums.seconds; at += 0.02) {
        drums.addNoise(audio, at, 0.05, 0.003);
    }
    for (size_t i = (size_t)(140 * drums.rate); i < (size_t)(760 * drums.rate); i++) {
        audio[i] *= 0.001f;
    }
    VibeBeatGrid *grid = VibeTestGrids(audio, {65536}, drums.rate).firstObject;
    XCTAssertEqualWithAccuracy(grid.finalTempo, drums.bpm, 0.005);
    XCTAssertLessThan(VibeTestMiss([grid timeOfBeat:1700], drums.first, drums.period()), 0.01);
}

// A live drummer's tempo, 0.06 BPM either way over five minutes. No one line
// holds every beat to a few ms. The grid must still keep them all close.
- (void)testASlowDriftKeepsEveryBeatClose {
    VibeTestDrums drums;
    std::vector<float> audio((size_t)(drums.rate * 300), 0.0f);
    std::vector<double> beats = {0.1};
    while (beats.size() < 595) {
        beats.push_back(beats.back() + 0.5 * (1 + 0.0005 * std::sin(2 * M_PI * (double)beats.size() / 595)));
    }
    for (double beat : beats) {
        drums.add(audio, beat, 0.8, 60, 0.08);
        drums.add(audio, beat, 0.5, 5000, 0.004);
    }
    VibeBeatGrid *grid = VibeTestGrids(audio, {65536}).firstObject;
    double worst = 0;
    for (double beat : beats) {
        worst = std::max(worst, VibeTestMiss(beat, [grid timeOfBeat:0], 60 / grid.finalTempo));
    }
    XCTAssertLessThan(worst, 0.05);
}

// Clicks of a few ms never sound like music coming in, so there is no
// entrance to read. The last one is 5 ms from the file's end, which must not
// stand in for it. Every click is the same, so the bar is a guess.
- (void)testClicksAloneHaveNoEntrance {
    VibeTestDrums drums;
    drums.bpm = 100;
    drums.seconds = 29.505;
    std::vector<float> audio((size_t)(drums.rate * drums.seconds), 0.0f);
    for (double at = 0.1; at < drums.seconds; at += drums.period()) {
        drums.add(audio, at, 0.5, 3000, 0.0005);
    }
    VibeBeatGrid *grid = VibeTestGrids(audio, {65536}).firstObject;
    XCTAssertNotNil(grid);
    XCTAssertLessThan(grid.barConfidence, 0.5);
}

// The half and double grids start their bars where the grid at the tempo
// does, so a switch between them never moves the bar.
- (void)testTheThreeGridsStartTheirBarsTogether {
    VibeTestDrums drums;
    drums.first = 0.09375;
    drums.silentUntil = 1.5;
    NSArray<VibeBeatGrid *> *grids = VibeTestGrids(drums.render(), {65536});
    XCTAssertEqual(grids.count, 3u);
    for (VibeBeatGrid *grid in grids) {
        const NSInteger entry = (NSInteger)std::lround([grid beatAtTime:1.5]);
        XCTAssertEqualWithAccuracy([grid timeOfBeat:entry], 1.5, 0.002, @"%@", grid);
        XCTAssertEqual([grid barBeatOfBeat:entry], 0, @"%@", grid);
    }
}

// Wherever the music comes in, the half grid's bars, each two of the tempo
// grid's, start on a tempo grid's bar, or, when its beats skip that one, on
// the beat before it. So the tempo grid's bar is the half grid's first or
// third beat.
- (void)testTheHalfGridsBarIsAtOrJustBeforeTheTempoGrids {
    for (long shift = 0; shift < 4; shift++) {
        VibeTestDrums drums;
        drums.first = 0.09375;
        drums.silentUntil = drums.timeOfBeat(3 + shift) - 0.01;
        NSArray<VibeBeatGrid *> *grids = VibeTestGrids(drums.render(), {65536});
        XCTAssertEqual(grids.count, 3u);
        VibeBeatGrid *grid = grids[0], *half = grids[1];
        const NSInteger entry = (NSInteger)std::lround([grid beatAtTime:drums.timeOfBeat(3 + shift)]);
        XCTAssertEqual([grid barBeatOfBeat:entry], 0, @"%ld beats in", shift);
        const double barTime = [grid timeOfBeat:entry];
        double halfBeat = [half beatAtTime:barTime];
        if (std::fabs(halfBeat - std::round(halfBeat)) > 0.25) {
            halfBeat = [half beatAtTime:barTime - drums.period()];
        }
        XCTAssertEqual([half barBeatOfBeat:(NSInteger)std::lround(halfBeat)] % 2, 0, @"%ld beats in", shift);
    }
}

// One sample far past full scale counts as silence, so the rest of the track
// still finds its beats.
- (void)testOneHugeSampleLeavesTheBeats {
    VibeTestDrums drums;
    std::vector<float> audio = drums.render();
    audio[audio.size() / 3] = 1e25f;
    audio[audio.size() / 2] = NAN;
    VibeBeatGrid *grid = VibeTestGrids(audio, {65536}).firstObject;
    XCTAssertNotNil(grid);
    XCTAssertEqualWithAccuracy([grid timeOfBeat:0], drums.first, 0.002);
    XCTAssertGreaterThan(grid.confidence, 0.8);
}

// Below a sample a millisecond, a step could hold none. Such a rate finds
// nothing, and a second finish answers nothing.
- (void)testARateUnderAKilohertzOrASecondFinishFindsNothing {
    std::vector<float> audio(5000, 0.5f);
    XCTAssertEqual(VibeTestGrids(audio, {512}, 500).count, 0u);
    VibeBeatGridAnalyzer *analyzer = [[VibeBeatGridAnalyzer alloc] initWithSampleRate:kTestRate];
    std::vector<float> drums = VibeTestDrums().render();
    [analyzer appendMonoSamples:drums.data() frameCount:drums.size()];
    XCTAssertEqual([analyzer finish].count, 3u);
    XCTAssertEqual([analyzer finish].count, 0u);
}

// A file at twice the 44.1/48 kHz family or more is timed in its own samples.
- (void)testHighRatesFindTheSameBeats {
    VibeTestDrums drums;
    drums.rate = 96000;
    drums.seconds = 30;
    VibeBeatGrid *grid = VibeTestGrids(drums.render(), {65536}, drums.rate).firstObject;
    XCTAssertEqualWithAccuracy(grid.finalTempo, drums.bpm, 0.005);
    XCTAssertEqualWithAccuracy([grid timeOfBeat:0], drums.first, 0.002);
}

// A track too short for a tempo has no grid, and the tempo analyzer keeps no
// phase.
- (void)testNoTempoGivesNoGrid {
    VibeTestDrums drums;
    drums.seconds = 4;
    std::vector<float> audio = drums.render();
    float tempo = -1;
    XCTAssertEqual(VibeTestGrids(audio, {4096}, kTestRate, &tempo).count, 0u);
    XCTAssertEqual(tempo, 0.0f);
    AudioBPMAnalyzer *bpm = [[AudioBPMAnalyzer alloc] initWithSampleRate:kTestRate];
    [bpm appendMonoSamples:audio.data() frameCount:audio.size()];
    XCTAssertEqual([bpm finish], 0.0f);
    XCTAssertLessThan(bpm.firstBeatTime, 0.0);
    VibeBeatGridAnalyzer *empty = [[VibeBeatGridAnalyzer alloc] initWithSampleRate:kTestRate];
    XCTAssertEqual([empty finish].count, 0u);
}

#pragma mark - The line through the onsets

// A beat every half second from 0.25 s. Each fifth onset is weak and far off,
// and two strong ones miss. None of them moves the line.
- (void)testTheLineLeavesOutWeakAndStrayOnsets {
    std::vector<VibeBeatOnset> onsets;
    for (int k = 0; k < 100; k++) {
        const bool weak = k % 5 == 0;
        onsets.push_back({(double)k, 0.25 + 0.5 * k + (weak ? 0.1 : 0), weak ? 0.1 : 1.0});
    }
    onsets[41].time += 0.05;
    onsets[98].time -= 0.05;
    VibeGridLine line;
    XCTAssertTrue(VibeFitOnsets(onsets, 8, 0.002, &line));
    XCTAssertEqualWithAccuracy(line.start, 0.25, 1e-9);
    XCTAssertEqualWithAccuracy(line.period, 0.5, 1e-9);
    XCTAssertEqual(onsets.size(), 80u);
    std::vector<VibeBeatOnset> few(onsets.begin(), onsets.begin() + 8);
    XCTAssertFalse(VibeFitOnsets(few, 8, 0.002, &line));
}

#pragma mark - The tempo analyzer's phase

// The tempo analyzer keeps where its winning grid's beats fall: within about
// two of its hops of the click, carried back to the track's first beat.
- (void)testTheTempoAnalyzerKeepsItsPhase {
    for (double rate : {44100.0, 96000.0}) {
        VibeTestDrums drums;
        drums.rate = rate;
        drums.seconds = 30;
        std::vector<float> audio = drums.render();
        AudioBPMAnalyzer *bpm = [[AudioBPMAnalyzer alloc] initWithSampleRate:rate];
        XCTAssertLessThan(bpm.firstBeatTime, 0.0);
        [bpm appendMonoSamples:audio.data() frameCount:audio.size()];
        XCTAssertGreaterThan([bpm finish], 0.0f);
        XCTAssertGreaterThanOrEqual(bpm.firstBeatTime, 0.0);
        XCTAssertLessThan(bpm.firstBeatTime, drums.period());
        XCTAssertLessThan(VibeTestMiss(bpm.firstBeatTime, drums.first, drums.period()), 0.025,
                          @"at %.0f Hz: %.6f", rate, bpm.firstBeatTime);
    }
}

@end
