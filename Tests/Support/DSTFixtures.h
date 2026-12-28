//
//  DSTFixtures.h
//  vibe-libs
//
//  A DST encoder for the tests, since none is at hand, and the DSDIFF files
//  and SACD images that carry its frames. `variant` picks each frame's
//  options, so a run of frames covers them: shared and separate sets, plain
//  and coded values, half probability, segments, and frames stored plain. ffmpeg's
//  decoder reads what it writes (docs/sacd.md).
//

#import <Foundation/Foundation.h>

#include <math.h>
#include <stdlib.h>
#include <string.h>

typedef struct {
    uint8_t *bits; // one a byte
    size_t count, capacity;
} VibeDSTWriter;

static inline void VibeDSTPut(VibeDSTWriter *w, unsigned value, unsigned count) {
    while (count--) {
        if (w->count == w->capacity) {
            w->capacity = w->capacity ? w->capacity * 2 : 65536;
            w->bits = (uint8_t *)realloc(w->bits, w->capacity);
        }
        w->bits[w->count++] = value >> count & 1;
    }
}

static inline unsigned VibeDSTBitLength(size_t value) {
    return value ? 32 - (unsigned)__builtin_clz((unsigned)value) : 0;
}

// Each channel's set, for every one of its `segments`.
static inline void VibeDSTPutMap(VibeDSTWriter *w, const unsigned *map, unsigned channels, const unsigned *segments) {
    unsigned any = 0, count = 1;
    for (unsigned c = 0; c < channels; c++) any |= map[c] || segments[c] != segments[0];
    VibeDSTPut(w, any == 0, 1);
    for (unsigned c = 0; c < (any ? channels : 1); c++) {
        for (unsigned s = c == 0; s < segments[c]; s++) {
            VibeDSTPut(w, map[c], VibeDSTBitLength(count));
            count += map[c] == count;
        }
    }
}

// `segments` for each channel, all but the last of them `length` bytes long.
static inline void VibeDSTPutSegments(VibeDSTWriter *w, const unsigned *segments, unsigned channels, size_t frameBytes,
                                      size_t least, size_t length) {
    bool same = true, stated = false;
    for (unsigned c = 1; c < channels; c++) same &= segments[c] == segments[0];
    VibeDSTPut(w, same, 1);
    for (unsigned c = 0; c < (same ? 1 : channels); c++) {
        size_t left = frameBytes - least;
        for (unsigned s = 1; s < segments[c]; s++) {
            VibeDSTPut(w, 0, 1);
            if (!stated) VibeDSTPut(w, (unsigned)length / 2, VibeDSTBitLength(left)); // two units a segment
            stated = true;
            VibeDSTPut(w, 2, VibeDSTBitLength(left / (length / 2)));
            left -= length;
        }
        VibeDSTPut(w, 1, 1);
    }
}

static inline void VibeDSTPutValues(VibeDSTWriter *w, const int *value, unsigned length, unsigned lengthBits,
                                    unsigned valueBits, int offset, const int predictors[3][3], unsigned order) {
    VibeDSTPut(w, length - 1, lengthBits);
    if (offset == 1 && length == 1) return; // a table of one entry states nothing more
    if (order >= length) order = 0;
    VibeDSTPut(w, order > 0, 1);
    if (order) VibeDSTPut(w, order - 1, 2);
    unsigned plain = order ? order : length;
    for (unsigned i = 0; i < plain; i++) {
        VibeDSTPut(w, (unsigned)(value[i] - offset) & ((1u << valueBits) - 1), valueBits);
    }
    if (!order) return;
    const unsigned low = 4;
    VibeDSTPut(w, low, 3);
    for (unsigned i = order; i < length; i++) {
        int sum = 0;
        for (unsigned k = 0; k < order; k++) sum += predictors[order - 1][k] * value[i - k - 1];
        int code = value[i] + (sum >= 0 ? (sum + 4) / 8 : -((3 - sum) / 8));
        unsigned size = (unsigned)abs(code);
        for (unsigned z = 0; z < size >> low; z++) VibeDSTPut(w, 0, 1);
        VibeDSTPut(w, 1, 1);
        VibeDSTPut(w, size & ((1u << low) - 1), low);
        if (size) VibeDSTPut(w, code < 0, 1);
    }
}

typedef struct {
    unsigned range, low;
} VibeDSTCoder;

