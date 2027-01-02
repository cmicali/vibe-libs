//
//  AnalysisLineMath.h
//  vibe-libs
//
//  The line both the tempo's whole-track fit and the beat grid draw through
//  the onsets they find near their beats. C++ only.
//

#pragma once

#include <algorithm>
#include <cmath>
#include <vector>

// The onset found near a beat: the beat's number, and the onset's time and
// strength.
struct VibeBeatOnset {
    double beat;
    double time;
    double strength;
};

// A line through the beats' onsets: beat k falls at start + k * period.
struct VibeGridLine {
    double start;
    double period;
    double missOf(const VibeBeatOnset &o) const { return std::fabs(o.time - (start + o.beat * period)); }
};

static inline double VibeMedian(std::vector<double> values) {
    if (values.empty()) {
        return 0;
    }
    const size_t mid = values.size() / 2;
    std::nth_element(values.begin(), values.begin() + mid, values.end());
    return values[mid];
}

// The least-squares line through the onsets. False when they are fewer than
// `minimum` or
// all on one beat.
static inline bool VibeLineThroughOnsets(const std::vector<VibeBeatOnset> &onsets, size_t minimum,
                                         VibeGridLine *line) {
    const double n = (double)onsets.size();
    double beats = 0, times = 0;
    for (const VibeBeatOnset &o : onsets) {
        beats += o.beat;
        times += o.time;
    }
    double square = 0, product = 0;
    for (const VibeBeatOnset &o : onsets) {
        square += (o.beat - beats / n) * (o.beat - beats / n);
        product += (o.beat - beats / n) * (o.time - times / n);
    }
    if (onsets.size() < minimum || square <= 0 || product <= 0) {
        return false;
    }
    *line = {(times - product / square * beats) / n, product / square};
    return true;
}

// Leaves out the weakest fifth of the onsets, which are breaks and quiet
// passages, and fits a line through the rest. Then twice, an onset further from
// the line than four median misses and `floor` is dropped, and the line is
// fitted again. Strength only chooses who is in. Weighting the line by it too
// did no better. False when too few onsets are left to draw the first line.
static inline bool VibeFitOnsets(std::vector<VibeBeatOnset> &onsets, size_t minimum, double floor,
                                 VibeGridLine *line) {
    const size_t weakest = onsets.size() / 5;
    std::nth_element(onsets.begin(), onsets.begin() + weakest, onsets.end(),
                     [](const VibeBeatOnset &a, const VibeBeatOnset &b) { return a.strength < b.strength; });
    onsets.erase(onsets.begin(), onsets.begin() + weakest);
    if (!VibeLineThroughOnsets(onsets, minimum, line)) {
        return false;
    }
    std::vector<VibeBeatOnset> kept = onsets;
    for (int pass = 0; pass < 2; pass++) {
        std::vector<double> misses;
        for (const VibeBeatOnset &o : kept) {
            misses.push_back(line->missOf(o));
        }
        const double limit = 4 * VibeMedian(misses) + floor;
        kept.erase(std::remove_if(kept.begin(), kept.end(),
                                  [&](const VibeBeatOnset &o) { return line->missOf(o) >= limit; }),
                   kept.end());
        if (!VibeLineThroughOnsets(kept, minimum, line)) {
            break;
        }
    }
    return true;
}
