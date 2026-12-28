//
//  VibeSACD.c
//  vibe-libs
//

#include "VibeSACD.h"

#include <libkern/OSByteOrder.h>
#include <stdlib.h>
#include <string.h>

enum { kMasterTOC = 510, kMasterTOCSpacing = 10, kMasterTOCCopies = 3, kMaxAreaTOCSectors = 256, kFramesPerSecond = 75 };

static bool VibeSACDReadSectors(const VibeSACDArea *area, VibeSACDRead read, void *user, uint32_t sector,
                                uint32_t count, uint8_t *out) {
    for (uint32_t i = 0; i < count; i++) {
        uint64_t at = ((uint64_t)sector + i) * area->sectorStride + area->sectorSkip;
        if (read(user, at, out + (size_t)i * kVibeSACDSectorBytes, kVibeSACDSectorBytes) != kVibeSACDSectorBytes) {
            return false;
        }
    }
    return true;
}

static uint32_t VibeSACDTime(const uint8_t *bytes) {
    return ((uint32_t)bytes[0] * 60 + bytes[1]) * kFramesPerSecond + bytes[2];
}

static void VibeSACDCopyText(const uint8_t *bytes, size_t limit, size_t at, char out[kVibeSACDTextBytes]) {
    size_t length = 0;
    while (at + length < limit && bytes[at + length] && length < kVibeSACDTextBytes - 1) {
        length++;
    }
    memcpy(out, bytes + (at < limit ? at : 0), length);
    out[length] = 0;
}

// An audio sector: its packets, and the frames that start in it. A disc's
// last sector can stamp its padding 255:255:255, which is no frame.
typedef struct {
    unsigned packets, starts;
    uint16_t offset[7], length[7];
    bool begins[7], audio[7];
    uint32_t time[7];
} VibeSACDSector;

static bool VibeSACDParseSector(const uint8_t *bytes, VibeSACDSector *sector) {
    bool dst = bytes[0] & 1;
    sector->starts = bytes[0] >> 2 & 7;
    sector->packets = bytes[0] >> 5;
    size_t at = 1 + 2 * sector->packets;
    for (unsigned i = 0; i < sector->starts; i++, at += dst ? 4 : 3) {
        sector->time[i] = VibeSACDTime(bytes + at);
    }
    unsigned begun = 0;
    for (unsigned i = 0; i < sector->packets; i++) {
        uint16_t word = OSReadBigInt16(bytes, 1 + 2 * i);
        sector->begins[i] = word >> 15;
        sector->audio[i] = (word >> 11 & 7) == 2;
        begun += sector->begins[i] && sector->audio[i];
        sector->length[i] = word & 0x7FF;
        sector->offset[i] = (uint16_t)at;
        at += sector->length[i];
        if (at > kVibeSACDSectorBytes) {
            return false;
        }
    }
    sector->starts = sector->starts < begun ? sector->starts : begun;
    return true;
}

// The sector through the cache, which reads ahead. NULL for a failed read.
static const uint8_t *VibeSACDSectorAt(VibeSACDArea *area, VibeSACDRead read, void *user, uint32_t sector, uint32_t ahead) {
    if (sector < area->cachedSector || sector - area->cachedSector >= area->cachedCount) {
        uint32_t left = area->lastSector - sector + 1, count = ahead < left ? ahead : left;
        size_t bytes = (size_t)count * area->sectorStride;
        area->cachedCount = 0;
        if (read(user, (uint64_t)sector * area->sectorStride, area->cache, bytes) != (ssize_t)bytes) {
            return NULL;
        }
        area->cachedSector = sector;
        area->cachedCount = count;
    }
    return area->cache + (size_t)(sector - area->cachedSector) * area->sectorStride + area->sectorSkip;
}

// The first time stamped at or after `sector`, before `limit`: 1 found, 0
// none, -1 a failed read.
static int VibeSACDTimeFrom(VibeSACDArea *area, VibeSACDRead read, void *user, uint32_t sector, uint32_t limit,
                            uint32_t *time) {
    for (; sector < limit; sector++) {
        const uint8_t *bytes = VibeSACDSectorAt(area, read, user, sector, 4);
        VibeSACDSector parsed;
        if (!bytes) {
            return -1;
        }
        if (VibeSACDParseSector(bytes, &parsed) && parsed.starts) {
            *time = parsed.time[0];
            return 1;
        }
    }
    return 0;
}

