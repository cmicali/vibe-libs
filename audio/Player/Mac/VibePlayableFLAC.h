#import "VibePlayableItem.h"

NS_ASSUME_NONNULL_BEGIN

// On a worker, from complete local files to a new stereo FLAC at 16 or
// 24 bits. The item supplies the CUE window. No gain or effects are applied.
// Give the start of the window in decoded frames from the start of the album.
// Give adjacent items of the same rate and layout when available. Inside a
// CUE image the filter takes its neighbors from the image itself.
// At most two readers and one writer are open at a time. A failure leaves
// no partial destination and an existing file is never replaced.
FOUNDATION_EXPORT BOOL VibeEncodePlayableFLAC(id<VibePlayableItem> item,
                                              id<VibePlayableItem> _Nullable previous,
                                              id<VibePlayableItem> _Nullable next,
                                              int64_t albumStartFrame, double sampleRate, unsigned bits,
                                              NSURL *destination, BOOL (^_Nullable cancelled)(void),
                                              NSError *_Nullable *_Nullable error);

// The same stereo conversion, written as signed integer PCM in a WAV.
// A result too long for a standard RIFF file fails before encoding.
FOUNDATION_EXPORT BOOL VibeEncodePlayableWAV(id<VibePlayableItem> item,
                                             id<VibePlayableItem> _Nullable previous,
                                             id<VibePlayableItem> _Nullable next,
                                             int64_t albumStartFrame, double sampleRate, unsigned bits,
                                             NSURL *destination, BOOL (^_Nullable cancelled)(void),
                                             NSError *_Nullable *_Nullable error);

NS_ASSUME_NONNULL_END
