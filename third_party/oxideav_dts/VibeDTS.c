// DTS Coherent Acoustics, Core. See ETSI TS 102 114 sections 5.3–5.5,
// annexes C and D, and the OxideAV notice in THIRD-PARTY-NOTICES.md.
#include "VibeDTS.h"

#include <math.h>
#include <stdlib.h>
#include <string.h>

typedef const int8_t (*Book)[2];
#include "VibeDTSTables.h"

enum { Bands = 32, MaxChannels = 5, MaxBlocks = 128, MaxSamples = Bands * MaxBlocks,
       MaxPacket = ((16384 * 8 + 13) / 14) * 2 };

typedef struct {
    const uint8_t *bytes;
    unsigned left, bits;
    uint64_t value;
    bool little, packed, failed;
} Bits;

// 14-bit streams store each word sign-extended to 16 bits. Drop the two
// padding bits here, so the frame parser always sees the same bit order.
static unsigned take(Bits *b, unsigned width) {
    while (b->bits < width) {
        if (b->left < 2) {
            b->failed = true;
            return 0;
        }
        unsigned word = (b->bytes[b->little] << 8) | b->bytes[!b->little];
        b->bytes += 2;
        b->left -= 2;
        unsigned n = b->packed ? 14 : 16;
        b->value = (b->value << n) | (word & ((1u << n) - 1));
        b->bits += n;
    }
    b->bits -= width;
    return (unsigned)(b->value >> b->bits) & ((1u << width) - 1);
}

static int signedBits(Bits *b, unsigned width) {
    int sign = 1 << (width - 1);
    return ((int)take(b, width) ^ sign) - sign;
}

static int symbol(Bits *b, Book book) {
    for (;;) {
        int branch = (*book)[take(b, 1)];
        if (branch <= 0) return -64 - branch;
        book += branch;
    }
}

static Bits start(const uint8_t *bytes, unsigned count) {
    Bits b = {.bytes = bytes, .left = count,
              .little = bytes[0] == 0xfe || bytes[0] == 0xff,
              .packed = bytes[0] == 0x1f || bytes[0] == 0xff};
    if (take(&b, 16) != 0x7ffe || take(&b, 16) != 0x8001) b.failed = true;
    return b;
}

bool VibeDTSStartsHere(const uint8_t header[6]) {
    Bits b = start(header, 6);
    return !b.failed && take(&b, 6) == 63;
}

typedef struct {
    unsigned mode, rate, blocks, bytes, lfe, channels;
    bool crc, dynamic, sync, history, perfect, lossless, frontSum, surroundSum;
} Header;

static bool parseHeader(Bits *b, Header *h) {
    static const unsigned rates[] = {0, 8000, 16000, 32000, 0, 0, 11025, 22050, 44100, 0, 0, 12000, 24000, 48000, 0, 0};
    static const unsigned channels[] = {1, 2, 2, 2, 2, 3, 3, 4, 4, 5};
    if (b->failed || take(b, 6) != 63) return false;
    h->crc = take(b, 1);
    h->blocks = take(b, 7) + 1;
    h->bytes = take(b, 14) + 1;
    h->mode = take(b, 6);
    h->rate = rates[take(b, 4)];
    h->lossless = take(b, 5) == 31;
    take(b, 1);
    h->dynamic = take(b, 1);
    take(b, 7); // time code, auxiliary data, HDCD, and extensions
    h->sync = take(b, 1);
    h->lfe = take(b, 2);
    h->history = take(b, 1);
    if (h->crc) take(b, 16);
    h->perfect = take(b, 1);
    take(b, 9); // version, copy history, and source depth
    h->frontSum = take(b, 1) || h->mode == 3;
    h->surroundSum = take(b, 1);
    take(b, 4);
    if (b->failed || h->mode > 9 || !h->rate || h->lfe == 3 || h->bytes < 95 || h->blocks % 8) return false;
    h->channels = channels[h->mode];
    if (b->packed) h->bytes = ((h->bytes * 8 + 13) / 14) * 2;
    return true;
}

typedef struct {
    int prediction;
    unsigned bits, transition;
    double scale[2];
} Band;

typedef struct {
    unsigned bands, low, joint, transitionBook, scaleBook, allocationBook, jointBook;
    unsigned selector[11];
    double adjustment[11];
    Band band[Bands];
    double samples[32][Bands];
} Channel;

typedef struct {
    double past[Bands][4];
    double filter[16][Bands];
    double carry[Bands];
    unsigned row;
} History;

