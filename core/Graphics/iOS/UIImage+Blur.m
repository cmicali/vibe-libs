//
//  UIImage+Blur.m
//  vibe-libs
//

#import "UIImage+Blur.h"
#import "UIImage+DominantColor.h"
#import "PlatformImagePrivate.h"

#import <objc/runtime.h>

@implementation UIImage (VibeBlur)

- (BOOL)vibeBackdropPrepared {
    return VibeImageResultPrepared(self, @selector(vibePrepareBackdrop:completion:));
}

- (BOOL)vibeColorPrepared {
    return VibeImageResultPrepared(self, @selector(vibePrepareColor:completion:));
}

- (void)vibePrepareColor:(NSOperationQueuePriority)priority completion:(void (^)(UIColor *))completion {
    VibePrepareImageResult(self, _cmd, priority, ^id(UIImage *image) {
        return image.vibeDominantColor;
    }, completion);
}

- (void)vibePrepareBackdrop:(NSOperationQueuePriority)priority completion:(void (^)(UIImage *))completion {
    VibePrepareImageResult(self, _cmd, priority, ^id(UIImage *image) {
        return image.vibeBlurredBackdrop;
    }, completion);
}

- (void)vibePrepareColorAndBackdrop:(NSOperationQueuePriority)priority {
    [self vibePrepareColor:priority completion:nil];
    [self vibePrepareBackdrop:priority completion:nil];
}

- (UIImage *)vibeBlurredBackdrop {
    UIImage *memoized = objc_getAssociatedObject(self, _cmd);
    if (memoized) {
        return memoized;
    }
    CGImageRef blurred = VibeCreateBlurredBackdropOfImage(self);
    if (!blurred) {
        return nil;
    }
    UIImage *backdrop = [UIImage imageWithCGImage:blurred];
    CGImageRelease(blurred);
    objc_setAssociatedObject(self, _cmd, backdrop, OBJC_ASSOCIATION_RETAIN);
    return backdrop;
}

@end
