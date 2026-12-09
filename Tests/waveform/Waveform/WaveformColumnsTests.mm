//
//  WaveformColumnsTests.mm
//  vibe-libs
//
//  The column builder over made-up sounds with known answers: a tone in its
//  band, a click in one column, silence, block sizes, sample rates, a long
//  stream, band sets run together and alone, and the property list.
//

#import <XCTest/XCTest.h>

#import "VibeWaveformColumns.h"
#include "WaveformColumns.hpp"

#include <cmath>
#include <cstring>
#include <random>
#include <vector>

using wavecore::ColumnBand;
using wavecore::ColumnBuilder;
using wavecore::ColumnPlanes;
using wavecore::ColumnSpec;

namespace {

std::vector<float> Tone(double hz, double amplitude, double sampleRate, size_t frames) {
    std::vector<float> samples(frames);
    for (size_t i = 0; i < frames; i++) {
        samples[i] = (float)(amplitude * std::sin(2 * M_PI * hz * (double)i / sampleRate));
    }
    return samples;
}

std::vector<float> Noise(size_t frames, uint32_t seed) {
    std::mt19937 random(seed);
    std::uniform_real_distribution<float> uniform(-0.8f, 0.8f);
    std::vector<float> samples(frames);
    for (float &sample : samples) {
        sample = uniform(random);
    }
    return samples;
}

// Below 300 Hz, 250 Hz to 1.2 kHz, and 3 to 9 kHz: bands that overlap and
// leave a gap.
std::vector<ColumnBand> ThreeBands() {
    return {{0, 300, 1}, {250, 1200, 1}, {3000, 9000, 1}};
}

// Steeper bands that meet: below 200 Hz, 200 Hz to 2 kHz, above 2 kHz.
std::vector<ColumnBand> MeetingBands() {
    return {{0, 200, 2}, {200, 2000, 2}, {2000, 0, 2}};
}

ColumnPlanes Build(const ColumnSpec &spec, double sampleRate, const std::vector<float> &samples,
                   const std::vector<size_t> &blocks = {}) {
    ColumnBuilder builder(spec, sampleRate);
    size_t at = 0, next = 0;
    while (at < samples.size()) {
        size_t block = blocks.empty() ? samples.size() : blocks[next++ % blocks.size()];
        block = std::min(block, samples.size() - at);
        builder.append(samples.data() + at, block);
        at += block;
    }
    return builder.finish();
}

template <typename T>
bool SameBits(const std::vector<T> &a, const std::vector<T> &b) {
    return a.size() == b.size() && std::memcmp(a.data(), b.data(), a.size() * sizeof(T)) == 0;
}

bool SamePlanes(const ColumnPlanes &a, const ColumnPlanes &b) {
    if (a.first != b.first || !SameBits(a.frames, b.frames) || !SameBits(a.mixHigh, b.mixHigh)
            || !SameBits(a.mixLow, b.mixLow) || !SameBits(a.lowPass, b.lowPass) || a.bands.size() != b.bands.size()) {
        return false;
    }
    for (size_t i = 0; i < a.bands.size(); i++) {
        if (!SameBits(a.bands[i].peak, b.bands[i].peak) || !SameBits(a.bands[i].mean, b.bands[i].mean)
                || !SameBits(a.bands[i].lead, b.bands[i].lead)) {
            return false;
        }
    }
    return true;
}

// Appends one run of columns to another, as a caller that takes as it
// appends would join them.
void Join(ColumnPlanes &into, const ColumnPlanes &more) {
    auto add = [](auto &a, const auto &b) { a.insert(a.end(), b.begin(), b.end()); };
    add(into.frames, more.frames);
    add(into.mixHigh, more.mixHigh);
    add(into.mixLow, more.mixLow);
    add(into.lowPass, more.lowPass);
    into.bands.resize(more.bands.size());
    for (size_t i = 0; i < more.bands.size(); i++) {
        add(into.bands[i].peak, more.bands[i].peak);
        add(into.bands[i].mean, more.bands[i].mean);
        add(into.bands[i].lead, more.bands[i].lead);
    }
}

float MaxFrom(const std::vector<float> &plane, size_t from) {
    float most = 0;
    for (size_t i = from; i < plane.size(); i++) {
        most = std::max(most, plane[i]);
    }
    return most;
}

float MeanFrom(const std::vector<float> &plane, size_t from) {
    double sum = 0;
    for (size_t i = from; i < plane.size(); i++) {
        sum += plane[i];
    }
    return (float)(sum / (double)(plane.size() - from));
}

}  // namespace

