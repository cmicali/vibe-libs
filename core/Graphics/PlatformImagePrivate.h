//
//  PlatformImagePrivate.h
//  vibe-libs
//
//  What the VibeBlur categories share. Only this piece imports it.
//

#import "PlatformImage.h"

NS_ASSUME_NONNULL_BEGIN

// VibeCreateBlurredBackdrop over the image's CGImage. NULL for nil.
FOUNDATION_EXPORT CGImageRef _Nullable VibeCreateBlurredBackdropOfImage(VibeImage *_Nullable image) CF_RETURNS_RETAINED;

// Call on main. Runs `produce` once per image and key on a shared worker
// queue, at `priority`, and hands its result to every completion on main.
// The result is memoized on the image under `key`. A later call can raise
// the priority of work still queued. `produce` gets nil if the image is gone.
FOUNDATION_EXPORT void VibePrepareImageResult(VibeImage *image, SEL key, NSOperationQueuePriority priority,
                                              id _Nullable (^produce)(VibeImage *_Nullable image),
                                              void (^_Nullable completion)(id _Nullable result));

// Whether the work for `key` on `image` has finished. Call on main.
FOUNDATION_EXPORT BOOL VibeImageResultPrepared(VibeImage *image, SEL key);

NS_ASSUME_NONNULL_END
