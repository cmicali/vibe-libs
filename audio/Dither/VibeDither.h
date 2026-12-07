//
//  VibeDither.h
//  vibe-libs
//
//  Rounds float samples to a device's integer depth with TPDF dither: flat
//  triangular noise of ±1 LSB, with no noise shaping. Only 16 and 24 bits are
//  dithered. Any other depth passes through. So does a render the host says
//  changed no sample, so bit-perfect output stays bit-perfect. This piece's
//  AGENTS.md has the rules.
//
//  The queue half creates the stage and sets its depth from any thread. The
//  audio-thread half renders slices in place.
//

#import <Foundation/Foundation.h>
#import <CoreAudio/CoreAudioTypes.h>

NS_ASSUME_NONNULL_BEGIN

#ifdef __cplusplus
extern "C" {
#endif

typedef struct VibeDither VibeDither;

#pragma mark - The queue

// A stage at depth 0, which passes everything through. Its noise starts from
// `seed`, so a test can repeat it. NULL when it cannot be allocated.
VibeDither *_Nullable VibeDitherCreate(uint64_t seed);
// With no render inside it.
void VibeDitherFree(VibeDither *_Nullable stage);

// The output's integer depth, from any thread. The render takes it at its
// next slice. 16 and 24 are dithered. Anything else, 0 included, passes
// through.
void VibeDitherSetBits(VibeDither *stage, uint32_t bits);
uint32_t VibeDitherBits(const VibeDither *stage) CA_REALTIME_API;
// Whether `bits` is a depth the stage dithers to.
BOOL VibeDitherSupportsBits(uint32_t bits) CA_REALTIME_API;

// From any thread, for the reports. The depth the last slice was rounded to,
// or 0 when it passed through.
uint32_t VibeDitherAppliedBits(const VibeDither *stage);
uint64_t VibeDitherRenders(const VibeDither *stage);  // slices it rounded

#pragma mark - The audio thread

// `frames` of each of `channels` buffers, in place. `changed` is the host's
// word that something changed the samples since the file. Without it, or at a
// depth the stage doesn't dither to, the slice is left untouched.
void VibeDitherRender(VibeDither *stage, float *_Nonnull const *_Nonnull buffers, uint32_t channels,
                      uint32_t frames, BOOL changed) CA_REALTIME_API;

// If only part of the slice changed, mask selects its frames. NULL selects them all.
void VibeDitherRenderMarked(VibeDither *stage, float *_Nonnull const *_Nonnull buffers, uint32_t channels, uint32_t frames,
                      BOOL changed, const uint8_t * _Nullable mask) CA_REALTIME_API;

#pragma mark - The math

// One TPDF draw in LSBs, in (-1, 1), from `state`, which it advances. The
// render's own source, shared so the tests can hold it to its shape.
double VibeDitherNoise(uint64_t *state) CA_REALTIME_API;

#ifdef __cplusplus
}
#endif

NS_ASSUME_NONNULL_END