static void VibeSACDParseTracks(const uint8_t *toc, size_t bytes, VibeSACDArea *area) {
    size_t text = 0; // a sector found by its name: only some discs state its place
    for (size_t at = kVibeSACDSectorBytes; at + kVibeSACDSectorBytes <= bytes; at += kVibeSACDSectorBytes) {
        const uint8_t *sector = toc + at;
        if (memcmp(sector, "SACDTRL2", 8) == 0) {
            for (uint32_t t = 0; t < area->trackCount; t++) {
                area->tracks[t].start = VibeSACDTime(sector + 8 + 4 * t);
                area->tracks[t].end = area->tracks[t].start + VibeSACDTime(sector + 8 + 4 * (kVibeSACDMaxTracks + t));
            }
        }
        else if (!text && memcmp(sector, "SACDTTxt", 8) == 0) { // the first language's
            text = at;
        }
    }
    if (text == 0) {
        return;
    }
    for (uint32_t t = 0; t < area->trackCount; t++) {
        size_t position = OSReadBigInt16(toc, text + 8 + 2 * t), at = text + position;
        if (position == 0 || at + 4 > bytes) {
            continue;
        }
        unsigned items = toc[at];
        at += 4;
        for (unsigned i = 0; i < items && at + 2 < bytes; i++) {
            uint8_t type = toc[at];
            at += 2;
            if (type == 1 || type == 2) {
                VibeSACDCopyText(toc, bytes, at, type == 1 ? area->tracks[t].title : area->tracks[t].performer);
            }
            while (at < bytes && toc[at]) at++;
            while (at < bytes && !toc[at]) at++; // its end, and the padding
        }
    }
}

static bool VibeSACDOpenArea(VibeSACDRead read, void *user, uint64_t sectors, uint32_t start, uint32_t count,
                             const char *signature, VibeSACDArea *area) {
    if (start == 0 || count == 0 || count > kMaxAreaTOCSectors || (uint64_t)start + count > sectors) {
        return false;
    }
    size_t bytes = (size_t)count * kVibeSACDSectorBytes;
    uint8_t *toc = malloc(bytes);
    bool opened = toc && VibeSACDReadSectors(area, read, user, start, count, toc) && memcmp(toc, signature, 8) == 0;
    if (opened) {
        uint32_t format = toc[21] & 0x0F;
        area->channels = toc[32];
        area->dst = format == 0;
        area->trackCount = toc[69];
        area->characterSet = toc[90] & 7;
        area->firstSector = OSReadBigInt32(toc, 72);
        area->lastSector = OSReadBigInt32(toc, 76);
        // An image cut short keeps the sectors it holds.
        if (area->lastSector >= sectors) {
            area->lastSector = (uint32_t)(sectors - 1);
        }
        opened = toc[20] == 4 && format != 1 && format < 8 && area->channels > 0 && area->channels <= kVibeSACDMaxChannels
                && area->trackCount > 0 && area->firstSector > 0 && area->firstSector <= area->lastSector;
    }
    if (opened) {
        VibeSACDParseTracks(toc, bytes, area);
    }
    free(toc);
    // The first and the last time stamped give the area's length. A frame
    // runs over 16 sectors at most in stereo, and 48 in six channels.
    uint32_t last = 0, limit = area->lastSector + 1;
    if (!opened || VibeSACDTimeFrom(area, read, user, area->firstSector, limit, &area->firstTime) != 1) {
        return false;
    }
    uint32_t span = area->lastSector - area->firstSector, back = span < 64 ? span : 64;
    for (uint32_t sector = area->lastSector - back; sector < limit; sector++) {
        const uint8_t *data = VibeSACDSectorAt(area, read, user, sector, kVibeSACDCachedSectors);
        VibeSACDSector parsed;
        if (!data) {
            return false;
        }
        if (VibeSACDParseSector(data, &parsed) && parsed.starts && parsed.time[parsed.starts - 1] > last) {
            last = parsed.time[parsed.starts - 1];
        }
    }
    if (last < area->firstTime) {
        return false;
    }
    area->frames = last - area->firstTime + 1;
    for (uint32_t t = 0; t < area->trackCount; t++) {
        VibeSACDTrack *track = &area->tracks[t];
        track->start = track->start > area->firstTime ? track->start - area->firstTime : 0;
        track->end = track->end > area->firstTime ? track->end - area->firstTime : 0;
        if (track->end > area->frames) {
            track->end = area->frames;
        }
    }
    area->nextFrame = 0;
    area->nextSector = area->firstSector;
    return true;
}

