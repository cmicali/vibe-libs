//
//  VibeDST.c
//  vibe-libs
//

#include "VibeDST.h"

#include <stdlib.h>
#include <string.h>

enum {
    kMaxSets = 2 * kVibeDSTMaxChannels, // filters, and probability tables
    kMaxTaps = 128,
    kMaxProbabilities = 64,
    kTapBytes = kMaxTaps / 8,
};

typedef struct {
    const uint8_t *bytes;
    size_t bits, at;
} VibeDSTBits;

typedef struct {
    unsigned count;
    unsigned length[kMaxSets];
    int value[kMaxSets][kMaxTaps];
} VibeDSTSets;

struct VibeDST {
    unsigned channels;
    size_t frameBytes;
    VibeDSTSets filters, tables;
    // Each filter's sum over the eight samples of one history byte.
    int16_t sums[kMaxSets][kTapBytes][256];
};

// Past the end reads zeros: an arithmetic code may stop short of its last bits.
static inline unsigned VibeDSTBit(VibeDSTBits *in) {
    unsigned bit = in->at < in->bits ? (in->bytes[in->at >> 3] >> (7 - (in->at & 7))) & 1 : 0;
    in->at++;
    return bit;
}

static unsigned VibeDSTTake(VibeDSTBits *in, unsigned count) {
    unsigned value = 0;
    while (count--) {
        value = value << 1 | VibeDSTBit(in);
    }
    return value;
}

// Which set each channel uses. A channel names a set already named, or the next.
static bool VibeDSTReadMap(VibeDSTBits *in, unsigned channels, unsigned *map, unsigned *count) {
    *count = 1;
    memset(map, 0, channels * sizeof *map);
    if (VibeDSTBit(in)) {
        return true;
    }
    for (unsigned c = 1; c < channels; c++) {
        map[c] = VibeDSTTake(in, 32 - (unsigned)__builtin_clz(*count));
        if (map[c] > *count) {
            return false;
        }
        *count += map[c] == *count;
    }
    return true;
}

// A Rice code with its sign after it, for a value that is not zero.
static bool VibeDSTRice(VibeDSTBits *in, unsigned low, int *value) {
    unsigned high = 0;
    while (!VibeDSTBit(in)) {
        if (in->at >= in->bits || ++high > 4096) {
            return false;
        }
    }
    *value = (int)(high << low | VibeDSTTake(in, low));
    if (*value && VibeDSTBit(in)) {
        *value = -*value;
    }
    return true;
}

// The filters or the probability tables: each a length and its values, plain
// or predicted from the one to three before.
static bool VibeDSTReadSets(VibeDSTBits *in, VibeDSTSets *sets, const int predictors[3][3], unsigned lengthBits,
                            unsigned valueBits, bool isSigned) {
    const int least = isSigned ? -(1 << (valueBits - 1)) : 1, most = least + (1 << valueBits) - 1;
    for (unsigned s = 0; s < sets->count; s++) {
        unsigned length = VibeDSTTake(in, lengthBits) + 1, plain = length, order = 0, low = 0;
        int *value = sets->value[s];
        bool coded = VibeDSTBit(in);
        if (coded) {
            order = VibeDSTTake(in, 2) + 1;
            if (order > 3 || order >= length) {
                return false;
            }
            plain = order;
        }
        sets->length[s] = length;
        for (unsigned i = 0; i < plain; i++) {
            int raw = (int)VibeDSTTake(in, valueBits);
            value[i] = !isSigned ? raw + 1 : raw > most ? raw - (1 << valueBits) : raw;
        }
        if (coded) {
            low = VibeDSTTake(in, 3);
        }
        for (unsigned i = plain; i < length; i++) {
            int sum = 0, code;
            for (unsigned k = 0; k < order; k++) {
                sum += predictors[order - 1][k] * value[i - k - 1];
            }
            if (!VibeDSTRice(in, low, &code)) {
                return false;
            }
            value[i] = sum >= 0 ? code - (sum + 4) / 8 : code + (3 - sum) / 8;
            if (value[i] < least || value[i] > most) {
                return false;
            }
        }
    }
    return in->at <= in->bits;
}

static void VibeDSTBuildSums(VibeDST *dst) {
    for (unsigned s = 0; s < dst->filters.count; s++) {
        for (unsigned b = 0; b < kTapBytes; b++) {
            int taps[8];
            for (unsigned t = 0; t < 8; t++) {
                taps[t] = b * 8 + t < dst->filters.length[s] ? dst->filters.value[s][b * 8 + t] : 0;
            }
            for (unsigned byte = 0; byte < 256; byte++) {
                int sum = 0;
                for (unsigned t = 0; t < 8; t++) {
                    sum += byte >> t & 1 ? taps[t] : -taps[t];
                }
                dst->sums[s][b][byte] = (int16_t)sum;
            }
        }
    }
}

typedef struct {
    unsigned range, code;
} VibeDSTArithmetic;