struct VibeDTS {
    VibeDTSReadBytes read;
    void *user;
    int64_t offset, position, length, packet;
    Header header;
    unsigned stride;
    uint8_t data[MaxPacket];
    Channel channel[MaxChannels];
    History history[MaxChannels];
    double bass[8];
    double cosine[Bands][Bands];
    float pcm[MaxChannels + 1][MaxSamples];
};

// Primary coding header. The last selector for each allocation uses a
// block code or signed integers and carries no scale adjustment.
static bool coding(Bits *b, const Header *h, Channel *c) {
    unsigned n = h->channels;
    if (take(b, 3) + 1 != n) return false;
    for (unsigned i = 0; i < n; i++) c[i].bands = take(b, 5) + 2;
    for (unsigned i = 0; i < n; i++) c[i].low = take(b, 5) + 1;
    for (unsigned i = 0; i < n; i++) c[i].joint = take(b, 3);
    for (unsigned i = 0; i < n; i++) c[i].transitionBook = take(b, 2);
    for (unsigned i = 0; i < n; i++) c[i].scaleBook = take(b, 3);
    for (unsigned i = 0; i < n; i++) {
        c[i].allocationBook = take(b, 3);
        if (c[i].bands > Bands || c[i].low > c[i].bands || c[i].joint > n ||
            c[i].scaleBook == 7 || c[i].allocationBook == 7) return false;
    }
    for (unsigned j = 1; j <= 10; j++) {
        unsigned width = j == 1 ? 1 : j < 6 ? 2 : 3;
        for (unsigned i = 0; i < n; i++) c[i].selector[j] = take(b, width);
    }
    static const double adjustment[] = {1, 1.125, 1.25, 1.4375};
    for (unsigned j = 1; j <= 10; j++) {
        for (unsigned i = 0; i < n; i++) {
            c[i].adjustment[j] = sampleBooks[j][c[i].selector[j]] ? adjustment[take(b, 2)] : 1;
        }
    }
    if (h->crc) take(b, 16);
    return !b->failed;
}

static double scale(Bits *b, unsigned book, int *index) {
    *index = book < 5 ? *index + symbol(b, scaleBooks[book]) : (int)take(b, book + 1);
    if (*index < 0 || *index >= (book == 6 ? 125 : 63)) {
        b->failed = true;
        return 0;
    }
    return book == 6 ? RMS_7BIT[*index] : RMS_6BIT[*index];
}

static bool sideInfo(Bits *b, const Header *h, Channel *c, unsigned groups) {
    unsigned n = h->channels;
    for (unsigned i = 0; i < n; i++) {
        memset(c[i].band, 0, sizeof c[i].band);
        memset(c[i].samples, 0, sizeof c[i].samples);
        for (unsigned j = 0; j < c[i].bands; j++) c[i].band[j].prediction = (int)take(b, 1) - 1;
    }
    for (unsigned i = 0; i < n; i++) {
        for (unsigned j = 0; j < c[i].bands; j++) {
            if (c[i].band[j].prediction == 0) c[i].band[j].prediction = (int)take(b, 12);
        }
    }
    for (unsigned i = 0; i < n; i++) {
        unsigned book = c[i].allocationBook;
        for (unsigned j = 0; j < c[i].low; j++) {
            unsigned bits = book < 5 ? (unsigned)symbol(b, allocationBooks[book]) : take(b, book - 1);
            if (bits > 26) return false;
            c[i].band[j].bits = bits;
        }
    }
    if (groups > 1) {
        for (unsigned i = 0; i < n; i++) {
            for (unsigned j = 0; j < c[i].low; j++) {
                Band *band = &c[i].band[j];
                if (band->bits) band->transition = symbol(b, transitionBooks[c[i].transitionBook]);
            }
        }
    }
    for (unsigned i = 0; i < n; i++) {
        int index = 0;
        for (unsigned j = 0; j < c[i].bands; j++) {
            Band *band = &c[i].band[j];
            if (j < c[i].low && !band->bits) continue;
            band->scale[0] = scale(b, c[i].scaleBook, &index);
            if (band->transition) band->scale[1] = scale(b, c[i].scaleBook, &index);
        }
    }
    for (unsigned i = 0; i < n; i++) {
        if (c[i].joint) c[i].jointBook = take(b, 3);
    }
    for (unsigned i = 0; i < n; i++) {
        if (!c[i].joint) continue;
        unsigned book = c[i].jointBook;
        if (book == 7) return false;
        for (unsigned j = c[i].bands; j < c[c[i].joint - 1].bands; j++) {
            int value = book < 5 ? symbol(b, scaleBooks[book]) : (int)take(b, book + 1);
            if (value < -64 || value > 64) return false;
            c[i].band[j].scale[0] = JOIN_SCALE_FACTOR[value + 64];
        }
    }
    if (h->dynamic) take(b, 8); // leave dynamic range intact
    if (h->crc) take(b, 16);
    return !b->failed;
}

