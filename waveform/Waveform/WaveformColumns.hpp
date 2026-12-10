//
//  WaveformColumns.hpp
//  vibe-libs
//

#pragma once

#include <cstddef>
#include <cstdint>
#include <vector>

namespace wavecore {

// One band: a high-pass at lowHz into a low-pass at highHz. Each edge is
// `order` RBJ cookbook biquads in series, each a 2nd-order Butterworth
// (Q = 1/√2). 0 at either edge leaves that edge out, so a band of 0 to 0 is
// the mix itself. A low-pass edge at or past Nyquist passes everything, and
// a high-pass edge there passes nothing. Bands may overlap or leave gaps. An
// order above 4 is taken as 4. The filters run in float, within 3e-4 of full
// scale of the same filters in double at 48 kHz and below, 1.5e-3 at 96 kHz,
// and 5e-3 at 192 kHz (the guide has the measures).
struct ColumnBand {
    double lowHz = 0;
    double highHz = 0;
    int order = 1;
};

// Bands that are measured together. A set's lead share compares its own
// bands only.
using ColumnBandSet = std::vector<ColumnBand>;

// Which band leads a frame of its set.
enum class ColumnLead {
    // The band whose magnitude is larger than every other's. A tie leads for
    // no band, so silence leads for none.
    Magnitude,
    // The band whose signed value is the largest, the first of the set on a
    // tie. So every frame leads for exactly one band, and a frame of silence
    // or NaN leads for the first.
    SignedValue,
};

struct ColumnSpec {
    // Columns per second of audio. Column k starts at the first frame at or
    // after k / columnsPerSecond seconds: frame ceil(k × rate / columns).
    // From 1 to the sample rate. A value outside is taken as the nearer end.
    uint32_t columnsPerSecond = 0;
    // A low-pass the mix is measured through too, 2nd-order Butterworth. 0 is
    // none.
    double lowPassHz = 0;
    std::vector<ColumnBandSet> bandSets;
    ColumnLead lead = ColumnLead::Magnitude;
    // How appendInterleaved mixes two channels. Where their magnitudes differ
    // by less than this, the mix is the louder channel, the second on a tie,
    // so a pair that nearly cancels keeps its level. Elsewhere it is their
    // mean. 0 always takes the mean. Other channel counts always take the
    // mean. The mean is MixToMono's, the decode's own mono mix.
    float louderChannelWithin = 0;
};

// Columns first to first + count - 1. Each plane holds one value a column.
// The bands' planes run set by set, band by band. Every value is finite. A
// corrupt stream's NaN is passed over, an infinite value reads as 0, and a
// filter it reaches starts again from silence at the next column.
struct ColumnPlanes {
    int64_t first = 0;
    // The frames each column covers.
    std::vector<uint32_t> frames;
    // The mix's highest and lowest sample, signed.
    std::vector<float> mixHigh, mixLow;
    // The low-passed mix's peak magnitude. Empty when the spec has none.
    std::vector<float> lowPass;
    struct Band {
        // The band's peak magnitude.
        std::vector<float> peak;
        // The share of the column's frames where this band led its set, by
        // the spec's ColumnLead. A band alone in its set leads every frame.
        std::vector<float> lead;
    };
    std::vector<Band> bands;

    size_t count() const { return frames.size(); }
};

// Columns at a fixed rate from a mono stream fed in order, in blocks of any
// size. A column is a function of the frames from the stream's start alone,
// so the block sizes never change a value, and a rate that doesn't divide
// the sample rate never drifts.
class ColumnBuilder {
public:
    ColumnBuilder(const ColumnSpec &spec, double sampleRate);

    void append(const float *mono, size_t frames);
    // Frames of interleaved channels, L0 R0 L1 R1 and so on, mixed to mono
    // by the spec's louderChannelWithin, then appended.
    void appendInterleaved(const float *samples, size_t frames, uint32_t channels);

    // The columns completed since the last take, which the builder then lets
    // go. A caller that takes as it appends holds only what it keeps.
    ColumnPlanes take();

    // Closes the last column, which may be short, and returns every column
    // not yet taken. No append after it. A stream of n frames gives every
    // column that starts before its end: floor((n - 1) × columns / rate) + 1,
    // none for an empty stream. So no column is empty.
    ColumnPlanes finish();

    // The spec as the builder takes it: the rate rounded to a whole number,
    // the columns a second clamped to 1 to that rate, and whether the
    // low-pass lies under Nyquist.
    int64_t sampleRate() const { return sampleRate_; }
    uint32_t columnsPerSecond() const { return columnsPerSecond_; }
    bool hasLowPass() const { return lowPass_; }

    // The first frame of column k: ceil(k × sampleRate / columnsPerSecond).
    static int64_t ColumnStart(int64_t column, int64_t sampleRate, uint32_t columnsPerSecond);

    // The most biquads a band runs: an order of 4 at each edge. A higher
    // order is taken as 4.
    static constexpr int kMaxOrder = 4;

private:
    using Lanes = float __attribute__((ext_vector_type(4)));
    using Counts = int32_t __attribute__((ext_vector_type(4)));
    static constexpr int kLanes = 4;
    static constexpr int kMaxStages = 2 * kMaxOrder;
    // The frames a span filters before its lead is counted.
    static constexpr size_t kSpanFrames = 256;

    struct Stage {
        // y = b0 x + b1 x' + b2 x'' + a1 y' + a2 y'', so each update is
        // multiply-adds.
        Lanes b0, b1, b2, a1, a2;
    };
    // Four bands side by side, a lane each. A lane with fewer stages than
    // the group passes its signal through the rest unchanged.
    struct Group {
        int stages = 0;
        Stage stage[kMaxStages];
        Lanes z1[kMaxStages], z2[kMaxStages];
        Lanes peak;
    };
    // A set of two or more bands. A set inside one group counts its lead
    // four frames at a time. A larger set counts it a frame at a time.
    struct LeadSet {
        std::vector<uint32_t> bands;
        bool oneGroup = false;
        uint32_t group = 0;
        // For a set inside one group: a bit for each lane that holds one of
        // its bands, and each lane's count so far, four frames to a vector.
        int mask = 0;
        Counts counts[kLanes];
    };
    struct BandSlot {
        uint32_t group, lane;
        bool leadsAlone;  // the only band of its set
        uint32_t led;
    };

    void measure(const float *mono, size_t frames);
    void countLead(size_t frames);
    void closeColumn();

    int64_t sampleRate_;
    uint32_t columnsPerSecond_;
    bool signedLead_ = false;
    float louderChannelWithin_ = 0;
    // A span of appendInterleaved's mix.
    std::vector<float> mix_;
    std::vector<Group> groups_;
    // The groups by depth, deepest first, so a loop's groups are alike.
    std::vector<uint32_t> order_;
    std::vector<BandSlot> bands_;
    std::vector<LeadSet> leadSets_;
    // Each frame's values, group by group, for the span being measured: the
    // magnitudes, or the signed values when the lead takes them.
    std::vector<Lanes> magnitudes_;
    bool lowPass_ = false;
    BandSlot lowPassSlot_ = {};
    float mixHigh_, mixLow_;
    // The frame the stream has reached, where the open column starts, and
    // where the next one does.
    int64_t frame_ = 0, columnStart_ = 0, nextStart_ = 0;
    int64_t column_ = 0;
    // The columns closed since the last take: each one's frames, and its
    // record, as closeColumn describes it. The first is column taken_.
    std::vector<uint32_t> recordFrames_;
    std::vector<Lanes> records_;
    int64_t taken_ = 0;
    bool finished_ = false;
};

}  // namespace wavecore
