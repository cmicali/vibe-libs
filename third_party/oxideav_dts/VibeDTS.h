// Fixed-size DTS Core packets, raw or in the data chunk of a WAV.
#ifndef VibeDTS_h
#define VibeDTS_h

#include <stdbool.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct VibeDTS VibeDTS;
typedef bool (*VibeDTSReadBytes)(void *user, int64_t position, void *bytes, uint32_t count);
typedef struct {
    uint32_t sampleRate, channels, channelMask;
    uint32_t packetBytes, packetFrames;
    int64_t length;
} VibeDTSInfo;

// True when a normal Core frame starts here. Never play these bytes as PCM,
// even if the open fails.
bool VibeDTSStartsHere(const uint8_t header[6]);
VibeDTS *VibeDTSOpen(VibeDTSReadBytes read, void *user, int64_t offset, int64_t size, VibeDTSInfo *info);
void VibeDTSClose(VibeDTS *decoder);
int64_t VibeDTSPosition(const VibeDTS *decoder);
bool VibeDTSSeek(VibeDTS *decoder, int64_t frame);
// A short read without `failed` is the end, or the zeros a CD track pads its end with.
uint32_t VibeDTSRead(VibeDTS *decoder, float *const *planes, bool interleaved, uint32_t count, bool *failed);

#ifdef __cplusplus
}
#endif
#endif