@interface WaveformColumnsTests : XCTestCase
@end

@implementation WaveformColumnsTests

#pragma mark - Bands

// A tone lands in its band and not the others, once the filters settle.
- (void)testAToneLandsInItsBandAndNotTheOthers {
    ColumnSpec spec;
    spec.bandSets = {ThreeBands()};
    struct Case { double hz; size_t band; };
    for (Case c : {Case{80, 0}, Case{600, 1}, Case{5000, 2}}) {
        ColumnPlanes planes = Build(spec, 44100, Tone(c.hz, 0.5, 44100, 44100 * 2));
        XCTAssertEqual(planes.count(), 300u);
        const size_t settled = 30;
        for (size_t band = 0; band < 3; band++) {
            float peak = MaxFrom(planes.bands[band].peak, settled);
            if (band == c.band) {
                XCTAssertEqualWithAccuracy(peak, 0.5f, 0.05f, @"%.0f Hz in its band %zu", c.hz, band);
                XCTAssertGreaterThan(MeanFrom(planes.bands[band].lead, settled), 0.75f,
                                     @"%.0f Hz leads its set", c.hz);
            }
            else {
                XCTAssertLessThan(peak, 0.15f, @"%.0f Hz kept out of band %zu", c.hz, band);
            }
        }
    }
}

// Each set compares only its own bands, and a tone between two of a set's
// bands is measured in neither.
- (void)testAToneInTheGapBetweenBandsIsMeasuredInNone {
    ColumnSpec spec;
    spec.bandSets = {ThreeBands()};
    ColumnPlanes planes = Build(spec, 48000, Tone(2000, 0.5, 48000, 48000));
    // 2 kHz sits between 1.2 kHz and 3 kHz: a 2nd-order edge lets about a
    // third through on each side.
    XCTAssertLessThan(MaxFrom(planes.bands[0].peak, 30), 0.03f);
    XCTAssertLessThan(MaxFrom(planes.bands[1].peak, 30), 0.3f);
    XCTAssertLessThan(MaxFrom(planes.bands[2].peak, 30), 0.3f);
}

// The low-pass measures the mix's low end: a bass tone passes, a high one
// doesn't. The mix keeps both.
- (void)testTheLowPassPassesOnlyTheLowEnd {
    ColumnSpec spec;
    spec.lowPassHz = 150;
    ColumnPlanes low = Build(spec, 44100, Tone(50, 0.5, 44100, 44100));
    ColumnPlanes high = Build(spec, 44100, Tone(3000, 0.5, 44100, 44100));
    XCTAssertEqual(low.lowPass.size(), low.count());
    XCTAssertEqualWithAccuracy(MaxFrom(low.lowPass, 30), 0.5f, 0.05f);
    XCTAssertLessThan(MaxFrom(high.lowPass, 30), 0.005f);
    XCTAssertEqualWithAccuracy(MaxFrom(high.mixHigh, 0), 0.5f, 0.001f);
    XCTAssertTrue(Build(ColumnSpec(), 44100, Tone(50, 0.5, 44100, 4410)).lowPass.empty(), @"none unless asked");
}

#pragma mark - Columns

