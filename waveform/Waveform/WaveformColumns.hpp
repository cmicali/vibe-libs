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
// the mix itself. Bands may overlap or leave gaps.
struct ColumnBand {
    double lowHz = 0;
    double highHz = 0;
    int order = 1;
};

// Bands that are measured together. A set's lead share compares its own
// bands only.
using ColumnBandSet = std::vector<ColumnBand>;

struct ColumnSpec {
    // Columns per second of audio. Column k starts at the first frame at or
    // after k / columnsPerSecond seconds: frame ceil(k × rate / columns).
    // At most the sample rate.
    uint32_t columnsPerSecond = 150;
    // A low-pass the mix is measured through too, 2nd-order Butterworth. 0 is
    // none.
    double lowPassHz = 0;
    std::vector<ColumnBandSet> bandSets;
};

// Columns first to first + count - 1. Each plane holds one value a column.
// The bands' planes run set by set, band by band.
struct ColumnPlanes {
    int64_t first = 0;
    // The frames each column covers.
    std::vector<uint32_t> frames;
    // The mix's highest and lowest sample, signed.
    std::vector<float> mixHigh, mixLow;
    // The low-passed mix's peak magnitude. Empty when the spec has none.
    std::vector<float> lowPass;
    struct Band {
        // The band's peak magnitude, and its mean magnitude.
        std::vector<float> peak, mean;
        // The share of the column's frames where this band was larger than
        // every other band of its set. A tie leads for no band.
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

    // The columns completed since the last take, which the builder then lets
    // go. A caller that takes as it appends holds only what it keeps.
    ColumnPlanes take();

    // Closes the last column, which may be short, and returns every column
    // not yet taken. No append after it. A stream of n frames gives
    // ceil(n × columns / rate) columns.
    ColumnPlanes finish();

    size_t bandCount() const { return bands_.size(); }

    // The first frame of column k: ceil(k × sampleRate / columnsPerSecond).
    static int64_t ColumnStart(int64_t column, int64_t sampleRate, uint32_t columnsPerSecond);

private:
    struct Biquad {
        double b0, b1, b2, a1, a2;
        double z1 = 0, z2 = 0;
        double run(double x) {
            double y = b0 * x + z1;
            z1 = b1 * x - a1 * y + z2;
            z2 = b2 * x - a2 * y;
            return y;
        }
    };
    struct BandState {
        uint32_t firstStage, endStage, set;
        double peak = 0, sum = 0;
        uint32_t led = 0;
    };

    static Biquad Butterworth(double hz, double sampleRate, bool lowPass);
    void measure(const float *mono, size_t frames);
    void closeColumn();
    ColumnPlanes emptyPlanes(int64_t first) const;

    int64_t sampleRate_;
    uint32_t columnsPerSecond_;
    std::vector<Biquad> stages_;
    std::vector<BandState> bands_;
    // Each set's first band, and one past its last.
    std::vector<uint32_t> setBounds_;
    bool lowPass_ = false;
    Biquad lowPassStage_ = {};
    double lowPassPeak_ = 0;
    float mixHigh_, mixLow_;
    // The frame the stream has reached, where the open column starts, and
    // where the next one does.
    int64_t frame_ = 0, columnStart_ = 0, nextStart_ = 0;
    int64_t column_ = 0;
    ColumnPlanes planes_;
    bool finished_ = false;
};

}  // namespace wavecore
