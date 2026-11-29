//
//  UIImage+Blur.h
//  vibe-libs
//

#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

@interface UIImage (VibeBlur)

// Call on main. Each result is shared by callers that need it. A visible
// page can raise the priority of work first requested for a neighbor.
- (void)vibePrepareColor:(NSOperationQueuePriority)priority completion:(nullable void (^)(UIColor *_Nullable))completion;
- (void)vibePrepareBackdrop:(NSOperationQueuePriority)priority completion:(nullable void (^)(UIImage *_Nullable))completion;
- (void)vibePrepareColorAndBackdrop:(NSOperationQueuePriority)priority;
@property (nonatomic, readonly) BOOL vibeColorPrepared;
@property (nonatomic, readonly) BOOL vibeBackdropPrepared;

// A blurred, darkened copy for a STATIC backdrop. Baked because a
// UIVisualEffectView re-blurs every frame anything behind it moves — two
// full-screen blurs through every pager swipe. Blurred at a few dozen pixels,
// and memoized on the receiver. The first draw can decode the source.
// Prepare it on a worker before displaying it.
- (nullable UIImage *)vibeBlurredBackdrop;

@end

NS_ASSUME_NONNULL_END
