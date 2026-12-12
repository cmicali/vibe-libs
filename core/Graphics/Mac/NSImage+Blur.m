//
//  NSImage+Blur.m
//  vibe-libs
//

#import "NSImage+Blur.h"
#import "PlatformImage.h"

#import <objc/runtime.h>

@implementation NSImage (VibeBlur)

- (BOOL)vibeBackdropPrepared {
    return VibeImageResultPrepared(self, @selector(vibePrepareBackdrop:completion:));
}

- (void)vibePrepareBackdrop:(NSOperationQueuePriority)priority completion:(void (^)(NSImage *))completion {
    VibePrepareImageResult(self, _cmd, priority, ^id(NSImage *image) {
        return image.vibeBlurredBackdrop;
    }, completion);
}

- (NSImage *)vibeBlurredBackdrop {
    NSImage *memoized = objc_getAssociatedObject(self, _cmd);
    if (memoized) {
        return memoized;
    }
    CGImageRef blurred = VibeCreateBlurredBackdrop([self CGImageForProposedRect:NULL context:nil hints:nil]);
    if (!blurred) {
        return nil;
    }
    NSImage *backdrop = [[NSImage alloc] initWithCGImage:blurred size:NSZeroSize];
    CGImageRelease(blurred);
    objc_setAssociatedObject(self, _cmd, backdrop, OBJC_ASSOCIATION_RETAIN);
    return backdrop;
}

@end
