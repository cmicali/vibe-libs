//
//  VibeDoP.h
//  vibe-libs
//
//  DSD over PCM, version 1.1: DSD sent unchanged to a DAC inside 24-bit PCM. A
//  frame holds 16 DSD samples of each channel below a marker byte, 0x05 and
//  0xFA in turn, by which the DAC knows it from music. The PCM runs at a
//  sixteenth of the DSD rate: 176.4 kHz for DSD64.
//
//  TRAP: any change to a sample destroys the DSD in it, and a DAC that loses
//  the markers plays the rest as noise. So nothing may scale, mix, or dither
//  it, and silence is DSD's own.
//

#pragma once

#include <math.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

enum { kVibeDoPBitsPerFrame = 16, kVibeDoPMarkerA = 0x05, kVibeDoPMarkerB = 0xFA, kVibeDoPSilence = 0x6969 };

// The sample for 16 DSD bits, the first in the top bit. A float holds every
// 24-bit integer exactly.
static inline float VibeDoPSample(uint32_t bits, bool markerB) {
    uint32_t word = (uint32_t)(markerB ? kVibeDoPMarkerB : kVibeDoPMarkerA) << 16 | (bits & 0xFFFF);
    return (float)((int32_t)(word << 8) >> 8) / 8388608.0f;
}

// The 16 bits of a DoP sample, or -1 for any other sample.
static inline int32_t VibeDoPBits(float sample) {
    float scaled = sample * 8388608.0f;
    if (!(fabsf(scaled) < 8388608.0f) || scaled != truncf(scaled)) {
        return -1;
    }
    uint32_t word = (uint32_t)(int32_t)scaled, marker = word >> 16 & 0xFF;
    return marker == kVibeDoPMarkerA || marker == kVibeDoPMarkerB ? (int32_t)(word & 0xFFFF) : -1;
}

// Makes `frames` frames a stream a DAC can follow, whatever the mix left: the
// markers alternate from *markerB on, and a frame that is not DoP in every
// channel, or that `changed` marks, is DSD silence.
static inline void VibeDoPRestamp(float *const *channels, uint32_t count, uint32_t frames,
                                  const uint8_t *changed, bool *markerB) {
    for (uint32_t i = 0; i < frames; i++) {
        bool whole = !(changed && changed[i]);
        for (uint32_t c = 0; whole && c < count; c++) {
            whole = VibeDoPBits(channels[c][i]) >= 0;
        }
        for (uint32_t c = 0; c < count; c++) {
            channels[c][i] = VibeDoPSample(whole ? (uint32_t)VibeDoPBits(channels[c][i]) : kVibeDoPSilence, *markerB);
        }
        *markerB = !*markerB;
    }
}
