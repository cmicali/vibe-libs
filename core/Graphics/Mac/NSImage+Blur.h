//
//  NSImage+Blur.h
//  vibe-libs
//

#import <AppKit/AppKit.h>

NS_ASSUME_NONNULL_BEGIN

@interface NSImage (VibeBlur)

// Call on main. Bakes the backdrop on a worker and calls back on main. Each
// result is shared by callers that need it. A later call can raise the
// priority of work still queued.
- (void)vibePrepareBackdrop:(NSOperationQueuePriority)priority completion:(nullable void (^)(NSImage *_Nullable))completion;
@property (nonatomic, readonly) BOOL vibeBackdropPrepared;

// A blurred, darkened copy for a static backdrop, 64 px on its long side, and
// memoized on the receiver. The first draw can decode the source, so prepare
// it on a worker before displaying it.
- (nullable NSImage *)vibeBlurredBackdrop;

@end

NS_ASSUME_NONNULL_END
