#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

// Run on a worker with local files. Reads integer 16- or 24-bit WAV, AIFF,
// and Apple Lossless in MP4. Copies portable tags and embedded pictures.
// Publishes only after verification, and never replaces an existing file.
FOUNDATION_EXPORT BOOL VibeEncodeFLAC(NSURL *source, NSURL *destination,
                                      BOOL (^_Nullable cancelled)(void),
                                      NSError *_Nullable *_Nullable error);

NS_ASSUME_NONNULL_END
