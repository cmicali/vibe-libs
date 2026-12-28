//
//  VibeDSDIFF.h
//  vibe-libs
//
//  Philips' DSDIFF container (.dff): its chunks, and the DSD bytes or DST
//  frames they hold. It reads through the caller's reads and decodes nothing.
//  Every size and offset in a file is taken as hostile.
//
//  A DSDIFF file is one FRM8 chunk of big-endian chunks: PROP names the rate,
//  the channels, and the compression, then "DSD " holds a byte of each channel
//  in turn, or "DST " holds a frame count and a DSTF chunk for each frame.
//

#pragma once

#include "VibeDSF.h"

#ifdef __cplusplus
extern "C" {
#endif

typedef struct {
    uint32_t channels;      // 1 to kVibeDSFMaxChannels
    uint32_t channelIDs[kVibeDSFMaxChannels]; // four-character codes, in the file's order
    uint32_t sampleRate;
    uint32_t rateMultiple;  // VibeDSDRateMultiple
    uint64_t sampleCount;   // a channel's
    bool dst;
    uint64_t dataOffset;    // the first DSD byte, or the first chunk after FRTE
    uint64_t dataEnd;
    uint32_t frames;        // DST frames, 75 a second
} VibeDFFInfo;

bool VibeDFFParse(VibeDSFRead read, void *user, uint64_t fileLength, VibeDFFInfo *info);

// The DSTF chunk at or after `offset`: its data's offset and size, and where
// the next chunk starts. NO at the end, or for a failed read.
bool VibeDFFNextFrame(const VibeDFFInfo *info, VibeDSFRead read, void *user, uint64_t offset,
                      uint64_t *data, uint32_t *size, uint64_t *next);

#ifdef __cplusplus
}
#endif