// Prediction and reconstruction each use signed 24-bit subband samples.
// A peak that exceeds either limit must not feed back into the next sample.
static double limit24(double x) {
    return x < -8388608 ? -8388608 : x > 8388607 ? 8388607 : x;
}

static bool lowBand(Bits *b, const Header *h, Channel *c, History *history, unsigned j, unsigned group) {
    Band *band = &c->band[j];
    unsigned bits = band->bits;
    Book book = bits <= 10 ? sampleBooks[bits][c->selector[bits]] : NULL;
    int values[8] = {0};
    if (book) {
        for (int i = 0; i < 8; i++) values[i] = symbol(b, book);
    } else if (bits >= 8) {
        for (int i = 0; i < 8; i++) values[i] = signedBits(b, bits - 3);
    } else if (bits) {
        static const unsigned widths[] = {0, 7, 10, 12, 13, 15, 17, 19};
        static const int levels[] = {0, 3, 5, 7, 9, 13, 17, 25};
        int base = levels[bits];
        for (int i = 0; i < 8; i += 4) {
            int code = take(b, widths[bits]);
            for (int k = 0; k < 4; k++) {
                values[i + k] = code % base - base / 2;
                code /= base;
            }
            if (code) return false;
        }
    }
    const uint32_t *steps = h->lossless ? STEP_SIZE_LOSSLESS : STEP_SIZE_LOSSY;
    double factor = steps[bits] / 4194304.0 * band->scale[band->transition && group >= band->transition];
    if (book) factor *= c->adjustment[bits];
    double *past = history->past[j];
    for (int i = 0; i < 8; i++) {
        double value = limit24(factor * values[i]);
        if (band->prediction >= 0) {
            const int16_t *coeff = ADPCM_VQ_TABLE[band->prediction];
            double prediction = 0;
            for (int k = 0; k < 4; k++) prediction += coeff[k] / 8192.0 * past[k];
            value = limit24(value + limit24(prediction));
        }
        memmove(past + 1, past, 3 * sizeof(double));
        past[0] = value;
        c->samples[group * 8 + i][j] = value;
    }
    return !b->failed;
}

static float pcm(double value) {
    return (float)fmax(-1, fmin(1, value));
}

static bool bass(Bits *b, VibeDTS *d, unsigned lfe, unsigned groups, float *out) {
    int values[16];
    unsigned count = 2 * lfe * groups;
    for (unsigned i = 0; i < count; i++) values[i] = signedBits(b, 8);
    unsigned index = take(b, 8);
    if (index >= 125 || b->failed) return false;
    double factor = RMS_7BIT[index] * 0.035 / 8388608.0;
    unsigned stride = 128 / lfe;
    const double *coeff = stride == 64 ? RA_COEFF_LFE64 : RA_COEFF_LFE128;
    for (unsigned i = 0; i < count; i++) {
        memmove(d->bass + 1, d->bass, 7 * sizeof(double));
        d->bass[0] = values[i] * factor;
        for (unsigned j = 0; j < stride; j++) {
            double value = 0;
            for (unsigned k = 0; k < 512 / stride; k++) value += d->bass[k] * coeff[j + k * stride];
            *out++ = pcm(value);
        }
    }
    return true;
}

// Each group of 32 subband samples produces 32 PCM frames. The two halves
// of the synthesis filter overlap by one block (annex C.2.5).
static void synthesize(VibeDTS *d, History *history, const double *coeff, const double *bands, float *out) {
    unsigned row = history->row = (history->row + 15) % 16;
    for (int i = 0; i < Bands; i++) {
        double value = 0;
        for (int j = 0; j < Bands; j++) value += bands[j] * d->cosine[i][j];
        history->filter[row][i] = value;
    }
    for (int i = 0; i < Bands; i++) {
        double value = history->carry[i], next = 0;
        for (int j = 0; j < 16; j += 2) {
            const double *x = history->filter[(row + j) % 16];
            value += coeff[j * Bands + i] * (x[i] - x[31 - i]);
            next -= coeff[(j + 1) * Bands + i] * (x[i] + x[31 - i]);
        }
        history->carry[i] = next;
        out[i] = pcm(value * (M_SQRT2 / 65536.0));
    }
}

