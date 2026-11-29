//
//  UIImage+Blur.h
//  vibe-libs
//

#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

@interface UIImage (VibeBlur)

// Main thread. Requests for the same cover share one background draw.
// A prepared image delivers immediately. A nil completion warms the cache.
- (void)vibePrepareBackdropAndColor:(nullable void (^)(UIImage *_Nullable backdrop, UIColor *_Nullable color))completion;
@property (nonatomic, readonly) BOOL vibeBackdropPrepared;

// A blurred, darkened copy for a STATIC backdrop. Baked because a
// UIVisualEffectView re-blurs every frame anything behind it moves — two
// full-screen blurs through every pager swipe. Blurred at a few dozen pixels,
// and memoized on the receiver. The first draw can decode the source.
// Prepare it on a worker before displaying it.
- (nullable UIImage *)vibeBlurredBackdrop;

@end

NS_ASSUME_NONNULL_END
