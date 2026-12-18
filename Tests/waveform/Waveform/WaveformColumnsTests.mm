//
//  WaveformColumnsTests.mm
//  vibe-libs
//
//  The column builder over made-up sounds with known answers: a tone in its
//  band, a click in one column, silence, a corrupt sample, block sizes,
//  sample rates, the count, a long stream, band sets run together and alone,
//  the lead by signed value, channels and how they mix, and the Objective-C
//  face.
//

#import <XCTest/XCTest.h>

#import "AudioWaveform.h"
#import "VibeWaveformColumns.h"
#include "WaveformColumns.hpp"

#include <algorithm>
#include <cmath>
#include <cstring>
#include <random>
#include <vector>

using wavecore::ColumnBand;
using wavecore::ColumnBuilder;
using wavecore::ColumnLead;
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

// Seconds of tones, a swell, and noise, at any rate.
std::vector<float> Mix(double sampleRate, size_t seconds = 4) {
    std::vector<float> samples((size_t)sampleRate * seconds);
    std::vector<float> noise = Noise(samples.size(), 5);
    for (size_t i = 0; i < samples.size(); i++) {
        const double t = (double)i / sampleRate;
        const double swell = 0.5 + 0.5 * std::sin(2 * M_PI * 0.7 * t);
        samples[i] = (float)(0.3 * std::sin(2 * M_PI * 80 * t) + 0.2 * swell * std::sin(2 * M_PI * 440 * t)
                             + 0.15 * std::sin(2 * M_PI * 2500 * t) + 0.1 * swell * std::sin(2 * M_PI * 6000 * t)
                             + 0.1 * noise[i]);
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

// A spec at 150 columns a second, with nothing else.
ColumnSpec At150() {
    ColumnSpec spec;
    spec.columnsPerSecond = 150;
    return spec;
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

std::vector<float> Interleave(const std::vector<std::vector<float>> &channels) {
    std::vector<float> samples(channels[0].size() * channels.size());
    for (size_t i = 0; i < channels[0].size(); i++) {
        for (size_t c = 0; c < channels.size(); c++) {
            samples[i * channels.size() + c] = channels[c][i];
        }
    }
    return samples;
}

ColumnPlanes BuildInterleaved(const ColumnSpec &spec, double sampleRate, const std::vector<float> &samples,
                              uint32_t channels, size_t block) {
    ColumnBuilder builder(spec, sampleRate);
    const size_t frames = samples.size() / channels;
    for (size_t at = 0; at < frames; at += block) {
        builder.appendInterleaved(samples.data() + at * channels, std::min(block, frames - at), channels);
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
        if (!SameBits(a.bands[i].peak, b.bands[i].peak) || !SameBits(a.bands[i].lead, b.bands[i].lead)) {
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

// The bands' columns as the builder first measured them: each band's
// biquads in series, a frame at a time, in double. The builder now runs in
// float, four bands to a vector, and this measures how far that moves.
struct ReferenceColumns {
    std::vector<std::vector<float>> peak, lead;  // band by band
};

ReferenceColumns Reference(const ColumnSpec &spec, double sampleRate, const std::vector<float> &samples) {
    struct Stage {
        double b0, b1, b2, a1, a2, z1 = 0, z2 = 0;
    };
    auto butterworth = [&](double hz, bool lowPass) {
        double w = 2 * M_PI * hz / sampleRate, cosw = std::cos(w), alpha = std::sin(w) / (2 * M_SQRT1_2);
        double a0 = 1 + alpha, edge = (lowPass ? 1 - cosw : 1 + cosw) / 2 / a0;
        return Stage{edge, (lowPass ? 2 : -2) * edge, edge, -2 * cosw / a0, (1 - alpha) / a0};
    };
    std::vector<std::vector<Stage>> chains;
    std::vector<size_t> setOf;
    for (size_t set = 0; set < spec.bandSets.size(); set++) {
        for (const ColumnBand &band : spec.bandSets[set]) {
            std::vector<Stage> chain;
            for (int i = 0; band.lowHz > 0 && i < band.order; i++) chain.push_back(butterworth(band.lowHz, false));
            for (int i = 0; band.highHz > 0 && i < band.order; i++) chain.push_back(butterworth(band.highHz, true));
            chains.push_back(chain);
            setOf.push_back(set);
        }
    }
    const size_t n = chains.size();
    ReferenceColumns out;
    out.peak.resize(n);
    out.lead.resize(n);
    std::vector<double> peak(n), magnitude(n), value(n);
    std::vector<uint32_t> led(n);
    int64_t column = 0, start = 0, next = ColumnBuilder::ColumnStart(1, (int64_t)sampleRate, spec.columnsPerSecond);
    auto close = [&](int64_t frame) {
        const double frames = (double)(frame - start);
        for (size_t b = 0; b < n; b++) {
            out.peak[b].push_back((float)peak[b]);
            out.lead[b].push_back((float)led[b] / (float)frames);
            peak[b] = 0;
            led[b] = 0;
        }
        column++;
        start = frame;
        next = ColumnBuilder::ColumnStart(column + 1, (int64_t)sampleRate, spec.columnsPerSecond);
    };
    for (size_t i = 0; i < samples.size(); i++) {
        for (size_t b = 0; b < n; b++) {
            double y = samples[i];
            for (Stage &s : chains[b]) {
                const double x = y;
                y = s.b0 * x + s.z1;
                s.z1 = s.b1 * x - s.a1 * y + s.z2;
                s.z2 = s.b2 * x - s.a2 * y;
            }
            value[b] = y;
            magnitude[b] = std::fabs(y);
            peak[b] = std::max(peak[b], magnitude[b]);
        }
        for (size_t b = 0; b < n; b++) {
            bool larger = true;
            for (size_t o = 0; o < n; o++) {
                if (o == b || setOf[o] != setOf[b]) {
                    continue;
                }
                // By signed value, an earlier band keeps a tie.
                larger = larger && (spec.lead == ColumnLead::SignedValue
                                        ? (o < b ? value[b] > value[o] : value[b] >= value[o])
                                        : magnitude[b] > magnitude[o]);
            }
            led[b] += larger;
        }
        if ((int64_t)i + 1 == next) {
            close((int64_t)i + 1);
        }
    }
    if ((int64_t)samples.size() > start) {
        close((int64_t)samples.size());
    }
    return out;
}

}  // namespace

@interface WaveformColumnsTests : XCTestCase
@end

@implementation WaveformColumnsTests

#pragma mark - Bands

// A tone lands in its band and not the others, once the filters settle.
- (void)testAToneLandsInItsBandAndNotTheOthers {
    ColumnSpec spec = At150();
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
    ColumnSpec spec = At150();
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
    ColumnSpec spec = At150();
    spec.lowPassHz = 150;
    ColumnPlanes low = Build(spec, 44100, Tone(50, 0.5, 44100, 44100));
    ColumnPlanes high = Build(spec, 44100, Tone(3000, 0.5, 44100, 44100));
    XCTAssertEqual(low.lowPass.size(), low.count());
    XCTAssertEqualWithAccuracy(MaxFrom(low.lowPass, 30), 0.5f, 0.05f);
    XCTAssertLessThan(MaxFrom(high.lowPass, 30), 0.005f);
    XCTAssertEqualWithAccuracy(MaxFrom(high.mixHigh, 0), 0.5f, 0.001f);
    XCTAssertTrue(Build(At150(), 44100, Tone(50, 0.5, 44100, 4410)).lowPass.empty(), @"none unless asked");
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

// Silence gives zeros everywhere, and a tie leads for no band. A band alone
// in its set leads every frame, silent or not.
- (void)testSilenceGivesZeros {
    ColumnSpec spec = At150();
    spec.lowPassHz = 150;
    spec.bandSets = {ThreeBands(), MeetingBands(), {{0, 400, 1}}};
    ColumnPlanes planes = Build(spec, 44100, std::vector<float>(44100 * 3, 0.0f));
    XCTAssertEqual(planes.count(), 450u);
    std::vector<float> zeros(planes.count(), 0.0f), ones(planes.count(), 1.0f);
    XCTAssertTrue(SameBits(planes.mixHigh, zeros));
    XCTAssertTrue(SameBits(planes.mixLow, zeros));
    XCTAssertTrue(SameBits(planes.lowPass, zeros));
    for (size_t b = 0; b < planes.bands.size(); b++) {
        XCTAssertTrue(SameBits(planes.bands[b].peak, zeros));
        XCTAssertTrue(SameBits(planes.bands[b].lead, b == 6 ? ones : zeros), @"band %zu", b);
    }
}

// A corrupt sample, NaN or infinite, costs the column it lands in and
// nothing after. Every value stays finite, the block sizes still change
// nothing, and once the filters settle the columns match a clean stream's.
- (void)testACorruptSampleCostsOnlyItsColumn {
    ColumnSpec spec;
    spec.columnsPerSecond = 1000;
    spec.lowPassHz = 150;
    spec.bandSets = {ThreeBands(), MeetingBands()};
    std::vector<float> clean = Noise(44100 * 2, 9), samples = clean;
    samples[10000] = NAN;
    samples[30000] = INFINITY;
    samples[50000] = -INFINITY;
    ColumnPlanes planes = Build(spec, 44100, samples);
    XCTAssertTrue(SamePlanes(Build(spec, 44100, samples, {1, 333, 4096}), planes));
    auto finite = [](const std::vector<float> &plane) {
        return std::all_of(plane.begin(), plane.end(), [](float v) { return std::isfinite(v); });
    };
    XCTAssertTrue(finite(planes.mixHigh) && finite(planes.mixLow) && finite(planes.lowPass));
    for (const ColumnPlanes::Band &band : planes.bands) {
        XCTAssertTrue(finite(band.peak) && finite(band.lead));
    }
    // 30,000 lands in column 680, which starts at ceil(680 × 44.1). The
    // mix's infinity reads as 0.
    XCTAssertEqual(planes.mixHigh[680], 0.0f);
    XCTAssertEqual(planes.mixLow[1133], 0.0f, @"-infinity at 50,000, in column 1133");
    // A second on, the filters have forgotten the reset.
    ColumnPlanes reference = Build(spec, 44100, clean);
    for (size_t b = 0; b < planes.bands.size(); b++) {
        for (size_t c = 1600; c < planes.count(); c++) {
            XCTAssertEqualWithAccuracy(planes.bands[b].peak[c], reference.bands[b].peak[c], 1e-4, @"band %zu", b);
        }
    }
}

// Any block sizes give the same columns, bit for bit, and so does taking
// the columns as they complete.
- (void)testAnyBlockSizesGiveTheSameColumns {
    ColumnSpec spec = At150();
    spec.lowPassHz = 150;
    spec.bandSets = {ThreeBands(), MeetingBands()};
    std::vector<float> samples = Noise(44100 * 4 + 123, 7);
    ColumnPlanes whole = Build(spec, 44100, samples);
    XCTAssertEqual(whole.count(), (size_t)((44100 * 4 + 123 - 1) * 150 / 44100 + 1));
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
    ColumnSpec spec = At150();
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
    XCTAssertEqual(planes.count(), 1002u, @"floor(44,149 × 1000 / 44,100) + 1");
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

// A stream gives every column that starts before its end, so no column is
// empty: floor((n - 1) × columns / rate) + 1. At 1,000 a second and
// 44.1 kHz, 45 frames make one column, since the second starts at frame 45,
// where ceil(n × columns / rate) would say two.
- (void)testTheCountIsEveryColumnThatStartsBeforeTheEnd {
    ColumnSpec spec;
    spec.columnsPerSecond = 1000;
    struct Case { size_t frames, columns; };
    for (Case c : {Case{1, 1}, Case{44, 1}, Case{45, 1}, Case{46, 2}, Case{89, 2}, Case{90, 3}}) {
        ColumnPlanes planes = Build(spec, 44100, std::vector<float>(c.frames, 0.1f));
        XCTAssertEqual(planes.count(), c.columns, @"%zu frames", c.frames);
        XCTAssertGreaterThan(planes.frames.back(), 0u);
    }
    XCTAssertEqual(Build(spec, 44100, {}).count(), 0u, @"none for an empty stream");
}

// A builder that closed no column finishes with none, its bands named and
// empty. So does a take after the last. Undefined Behavior Sanitizer once
// caught `take` offsetting the null pointer of the empty records.
- (void)testAnEmptyBuilderFinishesWithNoColumns {
    ColumnSpec spec = At150();
    spec.lowPassHz = 150;
    spec.bandSets = {ThreeBands(), {{0, 200, 2}}};
    ColumnBuilder builder(spec, 44100);
    ColumnPlanes planes = builder.finish();
    XCTAssertEqual(planes.count(), 0u);
    XCTAssertEqual(planes.first, 0);
    XCTAssertTrue(planes.lowPass.empty());
    XCTAssertEqual(planes.bands.size(), 4u);
    for (const ColumnPlanes::Band &band : planes.bands) {
        XCTAssertTrue(band.peak.empty());
        XCTAssertTrue(band.lead.empty());
    }

    ColumnBuilder taken(spec, 44100);
    std::vector<float> samples = Noise(1000, 5);
    taken.append(samples.data(), samples.size());
    XCTAssertEqual(taken.finish().count(), 4u);
    ColumnPlanes after = taken.take();
    XCTAssertEqual(after.count(), 0u);
    XCTAssertEqual(after.first, 4);
    XCTAssertEqual(after.bands.size(), 4u);

    VibeWaveformColumnBuilder *face = [[VibeWaveformColumnBuilder alloc]
        initWithSampleRate:44100 columnsPerSecond:150 lowPassHz:150
                  bandSets:@[@[[VibeWaveformColumnBand bandFrom:0 to:300]]]];
    VibeWaveformColumns *none = [face finish];
    XCTAssertEqual(none.count, 0u);
    XCTAssertEqual([none bandCountInSet:0], 1u);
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
            XCTAssertTrue(SameBits(one.bands[b].lead, all.bands[offset + b].lead));
        }
        offset += set.size();
    }
}

// Float filters, four bands to a vector, stay within 3e-4 of full scale of
// the double filters run one band at a time at 44.1 kHz. A lead moves only
// where two bands are within float's rounding of each other. A set of five
// bands spans two vectors and counts its lead the same way.
- (void)testTheColumnsStayCloseToDoubleFilters {
    std::vector<float> samples = Mix(44100);
    ColumnSpec spec;
    spec.columnsPerSecond = 1000;
    spec.bandSets = {ThreeBands(), {{0, 400, 1}}, MeetingBands(), {{0, 100, 1}, {300, 3000, 1}, {1500, 0, 1}},
                     {{0, 150, 1}, {150, 600, 1}, {600, 2400, 2}, {2400, 8000, 1}, {8000, 0, 3}}};
    ColumnPlanes planes = Build(spec, 44100, samples, {1024});
    ReferenceColumns reference = Reference(spec, 44100, samples);
    double peakError = 0, leadError = 0;
    for (size_t b = 0; b < planes.bands.size(); b++) {
        XCTAssertEqual(planes.bands[b].peak.size(), reference.peak[b].size());
        for (size_t c = 0; c < planes.count(); c++) {
            peakError = std::max(peakError, (double)std::fabs(planes.bands[b].peak[c] - reference.peak[b][c]));
            leadError = std::max(leadError, std::round((double)std::fabs(planes.bands[b].lead[c] - reference.lead[b][c])
                                                       * planes.frames[c]));
        }
    }
    NSLog(@"columns against double filters: peak %.3g, lead %.0f frames", peakError, leadError);
    XCTAssertLessThan(peakError, 3e-4);
    XCTAssertLessThanOrEqual(leadError, 1);
}

// The float error grows with the sample rate and the order, and is worst at
// a low-pass edge near 100 Hz, whose poles sit closest to 1. Edges from 100
// to 300 Hz, orders 2 and 4, high-pass, low-pass, and band, stay within the
// bounds the guide gives: 3e-4 of full scale at 44.1 and 48 kHz, 1.5e-3 at
// 96 kHz, and 5e-3 at 192 kHz. A second of audio is enough, since the edges
// settle in tens of milliseconds.
- (void)testTheFloatErrorStaysInItsBoundAtEachRate {
    std::vector<ColumnBand> bands;
    for (int order : {2, 4}) {
        for (double hz : {100.0, 200.0, 300.0}) {
            bands.push_back({hz, 0, order});
            bands.push_back({0, hz, order});
            bands.push_back({hz, hz * 4, order});
        }
    }
    ColumnSpec spec;
    spec.columnsPerSecond = 1000;
    for (const ColumnBand &band : bands) {
        spec.bandSets.push_back({band});
    }
    struct Case { double rate, bound; };
    for (Case c : {Case{44100, 3e-4}, Case{48000, 3e-4}, Case{96000, 1.5e-3}, Case{192000, 5e-3}}) {
        std::vector<float> samples = Mix(c.rate, 1);
        ColumnPlanes planes = Build(spec, c.rate, samples, {1024});
        ReferenceColumns reference = Reference(spec, c.rate, samples);
        double worst = 0;
        for (size_t b = 0; b < planes.bands.size(); b++) {
            for (size_t k = 0; k < planes.count(); k++) {
                worst = std::max(worst, (double)std::fabs(planes.bands[b].peak[k] - reference.peak[b][k]));
            }
        }
        NSLog(@"float error at %.0f Hz: %.3g", c.rate, worst);
        XCTAssertLessThan(worst, c.bound, @"at %.0f Hz", c.rate);
    }
}

// A high-pass edge at or past Nyquist passes nothing, so its band measures
// silence and never leads. A low-pass edge there passes everything.
- (void)testAnEdgePastNyquist {
    ColumnSpec spec = At150();
    spec.bandSets = {{{8000, 0, 2}, {0, 2000, 1}}, {{0, 9000, 1}}};
    std::vector<float> samples = Noise(16000, 4);
    ColumnPlanes planes = Build(spec, 16000, samples);
    std::vector<float> zeros(planes.count(), 0.0f);
    XCTAssertTrue(SameBits(planes.bands[0].peak, zeros));
    XCTAssertTrue(SameBits(planes.bands[0].lead, zeros));
    XCTAssertGreaterThan(MaxFrom(planes.bands[1].lead, 0), 0.9f, @"the other band leads every frame it isn't silent");
    for (size_t k = 0; k < planes.count(); k++) {
        XCTAssertEqual(planes.bands[2].peak[k], std::max(planes.mixHigh[k], -planes.mixLow[k]),
                       @"a low-pass past Nyquist passes the mix, column %zu", k);
    }
}

// A frame where every band is NaN leads for none, whether the set fits one
// vector, counted four frames at a time, or spans two, counted one at a time.
- (void)testAFrameOfNaNLeadsForNoBand {
    ColumnSpec spec;
    spec.columnsPerSecond = 1000;
    spec.bandSets = {ThreeBands(), {{0, 150, 1}, {150, 600, 1}, {600, 2400, 2}, {2400, 8000, 1}, {8000, 0, 3}}};
    std::vector<float> samples = Noise(44100, 6);
    samples[441] = NAN;  // the first frame of column 10, so all of it is NaN
    ColumnPlanes planes = Build(spec, 44100, samples);
    for (size_t b = 0; b < planes.bands.size(); b++) {
        XCTAssertEqual(planes.bands[b].lead[10], 0.0f, @"band %zu", b);
        XCTAssertEqual(planes.bands[b].peak[10], 0.0f, @"band %zu", b);
    }
}

#pragma mark - The lead by signed value

// By signed value, the lead matches the double filters within a frame a
// column, for a set inside one vector and a set across two. The peaks are
// the same bits as a lead by magnitude gives, since only the lead changes.
- (void)testASignedLeadStaysCloseToDoubleFilters {
    std::vector<float> samples = Mix(44100);
    ColumnSpec spec;
    spec.columnsPerSecond = 1000;
    spec.bandSets = {MeetingBands(), {{0, 150, 1}, {150, 600, 1}, {600, 2400, 2}, {2400, 8000, 1}, {8000, 0, 3}},
                     {{0, 400, 1}}};
    ColumnPlanes magnitude = Build(spec, 44100, samples, {1024});
    spec.lead = ColumnLead::SignedValue;
    ColumnPlanes planes = Build(spec, 44100, samples, {1024});
    ReferenceColumns reference = Reference(spec, 44100, samples);
    double leadError = 0;
    bool changed = false;
    for (size_t b = 0; b < planes.bands.size(); b++) {
        XCTAssertTrue(SameBits(planes.bands[b].peak, magnitude.bands[b].peak), @"band %zu", b);
        changed = changed || !SameBits(planes.bands[b].lead, magnitude.bands[b].lead);
        for (size_t c = 0; c < planes.count(); c++) {
            leadError = std::max(leadError, std::round((double)std::fabs(planes.bands[b].lead[c] - reference.lead[b][c])
                                                       * planes.frames[c]));
        }
    }
    XCTAssertTrue(changed, @"the signed lead differs from the lead by magnitude");
    XCTAssertLessThanOrEqual(leadError, 1);
}

// By signed value, every frame leads for exactly one band of a set, so a
// set's leads sum to 1. Silence, and a column of NaN, lead for the first band.
- (void)testASignedLeadCreditsEveryFrameOnce {
    ColumnSpec spec;
    spec.columnsPerSecond = 1000;
    spec.lead = ColumnLead::SignedValue;
    spec.bandSets = {MeetingBands(), {{0, 150, 1}, {150, 600, 1}, {600, 2400, 2}, {2400, 8000, 1}, {8000, 0, 3}}};
    std::vector<float> samples = Noise(44100, 8);
    std::fill(samples.begin() + 22050, samples.end(), 0.0f);
    samples[441] = NAN;  // the first frame of column 10, so all of it is NaN
    ColumnPlanes planes = Build(spec, 44100, samples, {7, 4096});
    XCTAssertTrue(SamePlanes(planes, Build(spec, 44100, samples)), @"block sizes change nothing");
    for (size_t c = 0; c < planes.count(); c++) {
        const float three = planes.bands[0].lead[c] + planes.bands[1].lead[c] + planes.bands[2].lead[c];
        float five = 0;
        for (size_t b = 3; b < 8; b++) {
            five += planes.bands[b].lead[c];
        }
        XCTAssertEqualWithAccuracy(three, 1.0f, 1e-5, @"column %zu", c);
        XCTAssertEqualWithAccuracy(five, 1.0f, 1e-5, @"column %zu", c);
    }
    XCTAssertEqual(planes.bands[0].lead[10], 1.0f, @"a column of NaN leads for the first band");
    XCTAssertEqual(planes.bands[3].lead[10], 1.0f, @"a column of NaN leads for the first band");
    // Silence ties every band at exactly 0, in every column.
    ColumnPlanes silent = Build(spec, 44100, std::vector<float>(4410, 0.0f));
    XCTAssertEqual(silent.count(), 100u);
    for (size_t c = 0; c < silent.count(); c++) {
        XCTAssertEqual(silent.bands[0].lead[c], 1.0f, @"silent column %zu leads for the first band", c);
        XCTAssertEqual(silent.bands[3].lead[c], 1.0f, @"silent column %zu leads for the first band", c);
    }
}

// A band at its most negative never leads by signed value, while by
// magnitude it does. A tone through one band alone, the others silent, leads
// for that band only on its upper half-cycles.
- (void)testASignedLeadPassesOverTheNegativeHalf {
    ColumnSpec spec;
    spec.columnsPerSecond = 10;
    spec.bandSets = {{{0, 200, 2}, {2000, 0, 2}}};
    std::vector<float> samples = Tone(60, 0.5, 44100, 44100);
    ColumnPlanes magnitude = Build(spec, 44100, samples);
    spec.lead = ColumnLead::SignedValue;
    ColumnPlanes planes = Build(spec, 44100, samples);
    // Past the filters' settling, by magnitude the low band leads nearly
    // every frame. By signed value it leads only where it is above the
    // silent high band's near-zero output: about half.
    XCTAssertGreaterThan(magnitude.bands[0].lead[5], 0.95f);
    XCTAssertEqualWithAccuracy(planes.bands[0].lead[5], 0.5f, 0.05f);
    XCTAssertEqualWithAccuracy(planes.bands[1].lead[5], 0.5f, 0.05f);
}

#pragma mark - Channels

// By default the channels mix to their mean, the same floats as the decode's
// mono mix, so the columns are the same bits as from the mono. One channel
// is the mono itself, and any block sizes give the same columns.
- (void)testChannelsMixToTheMeanByDefault {
    ColumnSpec spec;
    spec.columnsPerSecond = 1000;
    spec.lowPassHz = 150;
    spec.bandSets = {ThreeBands(), MeetingBands()};
    std::vector<float> left = Mix(44100, 1), right = Noise(44100, 12), third = Tone(300, 0.4, 44100, 44100);
    for (const std::vector<std::vector<float>> &channels :
         std::vector<std::vector<std::vector<float>>>{{left}, {left, right}, {left, right, third}}) {
        const uint32_t count = (uint32_t)channels.size();
        std::vector<float> samples = Interleave(channels), scratch(left.size());
        const float *mono = AudioWaveformMonoMix(samples.data(), scratch.data(), left.size(), count);
        ColumnPlanes fromMono = Build(spec, 44100, std::vector<float>(mono, mono + left.size()));
        for (size_t block : {(size_t)1, (size_t)300, (size_t)65536}) {
            XCTAssertTrue(SamePlanes(BuildInterleaved(spec, 44100, samples, count, block), fromMono),
                          @"%u channels in blocks of %zu", count, block);
        }
    }
}

// With louderChannelWithin, channels whose magnitudes nearly match mix to
// the louder one, the second on a tie. So a channel and its inverse, which
// the mean cancels, keep their level: the second channel's. Channels far
// apart still take their mean.
- (void)testChannelsThatNearlyCancelKeepTheLouder {
    ColumnSpec spec;
    spec.columnsPerSecond = 1000;
    spec.bandSets = {ThreeBands()};
    spec.louderChannelWithin = 0.001f;
    std::vector<float> left = Mix(44100, 1), inverse(left.size()), quiet(left.size());
    for (size_t i = 0; i < left.size(); i++) {
        inverse[i] = -left[i];
        quiet[i] = left[i] * 0.25f;
    }
    ColumnPlanes cancelled = BuildInterleaved(spec, 44100, Interleave({left, inverse}), 2, 4096);
    XCTAssertTrue(SamePlanes(cancelled, Build(spec, 44100, inverse)), @"the second channel on a tie");
    spec.louderChannelWithin = 0;
    XCTAssertLessThan(MaxFrom(BuildInterleaved(spec, 44100, Interleave({left, inverse}), 2, 4096).mixHigh, 0), 1e-6f,
                      @"the mean cancels them");

    // Mostly far apart, so mostly the mean. A frame where both are near zero
    // takes the louder, as the rule says.
    spec.louderChannelWithin = 0.001f;
    std::vector<float> expected(left.size());
    for (size_t i = 0; i < left.size(); i++) {
        expected[i] = (left[i] + quiet[i]) * 0.5f;
        if (std::fabs(std::fabs(left[i]) - std::fabs(quiet[i])) < 0.001f) {
            expected[i] = std::fabs(quiet[i]) >= std::fabs(left[i]) ? quiet[i] : left[i];
        }
    }
    XCTAssertTrue(SamePlanes(BuildInterleaved(spec, 44100, Interleave({left, quiet}), 2, 777),
                             Build(spec, 44100, expected)));
}

#pragma mark - The Objective-C face

// The face gives the engine's columns, names each band by its set, and
// reports the spec as the engine took it.
- (void)testTheFaceGivesTheEnginesColumns {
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

    ColumnSpec spec = At150();
    spec.lowPassHz = 150;
    spec.bandSets = {ThreeBands(), {{0, 200, 2}}};
    ColumnPlanes engine = Build(spec, 44100, samples);
    const size_t bytes = rest.count * sizeof(float);
    XCTAssertEqual(std::memcmp([rest peakOfBand:0 inSet:1], engine.bands[3].peak.data() + 17, bytes), 0);
    XCTAssertEqual(std::memcmp([rest leadOfBand:2 inSet:0], engine.bands[2].lead.data() + 17, bytes), 0);
    XCTAssertEqual(std::memcmp(rest.lowPass, engine.lowPass.data() + 17, bytes), 0);
    XCTAssertEqual(rest.columnsPerSecond, 150u);
    XCTAssertEqual(rest.sampleRate, 44100);

    // The rate rounds, the columns a second clamp to it, and a low-pass
    // past Nyquist is none.
    VibeWaveformColumnBuilder *plain = [[VibeWaveformColumnBuilder alloc] initWithSampleRate:47999.6
                                                                            columnsPerSecond:100000
                                                                                   lowPassHz:30000 bandSets:@[]];
    [plain appendMonoSamples:samples.data() frameCount:640];
    VibeWaveformColumns *each = [plain finish];
    XCTAssertEqual(each.sampleRate, 48000);
    XCTAssertEqual(each.columnsPerSecond, 48000u);
    XCTAssertEqual(each.count, 640u);
    XCTAssertTrue(each.lowPass == NULL);
    XCTAssertEqual(each.bandSetCount, 0u);
}

// The face passes the lead and the mix to the engine, and its channels.
- (void)testTheFaceTakesTheLeadAndTheMix {
    std::vector<float> left = Noise(44100, 13), right = Noise(44100, 14);
    std::vector<float> samples = Interleave({left, right});
    VibeWaveformColumnBuilder *builder = [[VibeWaveformColumnBuilder alloc]
         initWithSampleRate:44100 columnsPerSecond:1000 lowPassHz:0
                   bandSets:@[@[[VibeWaveformColumnBand bandFrom:0 to:200 order:2],
                                [VibeWaveformColumnBand bandFrom:200 to:2000 order:2],
                                [VibeWaveformColumnBand bandFrom:2000 to:0 order:2]]]
                       lead:VibeWaveformColumnLeadSignedValue
        louderChannelWithin:0.001f];
    [builder appendInterleavedSamples:samples.data() frameCount:left.size() channelCount:2];
    VibeWaveformColumns *columns = [builder finish];

    ColumnSpec spec;
    spec.columnsPerSecond = 1000;
    spec.bandSets = {MeetingBands()};
    spec.lead = ColumnLead::SignedValue;
    spec.louderChannelWithin = 0.001f;
    ColumnPlanes engine = BuildInterleaved(spec, 44100, samples, 2, 65536);
    XCTAssertEqual(columns.count, engine.count());
    for (NSUInteger b = 0; b < 3; b++) {
        XCTAssertEqual(std::memcmp([columns leadOfBand:b inSet:0], engine.bands[b].lead.data(), columns.count * sizeof(float)), 0);
        XCTAssertEqual(std::memcmp([columns peakOfBand:b inSet:0], engine.bands[b].peak.data(), columns.count * sizeof(float)), 0);
    }
}

@end
