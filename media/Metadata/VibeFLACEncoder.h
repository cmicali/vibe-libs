#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

// Run on a worker with local files. Reads integer 16- or 24-bit WAV, AIFF,
// and Apple Lossless in MP4. Copies portable tags and embedded pictures.
// Publishes only after verification, and never replaces an existing file.
FOUNDATION_EXPORT BOOL VibeEncodeFLAC(NSURL *source, NSURL *destination,
                                      BOOL (^_Nullable cancelled)(void),
                                      NSError *_Nullable *_Nullable error);

// WAV and AIFF only. Decodes G.711 and ADPCM to 16 bits.
// Rounds floating-point and wider PCM to 24 bits.
// Progress covers encoding and verification on the calling thread.
FOUNDATION_EXPORT BOOL VibeEncodePCMToFLAC(NSURL *source, NSURL *destination,
                                          BOOL (^_Nullable cancelled)(void),
                                          void (^_Nullable progress)(double),
                                          NSError *_Nullable *_Nullable error);

FOUNDATION_EXPORT NSString *const VibeFLACTemporaryPrefix;

// A .convert-<uuid>-<name> destination reuses its UUID, so a caller can
// record the scratch path before encoding. Other names get a fresh UUID.
FOUNDATION_EXPORT NSURL *VibeFLACTemporaryDirectory(NSURL *destination);

NS_ASSUME_NONNULL_END
