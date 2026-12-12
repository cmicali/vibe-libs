//
//  PlatformImage.h
//  vibe-libs
//
//  The bounded image decode, pixel sampling, the backdrop blur, and the
//  shared preparation queue. Free functions because the image class differs
//  per platform.
//

#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>
#import "PlatformTypes.h"

NS_ASSUME_NONNULL_BEGIN

// The pixel size of a list-row thumbnail.
FOUNDATION_EXPORT const CGFloat kVibeThumbnailArtDimension;

// The cap for a display-size decode, so the original-resolution bitmap is
// never allocated.
FOUNDATION_EXPORT const CGFloat kVibeDisplayArtDimension;

// The longest side of the display-art rendition archived beside a track's
// metadata (640 mac, 1024 iOS). Also the pass-through threshold: art at or
// under it is archived verbatim; larger art is downscaled, aspect preserved.
FOUNDATION_EXPORT const CGFloat kVibeArchivedDisplayArtDimension;

// The longest side a decode takes. Longer art is refused undecoded.
FOUNDATION_EXPORT const CGFloat kVibeLargestArtDimension;

// Decodes at a bounded pixel size without materializing the full-size bitmap;
// nil for nil or undecodable data, or art past kVibeLargestArtDimension. 10-100ms,
// so keep it off the main thread.
FOUNDATION_EXPORT VibeImage *_Nullable VibeDecodedImageWithData(NSData *_Nullable data, CGFloat maxPixelSize);

// PNG for alpha-bearing art, which JPEG would flatten; JPEG otherwise, far
// smaller for photos. ImageIO sniffs either on decode. nil when the image
// cannot be encoded.
FOUNDATION_EXPORT NSData *_Nullable VibeEncodedImageData(VibeImage *image);

// The pixel size from the container header alone; CGSizeZero for nil or
// undecodable data.
FOUNDATION_EXPORT CGSize VibeEncodedImagePixelSize(NSData *_Nullable data);

// The average of the most-populated hue band, weighted by saturation times
// brightness, so a colorful accent beats a large muted background; a
// monochrome image answers its average gray. Fixed 32x32 downsample; nil only
// when the image cannot be rasterized. Callers asking repeatedly memoize.
FOUNDATION_EXPORT VibeColor *_Nullable VibeDominantColorOfImage(VibeImage *_Nullable image);

// Whether the bottom `fraction` reads as dark. Uses mean weighted brightness
// of gamma-encoded sRGB components, not linear-light luminance. Controls use
// this to pick their color. `backdropIsDark` answers when the band has no
// opaque pixels, or the image cannot be rasterized: what shows there is
// whatever is behind the image.
FOUNDATION_EXPORT BOOL VibeImageLowerBandIsDark(VibeImage *_Nullable image, CGFloat fraction, BOOL backdropIsDark);

// A blurred, darkened copy for a static backdrop: downsampled to a 64 px long
// side, three box passes, then black at 0.45 alpha. NULL for NULL or empty
// input. Opaque, in device RGB. The first draw can decode the source, so call
// it off main.
FOUNDATION_EXPORT CGImageRef _Nullable VibeCreateBlurredBackdrop(CGImageRef _Nullable source) CF_RETURNS_RETAINED;

// Call on main. Runs `produce` once per image and key on a shared worker queue,
// at `priority`, and hands its result to every completion on main. The
// result is memoized on the image under `key`. A later call can raise the
// priority of work still queued. `produce` gets nil if the image is gone.
FOUNDATION_EXPORT void VibePrepareImageResult(VibeImage *image, SEL key, NSOperationQueuePriority priority,
                                              id _Nullable (^produce)(VibeImage *_Nullable image),
                                              void (^_Nullable completion)(id _Nullable result));

// Whether the work for `key` on `image` has finished. Call on main.
FOUNDATION_EXPORT BOOL VibeImageResultPrepared(VibeImage *image, SEL key);

NS_ASSUME_NONNULL_END