static void sumDifference(Channel *pair, unsigned rows) {
    for (unsigned row = 0; row < rows; row++) {
        for (unsigned j = 0; j < Bands; j++) {
            double sum = pair[0].samples[row][j], difference = pair[1].samples[row][j];
            pair[0].samples[row][j] = sum + difference;
            pair[1].samples[row][j] = sum - difference;
        }
    }
}

static bool subframe(VibeDTS *d, Bits *b, const Header *h, unsigned *block) {
    Channel *c = d->channel;
    unsigned n = h->channels, groups = take(b, 2) + 1, rows = 8 * groups;
    if (take(b, 3) || *block + rows > h->blocks || !sideInfo(b, h, c, groups)) return false;
    for (unsigned i = 0; i < n; i++) {
        for (unsigned j = c[i].low; j < c[i].bands; j++) {
            const int8_t *vector = HFREQ_VQ_TABLE[take(b, 10)];
            for (unsigned row = 0; row < rows; row++) {
                c[i].samples[row][j] = vector[row] * c[i].band[j].scale[0] / 16;
            }
            for (unsigned k = 0; k < 4; k++) {
                d->history[i].past[j][k] = c[i].samples[rows - 1 - k][j];
            }
        }
    }
    if (h->lfe && !bass(b, d, h->lfe, groups, d->pcm[n] + *block * Bands)) return false;
    for (unsigned g = 0; g < groups; g++) {
        for (unsigned i = 0; i < n; i++) {
            for (unsigned j = 0; j < c[i].low; j++) {
                if (!lowBand(b, h, &c[i], &d->history[i], j, g)) return false;
            }
        }
        if ((h->sync || g + 1 == groups) && take(b, 16) != 0xffff) return false;
    }
    for (unsigned i = 0; i < n; i++) {
        if (!c[i].joint) continue;
        Channel *source = &c[c[i].joint - 1];
        for (unsigned j = c[i].bands; j < source->bands; j++) {
            for (unsigned row = 0; row < rows; row++) {
                c[i].samples[row][j] = source->samples[row][j] * c[i].band[j].scale[0];
            }
        }
    }
    if (h->frontSum && n >= 2) sumDifference(c + (h->mode == 5 || h->mode == 7 || h->mode == 9), rows);
    if (h->surroundSum && h->mode >= 8) sumDifference(c + n - 2, rows);
    for (unsigned i = 0; i < n; i++) {
        for (unsigned row = 0; row < rows; row++) {
            synthesize(d, &d->history[i], h->perfect ? RA_COEFF_LOSSLESS : RA_COEFF_LOSSY,
                       c[i].samples[row], d->pcm[i] + (*block + row) * Bands);
        }
    }
    *block += rows;
    return !b->failed;
}

// A DTS-HD stream can put an extension substream after each Core packet.
// Read just its size (ETSI TS 102 114, section 7.4.1). Zero means plain Core.
static int extensionSize(VibeDTSReadBytes read, void *user, int64_t offset) {
    uint8_t data[10];
    if (!read(user, offset, data, sizeof data)) return -1;
    Bits b = {.bytes = data, .left = sizeof data};
    if (take(&b, 16) != 0x6458 || take(&b, 16) != 0x2025) return 0;
    take(&b, 10); // user data and substream index
    unsigned width = take(&b, 1) ? 12 : 8;
    unsigned header = take(&b, width) + 1;
    unsigned bytes = take(&b, width + 8) + 1;
    if (header < sizeof data || bytes < header) return -1;
    return (int)bytes;
}

static bool decode(VibeDTS *d, int64_t packet) {
    const Header *first = &d->header;
    int64_t offset = d->offset + packet * d->stride;
    if (packet && d->stride != first->bytes &&
        extensionSize(d->read, d->user, offset + first->bytes) != (int)(d->stride - first->bytes)) return false;
    if (!d->read(d->user, offset, d->data, first->bytes)) return false;
    Bits b = start(d->data, first->bytes);
    Header h;
    if (!parseHeader(&b, &h) || h.bytes != first->bytes || h.rate != first->rate ||
        h.blocks != first->blocks || h.mode != first->mode || h.lfe != first->lfe) return false;
    unsigned count = take(&b, 4) + 1, block = 0;
    if (!coding(&b, &h, d->channel)) return false;
    if (!h.history) {
        for (unsigned i = 0; i < h.channels; i++) memset(d->history[i].past, 0, sizeof d->history[i].past);
    }
    for (unsigned i = 0; i < count; i++) {
        if (!subframe(d, &b, &h, &block)) return false;
    }
    return block == h.blocks;
}

