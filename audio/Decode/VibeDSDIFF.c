//
//  VibeDSDIFF.c
//  vibe-libs
//

#include "VibeDSDIFF.h"
#include "VibeDSD.h"

#include <libkern/OSByteOrder.h>
#include <string.h>

enum { kChunkHeaderBytes = 12 };

typedef struct {
    uint32_t id;
    uint64_t data, end, next; // end is clamped to the parent's
} VibeDFFChunk;

static bool VibeDFFReadChunk(VibeDSFRead read, void *user, uint64_t at, uint64_t limit, VibeDFFChunk *chunk) {
    uint8_t header[kChunkHeaderBytes];
    if (at > limit || limit - at < sizeof header || read(user, at, header, sizeof header) != sizeof header) {
        return false;
    }
    uint64_t size = OSReadBigInt64(header, 4), left = limit - at - sizeof header;
    chunk->id = OSReadBigInt32(header, 0);
    chunk->data = at + sizeof header;
    chunk->end = chunk->data + (size < left ? size : left);
    // Chunks start on even offsets.
    chunk->next = size < left ? chunk->end + (size & 1) : limit;
    return true;
}

static bool VibeDFFParseProperties(VibeDSFRead read, void *user, VibeDFFChunk prop, VibeDFFInfo *info) {
    uint8_t bytes[2 + 4 * kVibeDSFMaxChannels];
    if (prop.end - prop.data < 4 || read(user, prop.data, bytes, 4) != 4 || OSReadBigInt32(bytes, 0) != 'SND ') {
        return false;
    }
    bool compression = false;
    VibeDFFChunk chunk;
    for (uint64_t at = prop.data + 4; VibeDFFReadChunk(read, user, at, prop.end, &chunk); at = chunk.next) {
        uint64_t size = chunk.end - chunk.data;
        if (chunk.id == 'FS  ' && size >= 4) {
            if (read(user, chunk.data, bytes, 4) != 4) return false;
            info->sampleRate = OSReadBigInt32(bytes, 0);
        }
        else if (chunk.id == 'CHNL' && size >= 2) {
            if (read(user, chunk.data, bytes, 2) != 2) return false;
            uint32_t count = OSReadBigInt16(bytes, 0);
            if (count == 0 || count > kVibeDSFMaxChannels || size < 2 + 4 * count
                    || read(user, chunk.data, bytes, 2 + 4 * count) != (ssize_t)(2 + 4 * count)) {
                return false;
            }
            info->channels = count;
            for (uint32_t c = 0; c < count; c++) {
                info->channelIDs[c] = OSReadBigInt32(bytes, 2 + 4 * c);
            }
        }
        else if (chunk.id == 'CMPR' && size >= 4) {
            if (read(user, chunk.data, bytes, 4) != 4) return false;
            uint32_t type = OSReadBigInt32(bytes, 0);
            info->dst = type == 'DST ';
            compression = type == 'DSD ' || info->dst;
        }
    }
    info->rateMultiple = VibeDSDRateMultiple(info->sampleRate);
    return compression && info->channels > 0 && info->rateMultiple > 0;
}

bool VibeDFFParse(VibeDSFRead read, void *user, uint64_t fileLength, VibeDFFInfo *info) {
    memset(info, 0, sizeof *info);
    VibeDFFChunk form, chunk;
    uint8_t bytes[6];
    if (!VibeDFFReadChunk(read, user, 0, fileLength, &form) || form.id != 'FRM8' || form.end - form.data < 4
            || read(user, form.data, bytes, 4) != 4 || OSReadBigInt32(bytes, 0) != 'DSD ') {
        return false;
    }
    bool described = false;
    for (uint64_t at = form.data + 4; VibeDFFReadChunk(read, user, at, form.end, &chunk); at = chunk.next) {
        if (chunk.id == 'PROP') {
            if (!VibeDFFParseProperties(read, user, chunk, info)) return false;
            described = true;
        }
        else if (chunk.id == 'DSD ' && described && !info->dst) {
            info->dataOffset = chunk.data;
            info->dataEnd = chunk.end;
            info->sampleCount = (chunk.end - chunk.data) / info->channels * 8;
            return true;
        }
        else if (chunk.id == 'DST ' && described && info->dst) {
            VibeDFFChunk facts;
            if (!VibeDFFReadChunk(read, user, chunk.data, chunk.end, &facts) || facts.id != 'FRTE'
                    || facts.end - facts.data < 6 || read(user, facts.data, bytes, 6) != 6
                    || OSReadBigInt16(bytes, 4) != 75) {
                return false;
            }
            info->dataOffset = facts.next;
            info->dataEnd = chunk.end;
            // A frame takes 14 bytes at least, its header and padding included.
            uint64_t held = (info->dataEnd - info->dataOffset) / 14;
            uint32_t stated = OSReadBigInt32(bytes, 0);
            info->frames = stated < held ? stated : (uint32_t)held;
            info->sampleCount = (uint64_t)info->frames * (info->sampleRate / 75);
            return true;
        }
    }
    return false;
}

int VibeDFFNextFrame(const VibeDFFInfo *info, VibeDSFRead read, void *user, uint64_t offset,
                     uint64_t *data, uint32_t *size, uint64_t *next) {
    VibeDFFChunk chunk;
    while (offset <= info->dataEnd && info->dataEnd - offset >= kChunkHeaderBytes) {
        if (!VibeDFFReadChunk(read, user, offset, info->dataEnd, &chunk)) {
            return -1;
        }
        if (chunk.id == 'DSTF') {
            uint64_t bytes = chunk.end - chunk.data;
            *data = chunk.data;
            *size = bytes > UINT32_MAX ? UINT32_MAX : (uint32_t)bytes;
            *next = chunk.next;
            return 1;
        }
        // An ID is printable. A hole's zeros are chunks of no size, a walk of 12 bytes at a time.
        if (chunk.id < 0x20202020) {
            return 0;
        }
        offset = chunk.next;
    }
    return 0;
}
