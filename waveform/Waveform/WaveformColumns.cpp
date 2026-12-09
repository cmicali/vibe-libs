//
//  WaveformColumns.cpp
//  vibe-libs
//

#include "WaveformColumns.hpp"

#include <algorithm>
#include <cfloat>
#include <cmath>

namespace wavecore {

// The RBJ cookbook's 2nd-order Butterworth, normalized by a0.
ColumnBuilder::Biquad ColumnBuilder::Butterworth(double hz, double sampleRate, bool lowPass) {
    double w = 2 * M_PI * hz / sampleRate;
    double cosw = std::cos(w);
    double alpha = std::sin(w) / (2 * M_SQRT1_2);
    double a0 = 1 + alpha;
    double edge = (lowPass ? 1 - cosw : 1 + cosw) / 2 / a0;
    Biquad stage;
    stage.b0 = edge;
    stage.b1 = (lowPass ? 2 : -2) * edge;
    stage.b2 = edge;
    stage.a1 = -2 * cosw / a0;
    stage.a2 = (1 - alpha) / a0;
    return stage;
}

int64_t ColumnBuilder::ColumnStart(int64_t column, int64_t sampleRate, uint32_t columnsPerSecond) {
    return (column * sampleRate + columnsPerSecond - 1) / columnsPerSecond;
}

ColumnBuilder::ColumnBuilder(const ColumnSpec &spec, double sampleRate) {
    sampleRate_ = std::max<int64_t>(1, std::llround(sampleRate));
    columnsPerSecond_ = (uint32_t)std::clamp<int64_t>(spec.columnsPerSecond, 1, sampleRate_);
    const double nyquist = sampleRate_ / 2.0;
    auto edge = [&](double hz, bool lowPass, int order) {
        // An edge at 0 or past Nyquist passes everything.
        if (hz <= 0 || hz >= nyquist) {
            return;
        }
        for (int i = 0; i < std::max(order, 1); i++) {
            stages_.push_back(Butterworth(hz, (double)sampleRate_, lowPass));
        }
    };
    for (uint32_t set = 0; set < spec.bandSets.size(); set++) {
        setBounds_.push_back((uint32_t)bands_.size());
        for (const ColumnBand &band : spec.bandSets[set]) {
            BandState state = {};
            state.set = set;
            state.firstStage = (uint32_t)stages_.size();
            edge(band.lowHz, false, band.order);
            edge(band.highHz, true, band.order);
            state.endStage = (uint32_t)stages_.size();
            bands_.push_back(state);
        }
    }
    setBounds_.push_back((uint32_t)bands_.size());
    if (spec.lowPassHz > 0 && spec.lowPassHz < nyquist) {
        lowPass_ = true;
        lowPassStage_ = Butterworth(spec.lowPassHz, (double)sampleRate_, true);
    }
    mixHigh_ = -FLT_MAX;
    mixLow_ = FLT_MAX;
    nextStart_ = ColumnStart(1, sampleRate_, columnsPerSecond_);
    planes_ = emptyPlanes(0);
}

ColumnPlanes ColumnBuilder::emptyPlanes(int64_t first) const {
    ColumnPlanes planes;
    planes.first = first;
    planes.bands.resize(bands_.size());
    return planes;
}

void ColumnBuilder::append(const float *mono, size_t frames) {
    if (finished_) {
        return;
    }
    while (frames > 0) {
        size_t span = (size_t)std::min<int64_t>((int64_t)frames, nextStart_ - frame_);
        measure(mono, span);
        mono += span;
        frames -= span;
        frame_ += (int64_t)span;
        if (frame_ == nextStart_) {
            closeColumn();
        }
    }
}

// Every value is measured a frame at a time, in stream order, so a block's
// edge changes nothing.
void ColumnBuilder::measure(const float *mono, size_t frames) {
    const size_t sets = setBounds_.size() - 1;
    Biquad *stages = stages_.data();
    BandState *bands = bands_.data();
    for (size_t i = 0; i < frames; i++) {
        const float sample = mono[i];
        mixHigh_ = std::max(mixHigh_, sample);
        mixLow_ = std::min(mixLow_, sample);
        const double x = sample;
        if (lowPass_) {
            lowPassPeak_ = std::max(lowPassPeak_, std::fabs(lowPassStage_.run(x)));
        }
        for (size_t set = 0; set < sets; set++) {
            uint32_t leader = UINT32_MAX;
            double most = -1;
            bool tied = false;
            for (uint32_t b = setBounds_[set]; b < setBounds_[set + 1]; b++) {
                BandState &band = bands[b];
                double y = x;
                for (uint32_t s = band.firstStage; s < band.endStage; s++) {
                    y = stages[s].run(y);
                }
                const double magnitude = std::fabs(y);
                band.peak = std::max(band.peak, magnitude);
                band.sum += magnitude;
                if (magnitude > most) {
                    most = magnitude;
                    leader = b;
                    tied = false;
                }
                else if (magnitude == most) {
                    tied = true;
                }
            }
            if (!tied && leader != UINT32_MAX) {
                bands[leader].led++;
            }
        }
    }
}

void ColumnBuilder::closeColumn() {
    const uint32_t frames = (uint32_t)(frame_ - columnStart_);
    planes_.frames.push_back(frames);
    planes_.mixHigh.push_back(mixHigh_);
    planes_.mixLow.push_back(mixLow_);
    if (lowPass_) {
        planes_.lowPass.push_back((float)lowPassPeak_);
    }
    for (size_t b = 0; b < bands_.size(); b++) {
        BandState &band = bands_[b];
        ColumnPlanes::Band &plane = planes_.bands[b];
        plane.peak.push_back((float)band.peak);
        plane.mean.push_back((float)(band.sum / frames));
        plane.lead.push_back((float)band.led / (float)frames);
        band.peak = 0;
        band.sum = 0;
        band.led = 0;
    }
    mixHigh_ = -FLT_MAX;
    mixLow_ = FLT_MAX;
    lowPassPeak_ = 0;
    column_++;
    columnStart_ = frame_;
    nextStart_ = ColumnStart(column_ + 1, sampleRate_, columnsPerSecond_);
}

ColumnPlanes ColumnBuilder::take() {
    ColumnPlanes taken = std::move(planes_);
    planes_ = emptyPlanes(taken.first + (int64_t)taken.count());
    return taken;
}

ColumnPlanes ColumnBuilder::finish() {
    if (!finished_ && frame_ > columnStart_) {
        closeColumn();
    }
    finished_ = true;
    return take();
}

}  // namespace wavecore
