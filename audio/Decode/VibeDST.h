//
//  VibeDST.h
//  vibe-libs
//
//  DST, the lossless compression of DSD in a Super Audio CD and a DSDIFF file
//  (ISO/IEC 14496-3, subpart 10). Each frame stands alone: a 75th of a second
//  of every channel. A frame is a set of prediction filters, a set of
//  probability tables, and an arithmetic code of where the prediction missed.
//  It reads no file. Every frame is taken as hostile.
//

#pragma once

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

enum { kVibeDSTMaxChannels = 6 };

typedef struct VibeDST VibeDST;

// For frames of `frameBytes` bytes a channel: 4704 at DSD64. NULL for no
// channels, more than kVibeDSTMaxChannels, no bytes, or a failed allocation.
VibeDST *VibeDSTCreate(unsigned channels, size_t frameBytes);
void VibeDSTFree(VibeDST *dst);

// Decodes one frame of `size` bytes into channels * frameBytes bytes at
// `out`, a byte of each channel in turn, the first sample in each byte's most
// significant bit. NO for a frame that breaks the format, or that divides a
// channel into segments, which this decoder does not read. `out` is then
// partly written.
bool VibeDSTDecodeFrame(VibeDST *dst, const uint8_t *frame, size_t size, uint8_t *out);

#ifdef __cplusplus
}
#endif