bool VibeSACDOpen(VibeSACDRead read, void *user, uint64_t fileLength, VibeSACDArea *area) {
    // An image holds the sectors' data alone, or each with a header of 12 bytes and a trailer, or of 6 bytes.
    static const uint32_t strides[3] = {2048, 2064, 2054}, skips[3] = {0, 12, 6};
    uint8_t master[2 * kVibeSACDSectorBytes];
    for (unsigned s = 0; s < 3; s++) {
        for (unsigned copy = 0; copy < kMasterTOCCopies; copy++) {
            memset(area, 0, sizeof *area);
            area->sectorStride = strides[s];
            area->sectorSkip = skips[s];
            uint64_t sectors = fileLength / strides[s];
            uint32_t at = kMasterTOC + copy * kMasterTOCSpacing;
            if (at + 2 > sectors || sectors > UINT32_MAX || !VibeSACDReadSectors(area, read, user, at, 2, master)
                    || memcmp(master, "SACDMTOC", 8) != 0) {
                continue;
            }
            uint16_t stereo = OSReadBigInt16(master, 84), multi = OSReadBigInt16(master, 86);
            // Each area's table is on the disc twice.
            if (!VibeSACDOpenArea(read, user, sectors, OSReadBigInt32(master, 64), stereo, "TWOCHTOC", area)
                    && !VibeSACDOpenArea(read, user, sectors, OSReadBigInt32(master, 68), stereo, "TWOCHTOC", area)
                    && !VibeSACDOpenArea(read, user, sectors, OSReadBigInt32(master, 72), multi, "MULCHTOC", area)
                    && !VibeSACDOpenArea(read, user, sectors, OSReadBigInt32(master, 76), multi, "MULCHTOC", area)) {
                continue;
            }
            const uint8_t *text = master + kVibeSACDSectorBytes;
            if (memcmp(text, "SACDText", 8) == 0) {
                for (unsigned i = 0; i < 2; i++) {
                    // The album's name and artist, or the disc's.
                    uint16_t position = OSReadBigInt16(text, 16 + 2 * i) ?: OSReadBigInt16(text, 32 + 2 * i);
                    if (position) {
                        VibeSACDCopyText(text, kVibeSACDSectorBytes, position, i ? area->artist : area->album);
                    }
                }
            }
            return true;
        }
    }
    return false;
}

ssize_t VibeSACDReadFrame(VibeSACDArea *area, VibeSACDRead read, void *user, uint32_t frame, uint8_t *out) {
    if (frame >= area->frames) {
        return 0;
    }
    const uint32_t wanted = area->firstTime + frame, limit = area->lastSector + 1;
    if (frame != area->nextFrame) {
        // The last sector whose next time is not past the frame's.
        uint32_t low = area->firstSector, high = limit;
        while (high - low > 1) {
            uint32_t middle = low + (high - low) / 2, time = 0;
            int found = VibeSACDTimeFrom(area, read, user, middle, high, &time);
            if (found < 0) {
                return -1;
            }
            if (found && time <= wanted) low = middle;
            else high = middle;
        }
        // Together, or a read that fails below leaves another frame's sector.
        area->nextFrame = frame;
        area->nextSector = low;
    }
    size_t size = 0;
    bool inside = false, damaged = false;
    for (uint32_t s = area->nextSector; s < limit; s++) {
        const uint8_t *bytes = VibeSACDSectorAt(area, read, user, s, kVibeSACDCachedSectors);
        VibeSACDSector sector;
        if (!bytes) {
            return -1;
        }
        if (!VibeSACDParseSector(bytes, &sector)) {
            damaged |= inside;
            continue;
        }
        unsigned started = 0;
        for (unsigned p = 0; p < sector.packets; p++) {
            if (!sector.audio[p]) {
                continue;
            }
            if (sector.begins[p]) {
                uint32_t time = started < sector.starts ? sector.time[started] : UINT32_MAX;
                started++;
                if (inside || time > wanted) {
                    area->nextFrame = frame + 1;
                    area->nextSector = s;
                    return damaged ? 0 : (ssize_t)size;
                }
                inside = time == wanted;
            }
            if (inside) {
                if (size + sector.length[p] > kVibeSACDMaxFrameBytes) {
                    damaged = true;
                    continue;
                }
                memcpy(out + size, bytes + sector.offset[p], sector.length[p]);
                size += sector.length[p];
            }
        }
    }
    area->nextFrame = frame + 1;
    area->nextSector = area->lastSector;
    return damaged ? 0 : (ssize_t)size;
}