static inline void VibeDSTEncodeBit(VibeDSTCoder *coder, VibeDSTWriter *w, unsigned probability, unsigned bit) {
    unsigned part = (coder->range >> 8 | (coder->range >> 7 & 1)) * probability, rest = coder->range - part;
    if (bit) {
        coder->range = rest;
    }
    else {
        coder->low += rest;
        coder->range = part;
        if (coder->low >> 12) {
            coder->low &= 0xFFF;
            for (size_t i = w->count; i-- > 0 && !(w->bits[i] ^= 1);) {}
        }
    }
    while (coder->range < 2048) {
        VibeDSTPut(w, coder->low >> 11, 1);
        coder->low = coder->low << 1 & 0xFFF;
        coder->range <<= 1;
    }
}

// A channel's bit `i` as ±1, with DST's 0xAA history before the frame.
static inline int VibeDSTSign(const uint8_t *dsd, unsigned channels, unsigned c, long i) {
    if (i < 0) return (-i) & 1 ? -1 : 1;
    return dsd[(i >> 3) * channels + c] >> (7 - (i & 7)) & 1 ? 1 : -1;
}

// `length` linear prediction values for channel `c`, scaled to 9 bits.
static inline void VibeDSTFitFilter(const uint8_t *dsd, unsigned channels, unsigned c, size_t bits, unsigned length, int *out) {
    double r[129] = {0}, a[129] = {0}, error;
    for (unsigned lag = 0; lag <= length; lag++) {
        for (size_t i = lag; i < bits; i += 3) {
            r[lag] += VibeDSTSign(dsd, channels, c, (long)i) * VibeDSTSign(dsd, channels, c, (long)(i - lag));
        }
    }
    error = r[0] * 1.0001;
    for (unsigned m = 1; m <= length; m++) {
        double k = r[m], next[129];
        for (unsigned j = 1; j < m; j++) k -= a[j] * r[m - j];
        k /= error;
        memcpy(next, a, sizeof next);
        next[m] = k;
        for (unsigned j = 1; j < m; j++) next[j] = a[j] - k * a[m - j];
        memcpy(a, next, sizeof a);
        error *= 1 - k * k;
    }
    for (unsigned j = 0; j < length; j++) {
        out[j] = (int)MAX(-256, MIN(255, lround(a[j + 1] * 100)));
    }
}