VibeDTS *VibeDTSOpen(VibeDTSReadBytes read, void *user, int64_t offset, int64_t size, VibeDTSInfo *info) {
    uint8_t head[16];
    if (offset < 0 || size < (int64_t)sizeof head || INT64_MAX - offset < size ||
        !read(user, offset, head, sizeof head)) return NULL;
    Bits b = start(head, sizeof head);
    Header h;
    if (!parseHeader(&b, &h) || size < h.bytes) return NULL;
    int extension = size - h.bytes >= 10 ? extensionSize(read, user, offset + h.bytes) : 0;
    if (extension < 0 || size - h.bytes < extension) return NULL;
    unsigned stride = h.bytes + (unsigned)extension;
    int64_t packets = size / stride;
    unsigned frames = h.blocks * Bands;
    if (packets > INT64_MAX / frames) return NULL;
    VibeDTS *d = calloc(1, sizeof *d);
    if (!d) return NULL;
    d->read = read;
    d->user = user;
    d->offset = offset;
    d->length = packets * frames;
    d->header = h;
    d->stride = stride;
    for (int i = 0; i < Bands; i++) {
        for (int j = 0; j < Bands; j++) {
            d->cosine[i][j] = 0.25 * cos((2 * i + 1) * (2 * j + 1) * M_PI / 128);
        }
    }
    if (!decode(d, 0)) {
        free(d);
        return NULL;
    }
    static const unsigned masks[] = {4, 3, 3, 3, 3, 7, 0x103, 0x107, 0x33, 0x37};
    *info = (VibeDTSInfo){h.rate, h.channels + !!h.lfe, masks[h.mode] | (h.lfe ? 8 : 0), stride, frames, d->length};
    return d;
}

void VibeDTSClose(VibeDTS *d) {
    free(d);
}

int64_t VibeDTSPosition(const VibeDTS *d) {
    return d->position;
}

// The synthesis filters and the prediction history span packets. Warm them
// from earlier packets on a jump. Sequential reads keep the running state.
static bool loadPacket(VibeDTS *d, int64_t target) {
    if (target == d->packet) return true;
    if (d->packet < 0 || target < d->packet || target - d->packet > 32) {
        memset(d->history, 0, sizeof d->history);
        memset(d->bass, 0, sizeof d->bass);
        d->packet = target > 32 ? target - 33 : -1;
    }
    while (d->packet < target) {
        if (!decode(d, d->packet + 1)) {
            d->packet = -1;
            return false;
        }
        d->packet++;
    }
    return true;
}

bool VibeDTSSeek(VibeDTS *d, int64_t frame) {
    if (frame < 0) frame = 0;
    if (frame > d->length) frame = d->length;
    if (frame < d->length && !loadPacket(d, frame / (d->header.blocks * Bands))) return false;
    d->position = frame;
    return true;
}

uint32_t VibeDTSRead(VibeDTS *d, float *const *planes, bool interleaved, uint32_t count, bool *failed) {
    const Header *h = &d->header;
    unsigned frames = h->blocks * Bands, channels = h->channels + !!h->lfe;
    // Core puts the center first and LFE last. Deliver WAVE channel order.
    bool center = h->mode == 5 || h->mode == 7 || h->mode == 9;
    unsigned lfe = center ? 3 : h->mode == 0 ? 1 : 2;
    uint32_t got = 0;
    *failed = false;
    while (got < count && d->position < d->length) {
        if (!loadPacket(d, d->position / frames)) {
            *failed = true;
            break;
        }
        unsigned at = (unsigned)(d->position % frames);
        unsigned chunk = count - got < frames - at ? count - got : frames - at;
        for (unsigned i = 0; i < channels; i++) {
            unsigned source = i;
            if (center && i < 3) source = (i + 1) % 3;
            if (h->lfe && i >= lfe) source = i == lfe ? h->channels : i - 1;
            const float *from = d->pcm[source] + at;
            if (interleaved) {
                for (unsigned j = 0; j < chunk; j++) planes[0][(size_t)(got + j) * channels + i] = from[j];
            } else {
                memcpy(planes[i] + got, from, chunk * sizeof(float));
            }
        }
        d->position += chunk;
        got += chunk;
    }
    return got;
}
