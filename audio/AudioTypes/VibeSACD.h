//
//  VibeSACD.h
//  vibe-libs
//
//  A Super Audio CD's disc image (.iso): its tables of contents, its track
//  names, and its audio frames. Plain C, reading through the caller's reads,
//  so media/Playlists lists a disc's tracks and audio/Decode plays them from
//  one parser. It decodes nothing. Every number in an image is hostile.
//
//  A disc has a stereo area, a multichannel area, or both. An area is one run
//  of 2048-byte sectors holding frames of 1/75 s, plain DSD or DST, each
//  stamped with its time. So an area plays as one long file, and a track is a
//  window of it in CD frames, as a CUE sheet's is.
//

#pragma once

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <sys/types.h>

#ifdef __cplusplus
extern "C" {
#endif

enum {
    kVibeSACDMaxTracks = 255,
    kVibeSACDTextBytes = 256,
    kVibeSACDSectorBytes = 2048,
    // DSD64, the only rate on a disc: a channel's bytes in a frame.
    kVibeSACDFrameBytes = 4704,
    kVibeSACDMaxChannels = 6,
    // The most a frame takes: plain DSD in every channel, and DST's one byte more.
    kVibeSACDMaxFrameBytes = kVibeSACDFrameBytes * kVibeSACDMaxChannels + 1,
    kVibeSACDCachedSectors = 32,
};

// As VibeDSF.h's: the bytes read, short at the file's end, or -1.
typedef ssize_t (*VibeSACDRead)(void *user, uint64_t offset, void *buffer, size_t count);

typedef struct {
    uint32_t start, end;  // frames of 1/75 s, in the area's own time from its first frame
    char title[kVibeSACDTextBytes], performer[kVibeSACDTextBytes]; // in the disc's character set
} VibeSACDTrack;

typedef struct {
    uint32_t channels;    // 1 to 6. Discs hold 2, 5, or 6
    bool dst;
    uint32_t frames;      // the area's length
    uint32_t trackCount;
    uint8_t characterSet; // the disc's code: 3 is Shift JIS, 4 KS C 5601, 5 GB 2312, 6 Big5, any other Latin
    char album[kVibeSACDTextBytes], artist[kVibeSACDTextBytes];
    VibeSACDTrack tracks[kVibeSACDMaxTracks];
    // The reader's own.
    uint32_t sectorStride, sectorSkip, firstSector, lastSector, firstTime;
    uint32_t nextFrame, nextSector;
    uint32_t cachedSector, cachedCount;
    uint8_t cache[kVibeSACDCachedSectors * 2064];
} VibeSACDArea;

// The disc's stereo area, or its multichannel one when it has no stereo. NO
// for a file that is no SACD image, or a failed read. The struct is large:
// keep it on the heap.
bool VibeSACDOpen(VibeSACDRead read, void *user, uint64_t fileLength, VibeSACDArea *area);

// Frame `frame`'s bytes, into `out`, which holds kVibeSACDMaxFrameBytes. Its
// size, 0 for a frame the disc lacks or damaged, or -1 for a failed read.
// Frames in order read the image in order. Any other is found by its time.
ssize_t VibeSACDReadFrame(VibeSACDArea *area, VibeSACDRead read, void *user, uint32_t frame, uint8_t *out);

#ifdef __cplusplus
}
#endif