// One frame of `frameBytes` bytes a channel at `dsd`, a byte of each channel in turn.
static inline NSData *VibeDSTEncodeFrame(const uint8_t *dsd, unsigned channels, size_t frameBytes, unsigned variant) {
    static const int filterPredictors[3][3] = {{-8}, {-16, 8}, {-9, -5, 6}};
    static const int tablePredictors[3][3] = {{-8}, {-16, 8}, {-24, 24, -8}};
    if (variant % 7 == 6) {
        NSMutableData *plain = [NSMutableData dataWithLength:1];
        [plain appendBytes:dsd length:channels * frameBytes];
        return plain;
    }
    static const unsigned lengths[4] = {32, 1, 17, 128};
    const size_t bits = frameBytes * 8;
    const unsigned length = lengths[variant % 4];
    unsigned filterOf[6], tableOf[6], half[6], entries[6];
    for (unsigned c = 0; c < channels; c++) {
        filterOf[c] = variant & 1 ? c : 0;
        tableOf[c] = variant & 2 ? c : 0;
        half[c] = (variant >> 2 ^ c) & 1;
        entries[c] = variant % 3 == 1 && c && c + 1 == channels ? 1 : 64; // more would save nothing
    }
    bool same = memcmp(filterOf, tableOf, channels * sizeof *filterOf) == 0;
    int filters[6][128] = {{0}}, tables[6][64];
    long misses[6][64] = {{0}}, seen[6][64] = {{0}};
    for (unsigned c = 0; c < channels; c++) {
        if (c == 0 || filterOf[c]) VibeDSTFitFilter(dsd, channels, c, bits, length, filters[filterOf[c]]);
    }
    int16_t *sums = (int16_t *)malloc(bits * channels * sizeof *sums);
    for (unsigned c = 0; c < channels; c++) {
        for (size_t i = 0; i < bits; i++) {
            int sum = 0;
            for (unsigned t = 0; t < length; t++) sum += filters[filterOf[c]][t] * VibeDSTSign(dsd, channels, c, (long)i - 1 - t);
            sums[i * channels + c] = (int16_t)sum;
            unsigned index = MIN((unsigned)abs(sums[i * channels + c]) >> 3, entries[tableOf[c]] - 1);
            seen[tableOf[c]][index]++;
            misses[tableOf[c]][index] += (sums[i * channels + c] >= 0) != (VibeDSTSign(dsd, channels, c, (long)i) > 0);
        }
    }
    unsigned filterCount = variant & 1 ? channels : 1, tableCount = variant & 2 ? channels : 1;
    for (unsigned s = 0; s < tableCount; s++) {
        if (entries[s] == 1) {
            tables[s][0] = 128;
            continue;
        }
        for (unsigned i = 0; i < entries[s]; i++) {
            tables[s][i] = seen[s][i] ? (int)MAX(1, MIN(128, 256 * misses[s][i] / seen[s][i])) : 1;
        }
    }
    VibeDSTWriter w = {0};
    // Segments repeat their channel's set, so only the syntax changes.
    unsigned filterSegments[6], tableSegments[6];
    for (unsigned c = 0; c < channels; c++) {
        filterSegments[c] = 1 + (variant / 4 % 3 == 1 ? 2 : variant / 4 % 3 == 2 ? c % 2 : 0);
        tableSegments[c] = variant / 8 % 2 ? 8 - c % 2 : filterSegments[c];
    }
    bool sameSegments = memcmp(filterSegments, tableSegments, channels * sizeof(unsigned)) == 0;
    same &= sameSegments;
    VibeDSTPut(&w, 1, 1);
    VibeDSTPut(&w, sameSegments, 1);
    VibeDSTPutSegments(&w, filterSegments, channels, frameBytes, 128, 600);
    if (!sameSegments) VibeDSTPutSegments(&w, tableSegments, channels, frameBytes, 4, 38);
    VibeDSTPut(&w, same, 1);
    VibeDSTPutMap(&w, filterOf, channels, filterSegments);
    if (!same) VibeDSTPutMap(&w, tableOf, channels, tableSegments);
    for (unsigned c = 0; c < channels; c++) VibeDSTPut(&w, half[c], 1);
    for (unsigned s = 0; s < filterCount; s++) {
        VibeDSTPutValues(&w, filters[s], length, 7, 9, 0, filterPredictors, (variant + s) % 4);
    }
    for (unsigned s = 0; s < tableCount; s++) {
        VibeDSTPutValues(&w, tables[s], entries[s], 6, 7, 1, tablePredictors, (variant / 2 + s) % 4);
    }
    VibeDSTPut(&w, 0, 1);
    VibeDSTCoder coder = {4095, 0};
    VibeDSTEncodeBit(&coder, &w, (__builtin_bitreverse8((uint8_t)(filters[0][0] & 127)) >> 1) + 1, 0);
    for (size_t i = 0; i < bits; i++) {
        for (unsigned c = 0; c < channels; c++) {
            int sum = sums[i * channels + c];
            unsigned index = MIN((unsigned)abs(sum) >> 3, entries[tableOf[c]] - 1);
            unsigned probability = half[c] && i < length ? 128 : (unsigned)tables[tableOf[c]][index];
            unsigned bit = VibeDSTSign(dsd, channels, c, (long)i) > 0;
            VibeDSTEncodeBit(&coder, &w, probability, (sum < 0) ^ bit);
        }
    }
    VibeDSTPut(&w, coder.low, 12);
    NSMutableData *frame = [NSMutableData dataWithLength:(w.count + 7) / 8];
    uint8_t *bytes = (uint8_t *)frame.mutableBytes;
    for (size_t i = 0; i < w.count; i++) bytes[i / 8] |= (uint8_t)(w.bits[i] << (7 - i % 8));
    free(w.bits);
    free(sums);
    return frame;
}

#pragma mark - DSDIFF

static inline void VibeAppendBE(NSMutableData *data, uint64_t value, int bytes) {
    while (bytes--) {
        uint8_t byte = (uint8_t)(value >> (8 * bytes));
        [data appendBytes:&byte length:1];
    }
}

static inline void VibeAppendDFFChunk(NSMutableData *file, const char *name, NSData *body) {
    [file appendBytes:name length:4];
    VibeAppendBE(file, body.length, 8);
    [file appendData:body];
    if (body.length & 1) VibeAppendBE(file, 0, 1);
}

// Channel IDs for 1, 2, 5, and 6 channels.
static inline const char *VibeDFFChannelIDs(unsigned channels) {
    return channels == 1 ? "C000" : channels == 2 ? "SLFTSRGT" : channels == 5 ? "MLFTMRGTC   LS  RS  " : "MLFTMRGTC   LFE LS  RS  ";
}

