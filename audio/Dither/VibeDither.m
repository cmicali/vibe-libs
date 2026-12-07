//
//  VibeDither.m
//  vibe-libs
//

#import "VibeDither.h"
#import "VibeMacros.h"
#include <math.h>
#include <stdatomic.h>
#include <stdlib.h>

struct VibeDither {
    _Atomic uint32_t bits;
    uint64_t noise;  // the render's own
    _Atomic uint32_t appliedBits;
    _Atomic uint64_t renders;
};

// splitmix64, so any seed, 0 included, starts xorshift64* off a non-zero state.
static uint64_t VibeDitherSeed(uint64_t seed) {
    uint64_t z = seed + 0x9E3779B97F4A7C15ull;
    z = (z ^ (z >> 30)) * 0xBF58476D1CE4E5B9ull;
    z = (z ^ (z >> 27)) * 0x94D049BB133111EBull;
    z ^= z >> 31;
    return z ? z : 0x9E3779B97F4A7C15ull;
}

VibeDither *VibeDitherCreate(uint64_t seed) {
    VibeDither *stage = calloc(1, sizeof(VibeDither));
    if (!stage) {
        return NULL;
    }
    stage->noise = VibeDitherSeed(seed);
    atomic_init(&stage->bits, 0);
    atomic_init(&stage->appliedBits, 0);
    atomic_init(&stage->renders, 0);
    return stage;
}

void VibeDitherFree(VibeDither *stage) {
    free(stage);
}

void VibeDitherSetBits(VibeDither *stage, uint32_t bits) {
    atomic_store_explicit(&stage->bits, bits, memory_order_relaxed);
}

uint32_t VibeDitherBits(const VibeDither *stage) {
    return atomic_load_explicit(&stage->bits, memory_order_relaxed);
}

BOOL VibeDitherSupportsBits(uint32_t bits) {
    return bits == 16 || bits == 24;
}

uint32_t VibeDitherAppliedBits(const VibeDither *stage) {
    return atomic_load_explicit(&stage->appliedBits, memory_order_relaxed);
}

uint64_t VibeDitherRenders(const VibeDither *stage) {
    return atomic_load_explicit(&stage->renders, memory_order_relaxed);
}

VIBE_REALTIME_CHECKED_BEGIN
// xorshift64*: fast, with no lock or table, and good enough for noise. Each
// uniform takes the top 53 bits of one draw.
static inline double VibeDitherUniform(uint64_t *state) CA_REALTIME_API {
    uint64_t x = *state;
    x ^= x >> 12;
    x ^= x << 25;
    x ^= x >> 27;
    *state = x;
    return (double)((x * 0x2545F4914F6CDD1Dull) >> 11) * 0x1.0p-53;
}

double VibeDitherNoise(uint64_t *state) CA_REALTIME_API {
    double first = VibeDitherUniform(state);
    return first - VibeDitherUniform(state);
}

void VibeDitherRender(VibeDither *stage, float *const *buffers, uint32_t channels, uint32_t frames,
                      BOOL changed) CA_REALTIME_API {
    VibeDitherRenderMarked(stage, buffers, channels, frames, changed, NULL);
}

void VibeDitherRenderMarked(VibeDither *stage, float *const *buffers, uint32_t channels, uint32_t frames,
                      BOOL changed, const uint8_t * _Nullable mask) CA_REALTIME_API {
    uint32_t bits = atomic_load_explicit(&stage->bits, memory_order_relaxed);
    if (!changed || !(bits == 16 || bits == 24)) {
        atomic_store_explicit(&stage->appliedBits, 0, memory_order_relaxed);
        return;
    }
    // In double: past 2^22 a float can't hold a sample's fraction of an LSB at 24 bits.
    double scale = (double)(1u << (bits - 1));
    double lowest = -scale, highest = scale - 1.0;
    uint64_t noise = stage->noise;
    for (uint32_t c = 0; c < channels; c++) {
        float *samples = buffers[c];
        for (uint32_t f = 0; f < frames; f++) {
            if (mask && !mask[f]) continue;
            double level = floor((double)samples[f] * scale + VibeDitherNoise(&noise) + 0.5);
            level = isfinite(samples[f]) ? fmin(fmax(level, lowest), highest) : 0;
            samples[f] = (float)(level / scale);
        }
    }
    stage->noise = noise;
    atomic_store_explicit(&stage->appliedBits, bits, memory_order_relaxed);
    atomic_fetch_add_explicit(&stage->renders, 1, memory_order_relaxed);
}
VIBE_REALTIME_END