// A click lands in exactly one column: the one whose frames hold it.
- (void)testAClickLandsInExactlyOneColumn {
    ColumnSpec spec;
    spec.columnsPerSecond = 1000;
    spec.lowPassHz = 150;
    for (int64_t at : {(int64_t)0, (int64_t)44, (int64_t)45, (int64_t)10001, (int64_t)44099}) {
        std::vector<float> samples(44100, 0.0f);
        samples[(size_t)at] = 0.9f;
        ColumnPlanes planes = Build(spec, 44100, samples);
        int64_t column = 0;
        while (ColumnBuilder::ColumnStart(column + 1, 44100, 1000) <= at) {
            column++;
        }
        for (size_t k = 0; k < planes.count(); k++) {
            XCTAssertEqual(planes.mixHigh[k], k == (size_t)column ? 0.9f : 0.0f, @"click at %lld, column %zu", at, k);
            XCTAssertEqual(planes.mixLow[k], 0.0f);
        }
    }
}

// Silence gives zeros everywhere, and a tie leads for no band.
- (void)testSilenceGivesZeros {
    ColumnSpec spec;
    spec.lowPassHz = 150;
    spec.bandSets = {ThreeBands(), MeetingBands()};
    ColumnPlanes planes = Build(spec, 44100, std::vector<float>(44100 * 3, 0.0f));
    XCTAssertEqual(planes.count(), 450u);
    std::vector<float> zeros(planes.count(), 0.0f);
    XCTAssertTrue(SameBits(planes.mixHigh, zeros));
    XCTAssertTrue(SameBits(planes.mixLow, zeros));
    XCTAssertTrue(SameBits(planes.lowPass, zeros));
    for (const ColumnPlanes::Band &band : planes.bands) {
        XCTAssertTrue(SameBits(band.peak, zeros));
        XCTAssertTrue(SameBits(band.mean, zeros));
        XCTAssertTrue(SameBits(band.lead, zeros));
    }
}

// Any block sizes give the same columns, bit for bit, and so does taking
// the columns as they complete.
- (void)testAnyBlockSizesGiveTheSameColumns {
    ColumnSpec spec;
    spec.columnsPerSecond = 150;
    spec.lowPassHz = 150;
    spec.bandSets = {ThreeBands(), MeetingBands()};
    std::vector<float> samples = Noise(44100 * 4 + 123, 7);
    ColumnPlanes whole = Build(spec, 44100, samples);
    XCTAssertEqual(whole.count(), (size_t)std::ceil((44100.0 * 4 + 123) * 150 / 44100));
    for (const std::vector<size_t> &blocks : std::vector<std::vector<size_t>>{
             {1}, {7}, {293, 295}, {294}, {4096}, {65536}, {1, 2000, 3, 65536, 17}}) {
        XCTAssertTrue(SamePlanes(Build(spec, 44100, samples, blocks), whole), @"blocks of %zu", blocks[0]);
    }

    ColumnBuilder builder(spec, 44100);
    ColumnPlanes taken = builder.take();
    for (size_t at = 0; at < samples.size(); at += 1000) {
        builder.append(samples.data() + at, std::min<size_t>(1000, samples.size() - at));
        ColumnPlanes more = builder.take();
        XCTAssertEqual(more.first, (int64_t)taken.count(), @"each take starts where the last ended");
        Join(taken, more);
    }
    Join(taken, builder.finish());
    XCTAssertTrue(SamePlanes(taken, whole));
}

// 44.1 and 48 kHz both give the rate asked for: 294 and 320 frames a column
// at 150 a second.
- (void)testBothRatesGiveTheRateAskedFor {
    ColumnSpec spec;
    for (double rate : {44100.0, 48000.0}) {
        ColumnPlanes planes = Build(spec, rate, std::vector<float>((size_t)rate * 10, 0.25f));
        XCTAssertEqual(planes.count(), 1500u, @"at %.0f Hz", rate);
        for (uint32_t frames : planes.frames) {
            XCTAssertEqual(frames, (uint32_t)(rate / 150));
        }
    }
}