// `dsd` holds a byte of each channel in turn, most significant bit first:
// whole frames of 1/75 s when `dst`.
static inline NSData *VibeDFFFile(NSData *dsd, unsigned channels, uint32_t rate, BOOL dst) {
    NSMutableData *prop = [NSMutableData dataWithBytes:"SND " length:4], *body = [NSMutableData data];
    VibeAppendBE(body, rate, 4);
    VibeAppendDFFChunk(prop, "FS  ", body);
    body = [NSMutableData data];
    VibeAppendBE(body, channels, 2);
    [body appendBytes:VibeDFFChannelIDs(channels) length:4 * channels];
    VibeAppendDFFChunk(prop, "CHNL", body);
    body = [NSMutableData dataWithBytes:dst ? "DST \013DST Encoded" : "DSD \016not compressed" length:dst ? 16 : 19];
    VibeAppendDFFChunk(prop, "CMPR", body);
    NSMutableData *form = [NSMutableData dataWithBytes:"DSD " length:4];
    body = [NSMutableData data];
    VibeAppendBE(body, 0x01050000, 4);
    VibeAppendDFFChunk(form, "FVER", body);
    VibeAppendDFFChunk(form, "PROP", prop);
    if (dst) {
        size_t frameBytes = rate / 600, whole = frameBytes * channels, frames = dsd.length / whole;
        NSMutableData *sound = [NSMutableData data];
        body = [NSMutableData data];
        VibeAppendBE(body, frames, 4);
        VibeAppendBE(body, 75, 2);
        VibeAppendDFFChunk(sound, "FRTE", body);
        for (size_t f = 0; f < frames; f++) {
            VibeAppendDFFChunk(sound, "DSTF", VibeDSTEncodeFrame((const uint8_t *)dsd.bytes + f * whole, channels, frameBytes, (unsigned)f));
        }
        VibeAppendDFFChunk(form, "DST ", sound);
    }
    else {
        VibeAppendDFFChunk(form, "DSD ", dsd);
    }
    NSMutableData *file = [NSMutableData data];
    VibeAppendDFFChunk(file, "FRM8", form);
    return file;
}

#pragma mark - A disc image

// The bytes `value` takes at `at` in `data`.
static inline void VibePutBE(NSMutableData *data, size_t at, uint64_t value, int bytes) {
    uint8_t *out = (uint8_t *)data.mutableBytes + at;
    while (bytes--) *out++ = (uint8_t)(value >> (8 * bytes));
}

static inline void VibePutSACDTime(NSMutableData *data, size_t at, uint32_t time) {
    VibePutBE(data, at, time / 75 / 60, 1);
    VibePutBE(data, at + 1, time / 75 % 60, 1);
    VibePutBE(data, at + 2, time % 75, 1);
}

