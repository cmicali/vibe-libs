//
//  WaveformColumns.cpp
//  vibe-libs
//

#include "WaveformColumns.hpp"
#include "WaveformMeasure.hpp"
#include "WaveformSummary.hpp"

#include <algorithm>
#include <cmath>
#include <cstring>
#include <numeric>

namespace wavecore {

namespace {

// A stage as it runs: y = b0 x + b1 x' + b2 x'' + a1 y' + a2 y''.
struct Coefficients {
    double b0, b1, b2, a1, a2;
};

Coefficients Edge(double hz, double sampleRate, bool lowPass) {
    const Butterworth design = ButterworthAt(hz, sampleRate);
    const double gain = lowPass ? design.lowpass : design.highpass;
    return {gain, (lowPass ? 2 : -2) * gain, gain, design.a1, design.a2};
}

// A pass-through: y = x, and the state stays zero.
constexpr Coefficients kIdentity = {1, 0, 0, 0, 0};

// One band's stages, in order, and the set it belongs to (-1: the low-pass).
struct Chain {
    std::vector<Coefficients> stages;
    int set;
};

}  // namespace

int64_t ColumnBuilder::ColumnStart(int64_t column, int64_t sampleRate, uint32_t columnsPerSecond) {
    return (column * sampleRate + columnsPerSecond - 1) / columnsPerSecond;
}

ColumnBuilder::ColumnBuilder(const ColumnSpec &spec, double sampleRate) {
    sampleRate_ = std::max<int64_t>(1, std::llround(sampleRate));
    columnsPerSecond_ = (uint32_t)std::clamp<int64_t>(spec.columnsPerSecond, 1, sampleRate_);
    signedLead_ = spec.lead == ColumnLead::SignedValue;
    louderChannelWithin_ = spec.louderChannelWithin;
    const double nyquist = sampleRate_ / 2.0;
    auto edge = [&](std::vector<Coefficients> &stages, double hz, bool lowPass, int order) {
        // An edge at 0 is left out. A low-pass at or past Nyquist passes
        // everything, and a high-pass there passes nothing, so its band
        // measures silence: one stage that gives zeros.
        if (hz <= 0 || (lowPass && hz >= nyquist)) {
            return;
        }
        if (hz >= nyquist) {
            stages.push_back({0, 0, 0, 0, 0});
            return;
        }
        for (int i = 0; i < std::clamp(order, 1, kMaxOrder); i++) {
            stages.push_back(Edge(hz, (double)sampleRate_, lowPass));
        }
    };

    std::vector<Chain> chains;
    // The units placed in groups: each set's bands, and the low-pass alone.
    std::vector<std::vector<uint32_t>> units;
    for (int set = 0; set < (int)spec.bandSets.size(); set++) {
        std::vector<uint32_t> unit;
        for (const ColumnBand &band : spec.bandSets[set]) {
            Chain chain = {{}, set};
            edge(chain.stages, band.lowHz, false, band.order);
            edge(chain.stages, band.highHz, true, band.order);
            unit.push_back((uint32_t)chains.size());
            chains.push_back(chain);
        }
        if (!unit.empty()) {
            units.push_back(unit);
        }
    }
    const uint32_t bandCount = (uint32_t)chains.size();
    if (spec.lowPassHz > 0 && spec.lowPassHz < nyquist) {
        lowPass_ = true;
        units.push_back({bandCount});
        chains.push_back({{Edge(spec.lowPassHz, (double)sampleRate_, true)}, -1});
    }

    // Each set shares a group when it fits, so its lead compares lanes of
    // one vector. The largest units go first, into the first group with room.
    std::stable_sort(units.begin(), units.end(),
                     [](const auto &a, const auto &b) { return a.size() > b.size(); });
    std::vector<std::vector<uint32_t>> lanes;  // each group's chains
    std::vector<uint32_t> groupOf(chains.size()), laneOf(chains.size());
    for (const std::vector<uint32_t> &unit : units) {
        for (size_t at = 0; at < unit.size(); at += kLanes) {
            const size_t count = std::min<size_t>(kLanes, unit.size() - at);
            size_t g = 0;
            while (g < lanes.size() && lanes[g].size() + count > (size_t)kLanes) {
                g++;
            }
            if (g == lanes.size()) {
                lanes.emplace_back();
            }
            for (size_t i = 0; i < count; i++) {
                groupOf[unit[at + i]] = (uint32_t)g;
                laneOf[unit[at + i]] = (uint32_t)lanes[g].size();
                lanes[g].push_back(unit[at + i]);
            }
        }
    }

    groups_.resize(lanes.size());
    for (size_t g = 0; g < lanes.size(); g++) {
        Group &group = groups_[g];
        for (uint32_t chain : lanes[g]) {
            group.stages = std::max(group.stages, (int)chains[chain].stages.size());
        }
        for (int s = 0; s < group.stages; s++) {
            Stage &stage = group.stage[s];
            for (int lane = 0; lane < kLanes; lane++) {
                const bool has = lane < (int)lanes[g].size() && s < (int)chains[lanes[g][lane]].stages.size();
                const Coefficients c = has ? chains[lanes[g][lane]].stages[s] : kIdentity;
                stage.b0[lane] = (float)c.b0;
                stage.b1[lane] = (float)c.b1;
                stage.b2[lane] = (float)c.b2;
                stage.a1[lane] = (float)c.a1;
                stage.a2[lane] = (float)c.a2;
            }
            group.z1[s] = 0;
            group.z2[s] = 0;
        }
        group.peak = 0;
    }
    order_.resize(groups_.size());
    std::iota(order_.begin(), order_.end(), 0u);
    std::stable_sort(order_.begin(), order_.end(),
                     [&](uint32_t a, uint32_t b) { return groups_[a].stages > groups_[b].stages; });

    for (uint32_t b = 0; b < bandCount; b++) {
        bands_.push_back({groupOf[b], laneOf[b], spec.bandSets[chains[b].set].size() == 1, 0});
    }
    if (lowPass_) {
        lowPassSlot_ = {groupOf[bandCount], laneOf[bandCount], true, 0};
    }
    uint32_t first = 0;
    for (const ColumnBandSet &set : spec.bandSets) {
        if (set.size() > 1) {
            LeadSet lead;
            lead.bands.resize(set.size());
            std::iota(lead.bands.begin(), lead.bands.end(), first);
            lead.group = bands_[first].group;
            lead.oneGroup = std::all_of(lead.bands.begin(), lead.bands.end(),
                                        [&](uint32_t b) { return bands_[b].group == lead.group; });
            for (int lane = 0; lane < kLanes; lane++) {
                lead.counts[lane] = 0;
            }
            for (uint32_t b : lead.bands) {
                lead.mask |= 1 << bands_[b].lane;
            }
            leadSets_.push_back(lead);
        }
        first += (uint32_t)set.size();
    }
    magnitudes_.resize(kSpanFrames * std::max<size_t>(1, groups_.size()));

    mixHigh_ = -INFINITY;
    mixLow_ = INFINITY;
    nextStart_ = ColumnStart(1, sampleRate_, columnsPerSecond_);
}

void ColumnBuilder::append(const float *mono, size_t frames) {
    if (finished_) {
        return;
    }
    while (frames > 0) {
        size_t span = (size_t)std::min<int64_t>((int64_t)std::min(frames, kSpanFrames), nextStart_ - frame_);
        measure(mono, span);
        mono += span;
        frames -= span;
        frame_ += (int64_t)span;
        if (frame_ == nextStart_) {
            closeColumn();
        }
    }
}

void ColumnBuilder::appendInterleaved(const float *samples, size_t frames, uint32_t channels) {
    if (channels <= 1) {
        append(samples, frames);
        return;
    }
    mix_.resize(kSpanFrames);
    const float within = louderChannelWithin_;
    for (size_t at = 0; at < frames; at += kSpanFrames) {
        const size_t span = std::min(kSpanFrames, frames - at);
        const float *in = samples + at * channels;
        float *out = mix_.data();
        MixToMono(in, out, span, channels);
        if (channels == 2 && within > 0) {
            for (size_t i = 0; i < span; i++) {
                const float left = in[2 * i], right = in[2 * i + 1];
                const bool near = std::fabs(std::fabs(left) - std::fabs(right)) < within;
                const float louder = std::fabs(right) >= std::fabs(left) ? right : left;
                out[i] = near ? louder : out[i];
            }
        }
        append(out, span);
    }
}

namespace {

using Lanes = float __attribute__((ext_vector_type(4)));

// Runs `Count` groups over the frames, a frame at a time in stream order, so
// a block's edge changes nothing. Each group's stages run in series in its
// lanes. The groups' recursions are independent, so one loop overlaps them.
// `Depth` is the deepest group's stages. A shallower group skips the rest by a
// branch that goes the same way every frame. Both are fixed at compile time,
// so the states stay in registers. `Signed` keeps each frame's signed value
// for the lead, rather than its magnitude.
template <int Count, int Depth, bool Signed, typename Group>
void FilterGroups(const float *mono, size_t frames, Group *const *groups, Lanes *magnitudes, size_t stride,
                  const uint32_t *columns) {
    Lanes z1[Count][Depth > 0 ? Depth : 1], z2[Count][Depth > 0 ? Depth : 1], peak[Count];
    int stages[Count];
    for (int g = 0; g < Count; g++) {
        stages[g] = groups[g]->stages;
        for (int s = 0; s < Depth; s++) {
            z1[g][s] = groups[g]->z1[s];
            z2[g][s] = groups[g]->z2[s];
        }
        peak[g] = groups[g]->peak;
    }
    // `Frames` frames at a time, each in turn through each stage, so a stage's
    // coefficients load once for them all. Each state still sees its frames
    // in order, so the values are the same as a frame at a time.
    auto run = [&](auto framesAtOnce, size_t i) {
        constexpr int Frames = decltype(framesAtOnce)::value;
#pragma clang loop unroll(full)
        for (int g = 0; g < Count; g++) {
            Lanes y[Frames];
            for (int f = 0; f < Frames; f++) {
                y[f] = mono[i + f];
            }
#pragma clang loop unroll(full)
            for (int s = 0; s < Depth; s++) {
                if (s < stages[g]) {
                    const auto &c = groups[g]->stage[s];
#pragma clang loop unroll(full)
                    for (int f = 0; f < Frames; f++) {
                        const Lanes out = c.b0 * y[f] + z1[g][s];
                        z1[g][s] = (z2[g][s] + c.b1 * y[f]) + c.a1 * out;
                        z2[g][s] = c.b2 * y[f] + c.a2 * out;
                        y[f] = out;
                    }
                }
            }
#pragma clang loop unroll(full)
            for (int f = 0; f < Frames; f++) {
                const Lanes magnitude = __builtin_elementwise_abs(y[f]);
                peak[g] = __builtin_elementwise_max(peak[g], magnitude);
                magnitudes[(i + f) * stride + columns[g]] = Signed ? y[f] : magnitude;
            }
        }
    };
    size_t i = 0;
    for (; i + 4 <= frames; i += 4) {
        run(std::integral_constant<int, 4>(), i);
    }
    for (; i < frames; i++) {
        run(std::integral_constant<int, 1>(), i);
    }
    for (int g = 0; g < Count; g++) {
        for (int s = 0; s < Depth; s++) {
            groups[g]->z1[s] = z1[g][s];
            groups[g]->z2[s] = z2[g][s];
        }
        groups[g]->peak = peak[g];
    }
}

template <int Count, bool Signed, typename Group>
void FilterGroupsOfDepth(int depth, const float *mono, size_t frames, Group *const *groups, Lanes *magnitudes,
                         size_t stride, const uint32_t *columns) {
    switch (depth) {
        case 0: FilterGroups<Count, 0, Signed>(mono, frames, groups, magnitudes, stride, columns); break;
        case 1: FilterGroups<Count, 1, Signed>(mono, frames, groups, magnitudes, stride, columns); break;
        case 2: FilterGroups<Count, 2, Signed>(mono, frames, groups, magnitudes, stride, columns); break;
        case 3: FilterGroups<Count, 3, Signed>(mono, frames, groups, magnitudes, stride, columns); break;
        case 4: FilterGroups<Count, 4, Signed>(mono, frames, groups, magnitudes, stride, columns); break;
        case 5: FilterGroups<Count, 5, Signed>(mono, frames, groups, magnitudes, stride, columns); break;
        case 6: FilterGroups<Count, 6, Signed>(mono, frames, groups, magnitudes, stride, columns); break;
        case 7: FilterGroups<Count, 7, Signed>(mono, frames, groups, magnitudes, stride, columns); break;
        default: FilterGroups<Count, 8, Signed>(mono, frames, groups, magnitudes, stride, columns); break;
    }
}

template <int Count, typename Group>
void FilterGroupsOf(bool signedValues, int depth, const float *mono, size_t frames, Group *const *groups,
                    Lanes *magnitudes, size_t stride, const uint32_t *columns) {
    if (signedValues) {
        FilterGroupsOfDepth<Count, true>(depth, mono, frames, groups, magnitudes, stride, columns);
    } else {
        FilterGroupsOfDepth<Count, false>(depth, mono, frames, groups, magnitudes, stride, columns);
    }
}

using Counts = int32_t __attribute__((ext_vector_type(4)));

// Counts the frames each lane of `Mask` leads its set, four frames at a time,
// transposed so each lane's frames share a vector. A count is a whole
// number, so how the frames are grouped changes nothing.
template <int Mask>
void CountLeadInGroup(const Lanes *rows, size_t stride, size_t frames, Counts *counts) {
    constexpr int kLanes = 4;
    size_t i = 0;
    for (; i + kLanes <= frames; i += kLanes) {
        const Lanes r0 = rows[i * stride], r1 = rows[(i + 1) * stride];
        const Lanes r2 = rows[(i + 2) * stride], r3 = rows[(i + 3) * stride];
        const Lanes t0 = __builtin_shufflevector(r0, r1, 0, 4, 1, 5);
        const Lanes t1 = __builtin_shufflevector(r0, r1, 2, 6, 3, 7);
        const Lanes t2 = __builtin_shufflevector(r2, r3, 0, 4, 1, 5);
        const Lanes t3 = __builtin_shufflevector(r2, r3, 2, 6, 3, 7);
        const Lanes columns[kLanes] = {
            __builtin_shufflevector(t0, t2, 0, 1, 4, 5), __builtin_shufflevector(t0, t2, 2, 3, 6, 7),
            __builtin_shufflevector(t1, t3, 0, 1, 4, 5), __builtin_shufflevector(t1, t3, 2, 3, 6, 7)};
        Lanes most = -1.0f;
        for (int lane = 0; lane < kLanes; lane++) {
            if (Mask & (1 << lane)) {
                most = __builtin_elementwise_max(most, columns[lane]);
            }
        }
        Counts equal[kLanes] = {}, count = 0;
        for (int lane = 0; lane < kLanes; lane++) {
            if (Mask & (1 << lane)) {
                equal[lane] = columns[lane] == most;
                count += equal[lane];
            }
        }
        const Counts alone = count == -1;
        for (int lane = 0; lane < kLanes; lane++) {
            if (Mask & (1 << lane)) {
                counts[lane] -= equal[lane] & alone;
            }
        }
    }
    for (; i < frames; i++) {
        const Lanes row = rows[i * stride];
        float most = -1;
        int count = 0;
        for (int lane = 0; lane < kLanes; lane++) {
            if (Mask & (1 << lane)) {
                most = std::max(most, row[lane]);
            }
        }
        for (int lane = 0; lane < kLanes; lane++) {
            if (Mask & (1 << lane)) {
                count += row[lane] == most;
            }
        }
        for (int lane = 0; lane < kLanes; lane++) {
            if (Mask & (1 << lane)) {
                counts[lane][0] += count == 1 && row[lane] == most;
            }
        }
    }
}

// Counts the frames each lane of `Mask` leads its set by signed value, four
// frames at a time, transposed as above. A set's lanes run in its bands'
// order, so a later lane takes the lead only when it is larger, and a tie
// stays with the first. Each frame credits exactly one lane.
template <int Mask>
void CountSignedLeadInGroup(const Lanes *rows, size_t stride, size_t frames, Counts *counts) {
    constexpr int kLanes = 4;
    auto credit = [&](const Lanes *columns, auto lead) {
        constexpr int kFirst = __builtin_ctz(Mask);
        Lanes best = columns[kFirst];
        Counts leader = kFirst;
        for (int lane = kFirst + 1; lane < kLanes; lane++) {
            if (Mask & (1 << lane)) {
                const Counts larger = columns[lane] > best;
                best = larger ? columns[lane] : best;
                leader = larger ? lane : leader;
            }
        }
        for (int lane = kFirst; lane < kLanes; lane++) {
            if (Mask & (1 << lane)) {
                lead(lane, leader == lane);
            }
        }
    };
    size_t i = 0;
    for (; i + kLanes <= frames; i += kLanes) {
        const Lanes r0 = rows[i * stride], r1 = rows[(i + 1) * stride];
        const Lanes r2 = rows[(i + 2) * stride], r3 = rows[(i + 3) * stride];
        const Lanes t0 = __builtin_shufflevector(r0, r1, 0, 4, 1, 5);
        const Lanes t1 = __builtin_shufflevector(r0, r1, 2, 6, 3, 7);
        const Lanes t2 = __builtin_shufflevector(r2, r3, 0, 4, 1, 5);
        const Lanes t3 = __builtin_shufflevector(r2, r3, 2, 6, 3, 7);
        const Lanes columns[kLanes] = {
            __builtin_shufflevector(t0, t2, 0, 1, 4, 5), __builtin_shufflevector(t0, t2, 2, 3, 6, 7),
            __builtin_shufflevector(t1, t3, 0, 1, 4, 5), __builtin_shufflevector(t1, t3, 2, 3, 6, 7)};
        credit(columns, [&](int lane, Counts led) { counts[lane] -= led; });
    }
    for (; i < frames; i++) {
        const Lanes row = rows[i * stride];
        Lanes columns[kLanes];
        for (int lane = 0; lane < kLanes; lane++) {
            columns[lane] = row[lane];
        }
        // Every element of a splatted row agrees, so count one.
        credit(columns, [&](int lane, Counts led) { counts[lane][0] -= led[0]; });
    }
}

}  // namespace

void ColumnBuilder::measure(const float *mono, size_t frames) {
    // The highest and lowest sample, as the summary's bins take them. Neither
    // depends on order.
    if (frames > 0) {
        const Slice slice = MeasureSlice(mono, frames);
        mixHigh_ = std::fmax(mixHigh_, slice.hi);
        mixLow_ = std::fmin(mixLow_, slice.lo);
    }
    const size_t stride = groups_.size();
    // Up to four groups run in one loop, deepest first.
    for (size_t at = 0; at < order_.size();) {
        const int depth = groups_[order_[at]].stages;
        const size_t count = std::min<size_t>(kLanes, order_.size() - at);
        Group *batch[kLanes];
        for (size_t g = 0; g < count; g++) {
            batch[g] = &groups_[order_[at + g]];
        }
        const uint32_t *columns = order_.data() + at;
        switch (count) {
            case 1: FilterGroupsOf<1>(signedLead_, depth, mono, frames, batch, magnitudes_.data(), stride, columns); break;
            case 2: FilterGroupsOf<2>(signedLead_, depth, mono, frames, batch, magnitudes_.data(), stride, columns); break;
            case 3: FilterGroupsOf<3>(signedLead_, depth, mono, frames, batch, magnitudes_.data(), stride, columns); break;
            default: FilterGroupsOf<4>(signedLead_, depth, mono, frames, batch, magnitudes_.data(), stride, columns); break;
        }
        at += count;
    }
    countLead(frames);
}

// A band leads a frame when it is larger than every other band of its set,
// or, with a signed lead, when no earlier band is as large. Counts are whole
// numbers, so how frames are grouped changes nothing.
void ColumnBuilder::countLead(size_t frames) {
    const size_t stride = groups_.size();
    for (LeadSet &set : leadSets_) {
        const size_t n = set.bands.size();
        if (!set.oneGroup && signedLead_) {
            for (size_t i = 0; i < frames; i++) {
                size_t leader = 0;
                float best = 0;
                for (size_t k = 0; k < n; k++) {
                    const BandSlot &slot = bands_[set.bands[k]];
                    const float value = magnitudes_[i * stride + slot.group][slot.lane];
                    if (k == 0 || value > best) {
                        best = value;
                        leader = k;
                    }
                }
                bands_[set.bands[leader]].led += 1;
            }
            continue;
        }
        if (!set.oneGroup) {
            for (size_t i = 0; i < frames; i++) {
                // No band leads until one is larger than -1, so a frame of
                // NaN credits none, as the grouped count's does.
                float most = -1;
                int tied = 1;
                size_t leader = 0;
                for (size_t k = 0; k < n; k++) {
                    const BandSlot &slot = bands_[set.bands[k]];
                    const float magnitude = magnitudes_[i * stride + slot.group][slot.lane];
                    if (magnitude > most) {
                        most = magnitude;
                        leader = k;
                        tied = 0;
                    }
                    else if (magnitude == most) {
                        tied = 1;
                    }
                }
                bands_[set.bands[leader]].led += 1 - tied;
            }
            continue;
        }
        const Lanes *rows = magnitudes_.data() + set.group;
        switch (set.mask) {
#define VIBE_COLUMNS_LEAD(mask) \
            case mask: \
                signedLead_ ? CountSignedLeadInGroup<mask>(rows, stride, frames, set.counts) \
                            : CountLeadInGroup<mask>(rows, stride, frames, set.counts); \
                break;
            VIBE_COLUMNS_LEAD(3) VIBE_COLUMNS_LEAD(5) VIBE_COLUMNS_LEAD(6) VIBE_COLUMNS_LEAD(7)
            VIBE_COLUMNS_LEAD(9) VIBE_COLUMNS_LEAD(10) VIBE_COLUMNS_LEAD(11) VIBE_COLUMNS_LEAD(12)
            VIBE_COLUMNS_LEAD(13) VIBE_COLUMNS_LEAD(14)
            default:
                signedLead_ ? CountSignedLeadInGroup<15>(rows, stride, frames, set.counts)
                            : CountLeadInGroup<15>(rows, stride, frames, set.counts);
                break;
#undef VIBE_COLUMNS_LEAD
        }
    }
}

namespace {

// All ones in each lane that holds a finite value. x - x is 0 only then.
Counts Finite(Lanes x) {
    return (x - x) == 0;
}

// The lanes of `x` where `keep` is all ones, and 0 elsewhere.
Lanes Keep(Lanes x, Counts keep) {
    return __builtin_bit_cast(Lanes, __builtin_bit_cast(Counts, x) & keep);
}

float FiniteOrZero(float x) {
    return std::isfinite(x) ? x : 0.0f;
}

}  // namespace

// A closed column is one record: the mix and the low-pass, then each group's
// peaks and leads, four lanes at a time. `take` turns records into planes.
void ColumnBuilder::closeColumn() {
    const uint32_t frames = (uint32_t)(frame_ - columnStart_);
    const size_t at = records_.size();
    records_.resize(at + 1 + 2 * groups_.size());
    Lanes *record = records_.data() + at;
    recordFrames_.push_back(frames);
    // A corrupt file's infinity reads as 0, as in the summary's bins. Max and
    // min may take either zero when the two signs meet. Adding +0 makes both
    // +0, so a block's edge can't pick one.
    record[0] = Lanes{FiniteOrZero(mixHigh_) + 0.0f, FiniteOrZero(mixLow_) + 0.0f,
                      lowPass_ ? FiniteOrZero(groups_[lowPassSlot_.group].peak[lowPassSlot_.lane]) : 0.0f, 0.0f};
    // Each lane's lead count: the frames for a band alone in its set, its
    // set's count otherwise.
    for (size_t g = 0; g < groups_.size(); g++) {
        record[1 + 2 * g + 1] = 0;
    }
    for (const BandSlot &slot : bands_) {
        if (slot.leadsAlone) {
            record[1 + 2 * slot.group + 1][slot.lane] = (float)frames;
        }
    }
    for (LeadSet &set : leadSets_) {
        for (uint32_t b : set.bands) {
            BandSlot &slot = bands_[b];
            const uint32_t led = set.oneGroup ? (uint32_t)__builtin_reduce_add(set.counts[slot.lane]) : slot.led;
            record[1 + 2 * slot.group + 1][slot.lane] = (float)led;
            slot.led = 0;
        }
        for (int lane = 0; lane < kLanes; lane++) {
            set.counts[lane] = 0;
        }
    }
    const Lanes span = (float)frames;
    for (size_t g = 0; g < groups_.size(); g++) {
        record[1 + 2 * g] = Keep(groups_[g].peak, Finite(groups_[g].peak));
        record[1 + 2 * g + 1] /= span;
    }
    // A long silence decays the state toward denormals, which Intel computes
    // slowly. A state under 1e-30 is zeroed at a column's edge, which is the
    // same for any block size: about every 20 ms, or at every edge below 50
    // columns a second. A 100 Hz pole takes about 40 ms to decay from there
    // into denormals, so below 25 columns a second a long silence can reach
    // them before the next edge.
    const bool flush = column_ % std::max<uint32_t>(1, columnsPerSecond_ / 50) == 0;
    for (Group &group : groups_) {
        group.peak = 0;
        // A corrupt file's NaN or infinity stays in a recursion forever, and
        // reaches its last stage's state at once. So a lane whose last state
        // is not finite starts again from zero, and loses this column, not
        // the rest of the file. Each lane is its own, so a set's columns stay
        // the same alone or with others.
        const Counts finite = group.stages > 0 ? Finite(group.z1[group.stages - 1]) : Counts(-1);
        const bool reset = __builtin_reduce_and(finite) != -1;
        for (int s = 0; (flush || reset) && s < group.stages; s++) {
            const auto kept = [&](Lanes z) {
                return finite & ~((__builtin_elementwise_abs(z) < Lanes(1e-30f)) & (flush ? -1 : 0));
            };
            group.z1[s] = Keep(group.z1[s], kept(group.z1[s]));
            group.z2[s] = Keep(group.z2[s], kept(group.z2[s]));
        }
    }
    mixHigh_ = -INFINITY;
    mixLow_ = INFINITY;
    column_++;
    columnStart_ = frame_;
    nextStart_ = ColumnStart(column_ + 1, sampleRate_, columnsPerSecond_);
}

ColumnPlanes ColumnBuilder::take() {
    const size_t stride = 1 + 2 * groups_.size();
    const size_t count = recordFrames_.size();
    ColumnPlanes planes;
    planes.first = taken_;
    planes.frames = recordFrames_;
    planes.mixHigh.resize(count);
    planes.mixLow.resize(count);
    planes.lowPass.resize(lowPass_ ? count : 0);
    for (size_t c = 0; c < count; c++) {
        const Lanes head = records_[c * stride];
        planes.mixHigh[c] = head[0];
        planes.mixLow[c] = head[1];
        if (lowPass_) {
            planes.lowPass[c] = head[2];
        }
    }
    planes.bands.resize(bands_.size());
    // TRAP: with no records, `records_.data()` may be null, and offsetting
    // null is undefined even when nothing is read.
    for (size_t b = 0; count > 0 && b < bands_.size(); b++) {
        const BandSlot &slot = bands_[b];
        ColumnPlanes::Band &band = planes.bands[b];
        band.peak.resize(count);
        band.lead.resize(count);
        const Lanes *values = records_.data() + 1 + 2 * slot.group;
        for (size_t c = 0; c < count; c++, values += stride) {
            band.peak[c] = values[0][slot.lane];
            band.lead[c] = values[1][slot.lane];
        }
    }
    records_.clear();
    recordFrames_.clear();
    taken_ += (int64_t)count;
    return planes;
}

ColumnPlanes ColumnBuilder::finish() {
    if (!finished_ && frame_ > columnStart_) {
        closeColumn();
    }
    finished_ = true;
    return take();
}

}  // namespace wavecore
