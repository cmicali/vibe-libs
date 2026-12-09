//
//  WaveformMeasure.hpp
//  vibe-libs
//
//  What the summary, the band split, and the columns share, inside this
//  piece only.
//

#pragma once

#include <cmath>
#include <cstddef>

namespace wavecore {

// The RBJ cookbook's 2nd-order Butterworth (Q = 1/√2), normalized by a0. Its
// poles are A(z) = 1 - a1 z^-1 - a2 z^-2. Its numerators are lowpass times
// (1, 2, 1) and highpass times (1, -2, 1).
struct Butterworth {
    double a1, a2, lowpass, highpass;
};
inline Butterworth ButterworthAt(double cutoffHz, double sampleRate) {
    double w = 2 * M_PI * cutoffHz / sampleRate;
    double cosw = std::cos(w);
    double alpha = std::sin(w) / (2 * M_SQRT1_2);
    double a0 = 1 + alpha;
    return {2 * cosw / a0, -(1 - alpha) / a0, (1 - cosw) / 2 / a0, (1 + cosw) / 2 / a0};
}

// A slice's extremes and sum of squares in one pass. A NaN is passed over.
// An infinity is kept, so a caller checks the extremes it keeps.
struct Slice {
    float lo, hi, squares;
};
Slice MeasureSlice(const float *samples, size_t count);

}  // namespace wavecore