// A rate that doesn't divide the sample rate puts each column's start at the
// first frame at or after its time: 1,000 a second at 44.1 kHz is 44 or 45
// frames a column, 441 every ten. The last column may be short.
- (void)testARateThatDoesNotDivideTheSampleRateKeepsTime {
    ColumnSpec spec;
    spec.columnsPerSecond = 1000;
    ColumnPlanes planes = Build(spec, 44100, std::vector<float>(44100 + 50, 0.1f));
    XCTAssertEqual(planes.count(), 1002u, @"ceil(44,150 × 1000 / 44,100)");
    for (size_t k = 0; k + 10 <= 1000; k += 10) {
        uint32_t ten = 0;
        for (size_t i = k; i < k + 10; i++) {
            XCTAssertTrue(planes.frames[i] == 44 || planes.frames[i] == 45);
            ten += planes.frames[i];
        }
        XCTAssertEqual(ten, 441u);
    }
    XCTAssertEqual(planes.frames[0], 45u, @"frames 0 to 44: the next starts at ceil(44.1)");
    XCTAssertEqual(planes.frames[1000], 45u);
    XCTAssertEqual(planes.frames[1001], 5u, @"the short last column");
}

// An hour at 44.1 kHz, 1,000 columns a second, ends exactly on its last
// column: the starts are counted from frame 0, never summed.
- (void)testALongStreamDoesNotDrift {
    ColumnSpec spec;
    spec.columnsPerSecond = 1000;
    ColumnBuilder builder(spec, 44100);
    std::vector<float> block(65536, 0.0f);
    const int64_t total = 44100LL * 3600;
    int64_t fed = 0;
    uint64_t frames = 0;
    size_t count = 0;
    while (fed < total) {
        size_t n = (size_t)std::min<int64_t>((int64_t)block.size() - (fed % 7), total - fed);
        builder.append(block.data(), n);
        fed += (int64_t)n;
        ColumnPlanes taken = builder.take();
        XCTAssertEqual(taken.first, (int64_t)count);
        for (uint32_t f : taken.frames) {
            frames += f;
        }
        count += taken.count();
    }
    ColumnPlanes last = builder.finish();
    XCTAssertEqual(last.count(), 0u, @"the hour ends on a column's edge");
    XCTAssertEqual(count, 3600000u);
    XCTAssertEqual(frames, (uint64_t)total);
    XCTAssertEqual(ColumnBuilder::ColumnStart(3599999, 44100, 1000), total - 44);
    XCTAssertEqual(ColumnBuilder::ColumnStart(3600000, 44100, 1000), total);
}

// Band sets that overlap, run in one pass, give each set's columns bit for
// bit as it gives them alone.
- (void)testBandSetsTogetherMatchEachAlone {
    std::vector<float> samples = Noise(48000 * 3, 11);
    ColumnSpec together;
    together.columnsPerSecond = 1000;
    together.lowPassHz = 100;
    together.bandSets = {ThreeBands(), MeetingBands(), {{0, 100, 1}, {300, 3000, 1}, {1500, 0, 1}}};
    ColumnPlanes all = Build(together, 48000, samples, {4096});
    size_t offset = 0;
    for (const auto &set : together.bandSets) {
        ColumnSpec alone;
        alone.columnsPerSecond = 1000;
        alone.bandSets = {set};
        ColumnPlanes one = Build(alone, 48000, samples, {333});
        XCTAssertTrue(SameBits(one.frames, all.frames));
        XCTAssertTrue(SameBits(one.mixHigh, all.mixHigh));
        for (size_t b = 0; b < set.size(); b++) {
            XCTAssertTrue(SameBits(one.bands[b].peak, all.bands[offset + b].peak));
            XCTAssertTrue(SameBits(one.bands[b].mean, all.bands[offset + b].mean));
            XCTAssertTrue(SameBits(one.bands[b].lead, all.bands[offset + b].lead));
        }
        offset += set.size();
    }
}

#pragma mark - The Objective-C face