// An image with one area of `dsd`'s frames, the first at `firstTime`, and a
// track at each of `starts`, in frames of the audio. `header` is the
// bytes before each sector's data: 0, 6, or 12, which adds a 4-byte trailer.
static inline NSData *VibeSACDImage(NSData *dsd, unsigned channels, BOOL dst, NSArray<NSNumber *> *starts,
                                    NSArray<NSString *> *titles, uint32_t firstTime, unsigned header) {
    enum { kSector = 2048, kArea = 540, kAreaSectors = 5, kAudio = kArea + kAreaSectors };
    const size_t whole = 4704 * channels, frames = dsd.length / whole;
    NSMutableData *audio = [NSMutableData data];
    NSMutableArray<NSData *> *coded = [NSMutableArray array];
    for (size_t f = 0; f < frames; f++) {
        const uint8_t *bytes = (const uint8_t *)dsd.bytes + f * whole;
        [coded addObject:dst ? VibeDSTEncodeFrame(bytes, channels, 4704, (unsigned)f) : [NSData dataWithBytes:bytes length:whole]];
    }
    // Each sector takes what fits of the frames in turn, seven packets at most.
    size_t frame = 0, done = 0;
    while (frame < frames) {
        struct { size_t frame, from, size; } packets[7];
        unsigned count = 0, begun = 0;
        size_t used = 1;
        while (frame < frames && count < 6) {
            size_t head = 2 + (done == 0 ? (dst ? 4 : 3) : 0);
            if (used + head + 1 > kSector) break;
            size_t size = MIN(coded[frame].length - done, kSector - used - head);
            packets[count].frame = frame;
            packets[count].from = done;
            packets[count++].size = size;
            begun += done == 0;
            used += head + size;
            done += size;
            if (done == coded[frame].length) {
                frame++;
                done = 0;
            }
        }
        NSMutableData *sector = [NSMutableData data];
        VibeAppendBE(sector, count << 5 | begun << 2 | (dst ? 1 : 0), 1);
        for (unsigned p = 0; p < count; p++) VibeAppendBE(sector, (packets[p].from == 0) << 15 | 2 << 11 | packets[p].size, 2);
        for (unsigned p = 0; p < count; p++) {
            if (packets[p].from) continue;
            uint32_t time = firstTime + (uint32_t)packets[p].frame;
            VibeAppendBE(sector, time / 4500, 1);
            VibeAppendBE(sector, time / 75 % 60, 1);
            VibeAppendBE(sector, time % 75, 1);
            if (dst) VibeAppendBE(sector, 0, 1);
        }
        for (unsigned p = 0; p < count; p++) {
            [sector appendBytes:(const uint8_t *)coded[packets[p].frame].bytes + packets[p].from length:packets[p].size];
        }
        sector.length = kSector;
        [audio appendData:sector];
    }
    NSMutableData *image = [NSMutableData dataWithLength:kAudio * kSector];
    const size_t master = 510 * kSector, text = master + kSector, area = kArea * kSector;
    size_t areaField = channels == 2 ? 64 : 72;
    memcpy((char *)image.mutableBytes + master, "SACDMTOC", 8);
    VibePutBE(image, master + areaField, kArea, 4);
    VibePutBE(image, master + (channels == 2 ? 84 : 86), kAreaSectors, 2);
    memcpy((char *)image.mutableBytes + text, "SACDText", 8);
    VibePutBE(image, text + 16, 64, 2);
    VibePutBE(image, text + 18, 96, 2);
    strcpy((char *)image.mutableBytes + text + 64, "Test Album");
    strcpy((char *)image.mutableBytes + text + 96, "Test Artist");
    memcpy((char *)image.mutableBytes + area, channels == 2 ? "TWOCHTOC" : "MULCHTOC", 8);
    VibePutBE(image, area + 20, 4, 1);
    VibePutBE(image, area + 21, dst ? 0 : 2, 1);
    VibePutBE(image, area + 32, channels, 1);
    VibePutBE(image, area + 69, starts.count, 1);
    VibePutBE(image, area + 72, kAudio, 4);
    VibePutBE(image, area + 76, kAudio + audio.length / kSector, 4);
    VibePutBE(image, area + 80, 1, 1);
    memcpy((char *)image.mutableBytes + area + 88, "en\002", 3);
    size_t names = area + kSector, at = 1024, list = area + 3 * kSector;
    memcpy((char *)image.mutableBytes + names, "SACDTTxt", 8);
    memcpy((char *)image.mutableBytes + list - kSector, "SACDTRL1", 8);
    memcpy((char *)image.mutableBytes + list, "SACDTRL2", 8);
    for (NSUInteger t = 0; t < starts.count; t++) {
        uint32_t start = starts[t].unsignedIntValue;
        uint32_t end = t + 1 < starts.count ? starts[t + 1].unsignedIntValue : (uint32_t)frames;
        VibePutSACDTime(image, list + 8 + 4 * t, firstTime + start);
        VibePutSACDTime(image, list + 8 + 4 * (255 + t), end - start);
        VibePutBE(image, names + 8 + 2 * t, at, 2);
        VibePutBE(image, names + at, 2, 1);
        at += 4;
        for (int type = 1; type <= 2; type++) {
            NSData *name = [type == 1 ? titles[t] : @"Track Artist" dataUsingEncoding:NSISOLatin1StringEncoding];
            VibePutBE(image, names + at, type << 8 | 0x20, 2);
            memcpy((char *)image.mutableBytes + names + at + 2, name.bytes, name.length);
            at += (2 + name.length + 1 + 3) & ~(size_t)3;
        }
    }
    [image appendData:audio];
    // The last sector's room holds padding, with a stamp of its own (ParseSector).
    NSMutableData *padding = [NSMutableData dataWithLength:kSector];
    VibePutBE(padding, 0, 1 << 5 | 1 << 2 | (dst ? 1 : 0), 1);
    VibePutBE(padding, 1, 1 << 15 | 7 << 11 | 672, 2);
    VibePutBE(padding, 3, 0xFFFFFF, 3);
    [image appendData:padding];
    if (!header) return image;
    const size_t stride = header + kSector + (header == 12 ? 4 : 0);
    NSMutableData *wide = [NSMutableData dataWithLength:image.length / kSector * stride];
    for (size_t s = 0; s < image.length / kSector; s++) {
        memcpy((uint8_t *)wide.mutableBytes + s * stride + header, (const uint8_t *)image.bytes + s * kSector, kSector);
    }
    return wide;
}