static inline unsigned VibeDSTDecodeBit(VibeDSTArithmetic *coder, VibeDSTBits *in, unsigned probability) {
    unsigned part = (coder->range >> 8 | (coder->range >> 7 & 1)) * probability, rest = coder->range - part;
    unsigned bit = coder->code < rest;
    if (bit) {
        coder->range = rest;
    }
    else {
        coder->range = part;
        coder->code -= rest;
    }
    while (coder->range < 2048) {
        coder->range <<= 1;
        coder->code = coder->code << 1 | VibeDSTBit(in);
    }
    return bit;
}

VibeDST *VibeDSTCreate(unsigned channels, size_t frameBytes) {
    if (channels == 0 || channels > kVibeDSTMaxChannels || frameBytes == 0) {
        return NULL;
    }
    VibeDST *dst = calloc(1, sizeof *dst);
    if (dst) {
        dst->channels = channels;
        dst->frameBytes = frameBytes;
    }
    return dst;
}

void VibeDSTFree(VibeDST *dst) {
    free(dst);
}

bool VibeDSTDecodeFrame(VibeDST *dst, const uint8_t *frame, size_t size, uint8_t *out) {
    static const int filterPredictors[3][3] = {{-8}, {-16, 8}, {-9, -5, 6}};
    static const int tablePredictors[3][3] = {{-8}, {-16, 8}, {-24, 24, -8}};
    const unsigned channels = dst->channels;
    const size_t bytes = channels * dst->frameBytes;
    if (size == 0) {
        return false;
    }
    VibeDSTBits in = {frame, size * 8, 0};
    if (!VibeDSTBit(&in)) {
        // A frame DST could not shrink holds its DSD plain, after one byte.
        if ((frame[0] & 0x3F) || size - 1 < bytes) {
            return false;
        }
        memcpy(out, frame + 1, bytes);
        return true;
    }
    // One segmentation for filters and tables, for every channel, of one segment.
    if (VibeDSTTake(&in, 3) != 7) {
        return false;
    }
    unsigned filterOf[kVibeDSTMaxChannels], tableOf[kVibeDSTMaxChannels];
    bool half[kVibeDSTMaxChannels];
    bool same = VibeDSTBit(&in);
    if (!VibeDSTReadMap(&in, channels, filterOf, &dst->filters.count)) {
        return false;
    }
    if (same) {
        memcpy(tableOf, filterOf, sizeof tableOf);
        dst->tables.count = dst->filters.count;
    }
    else if (!VibeDSTReadMap(&in, channels, tableOf, &dst->tables.count)) {
        return false;
    }
    for (unsigned c = 0; c < channels; c++) {
        half[c] = VibeDSTBit(&in);
    }
    if (!VibeDSTReadSets(&in, &dst->filters, filterPredictors, 7, 9, true)
            || !VibeDSTReadSets(&in, &dst->tables, tablePredictors, 6, 7, false) || VibeDSTBit(&in)) {
        return false;
    }
    VibeDSTBuildSums(dst);
    VibeDSTArithmetic coder = {4095, VibeDSTTake(&in, 12)};
    // The code opens with one bit that carries nothing. Its probability is
    // the first filter value's low seven bits, reversed.
    VibeDSTDecodeBit(&coder, &in, (__builtin_bitreverse8((uint8_t)(dst->filters.value[0][0] & 127)) >> 1) + 1);
    uint8_t history[kVibeDSTMaxChannels][kTapBytes];
    memset(history, 0xAA, sizeof history);
    memset(out, 0, bytes);
    for (size_t i = 0; i < dst->frameBytes * 8; i++) {
        for (unsigned c = 0; c < channels; c++) {
            const unsigned f = filterOf[c], t = tableOf[c];
            uint8_t *past = history[c];
            int predicted = 0;
            for (unsigned b = 0; b < kTapBytes; b++) {
                predicted += dst->sums[f][b][past[b]];
            }
            // The sum wraps at 16 bits, as the format's does.
            predicted = (int16_t)predicted;
            unsigned probability = 128;
            if (!half[c] || i >= dst->filters.length[f]) {
                unsigned index = (unsigned)abs(predicted) >> 3, last = dst->tables.length[t] - 1;
                probability = (unsigned)dst->tables.value[t][index < last ? index : last];
            }
            // The table holds the odds of a miss, which the code spells 0.
            unsigned hit = VibeDSTDecodeBit(&coder, &in, probability);
            unsigned bit = (predicted < 0) ^ hit;
            out[(i >> 3) * channels + c] |= (uint8_t)(bit << (7 - (i & 7)));
            uint64_t low, high;
            memcpy(&low, past, 8);
            memcpy(&high, past + 8, 8);
            high = high << 1 | low >> 63;
            low = low << 1 | bit;
            memcpy(past, &low, 8);
            memcpy(past + 8, &high, 8);
        }
    }
    return true;
}