// The face gives the engine's columns, names each band by its set, and
// round-trips them through a property list.
- (void)testTheFaceRoundTripsAsAPropertyList {
    std::vector<float> samples = Noise(44100 * 2 + 7, 3);
    VibeWaveformColumnBuilder *builder = [[VibeWaveformColumnBuilder alloc]
        initWithSampleRate:44100 columnsPerSecond:150 lowPassHz:150
                  bandSets:@[@[[VibeWaveformColumnBand bandFrom:0 to:300], [VibeWaveformColumnBand bandFrom:250 to:1200],
                               [VibeWaveformColumnBand bandFrom:3000 to:9000]],
                             @[[VibeWaveformColumnBand bandFrom:0 to:200 order:2]]]];
    [builder appendMonoSamples:samples.data() frameCount:5000];
    VibeWaveformColumns *first = [builder takeColumns];
    [builder appendMonoSamples:samples.data() + 5000 frameCount:samples.size() - 5000];
    VibeWaveformColumns *rest = [builder finish];
    XCTAssertEqual(first.firstColumn, 0u);
    XCTAssertEqual(first.count, 17u, @"5,000 frames close 17 columns of 294");
    XCTAssertEqual(rest.firstColumn, 17u);
    XCTAssertEqual(first.count + rest.count, 301u);
    XCTAssertEqual(rest.bandSetCount, 2u);
    XCTAssertEqual([rest bandCountInSet:0], 3u);
    XCTAssertEqual([rest bandCountInSet:1], 1u);

    ColumnSpec spec;
    spec.lowPassHz = 150;
    spec.bandSets = {ThreeBands(), {{0, 200, 2}}};
    ColumnPlanes engine = Build(spec, 44100, samples);
    XCTAssertEqual(std::memcmp([rest peakOfBand:0 inSet:1],engine.bands[3].peak.data() + 17, rest.count * sizeof(float)), 0);

    NSDictionary *list = rest.propertyList;
    XCTAssertTrue([NSPropertyListSerialization propertyList:list isValidForFormat:NSPropertyListBinaryFormat_v1_0]);
    VibeWaveformColumns *back = [[VibeWaveformColumns alloc] initWithPropertyList:list];
    XCTAssertEqualObjects(back.propertyList, list);
    XCTAssertEqual(back.columnsPerSecond, 150u);
    XCTAssertEqual(back.sampleRate, 44100);
    XCTAssertTrue(back.lowPass != NULL);
    XCTAssertEqual(std::memcmp([back leadOfBand:2 inSet:0], [rest leadOfBand:2 inSet:0], rest.count * sizeof(float)), 0);

    NSMutableDictionary *broken = [list mutableCopy];
    broken[@"mixHigh"] = [NSData dataWithBytes:"x" length:1];
    XCTAssertNil([[VibeWaveformColumns alloc] initWithPropertyList:broken]);
    broken[@"format"] = @2;
    XCTAssertNil([[VibeWaveformColumns alloc] initWithPropertyList:broken]);
    // A count whose bytes would wrap to the empty planes' length.
    NSMutableDictionary *huge = [list mutableCopy];
    huge[@"count"] = @(1ULL << 62);
    for (NSString *plane in @[@"frames", @"mixHigh", @"mixLow", @"lowPass"]) {
        huge[plane] = [NSData data];
    }
    huge[@"sets"] = @[];
    XCTAssertNil([[VibeWaveformColumns alloc] initWithPropertyList:huge]);

    VibeWaveformColumnBuilder *plain = [[VibeWaveformColumnBuilder alloc] initWithSampleRate:48000 columnsPerSecond:150
                                                                                   lowPassHz:0 bandSets:@[]];
    [plain appendMonoSamples:samples.data() frameCount:640];
    VibeWaveformColumns *two = [plain finish];
    XCTAssertEqual(two.count, 2u);
    XCTAssertTrue(two.lowPass == NULL);
    XCTAssertNil(two.propertyList[@"lowPass"]);
}

@end
