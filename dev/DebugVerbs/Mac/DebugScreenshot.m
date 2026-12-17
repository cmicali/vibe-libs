//
//  DebugScreenshot.m
//  vibe-libs
//

#import "DebugScreenshot.h"

#if DEBUG

#import <QuartzCore/QuartzCore.h>
#import <ImageIO/ImageIO.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import <notify.h>
#import "NSView+DarkMode.h"
#import "VibeMacros.h"

NSString *const VibeDebugRenderNote = @"in-process, for layout and text only: glass, material, and blending draw "
                                      @"flat, and no menu or popover shows. capture_window shows the real window";

// A glass view's hosting layer renders as opaque white in renderInContext:,
// because its real content is composited by the window server, and it paints
// over everything below it in the tree. It must therefore be hidden for the
// render, not merely underpainted. A hidden view renders nothing, so it is
// skipped.
static void VibeCollectGlassViews(NSView *view, NSMutableArray<NSView *> *out) {
    if (view.isHidden || view.layer.isHidden) {
        return;
    }
    if (@available(macOS 26.0, *)) {
        if ([view isKindOfClass:[NSGlassEffectView class]]) {
            if (view.layer) {
                [out addObject:view];
            }
            return;
        }
    }
    for (NSView *subview in view.subviews) {
        VibeCollectGlassViews(subview, out);
    }
}

// A backdrop layer, such as a scroll view's edge effect, renders as opaque
// white too. Only its class's name tells it apart.
static void VibeCollectBackdropLayers(CALayer *layer, NSMutableArray<CALayer *> *out) {
    if (!layer.isHidden && [NSStringFromClass(layer.class) isEqualToString:@"CABackdropLayer"]) {
        [out addObject:layer];
        return;
    }
    for (CALayer *sublayer in layer.sublayers) {
        VibeCollectBackdropLayers(sublayer, out);
    }
}

static NSWindow *VibeFrontWindow(void) {
    NSWindow *window = NSApp.keyWindow ?: NSApp.mainWindow;
    if (window) {
        return window;
    }
    // Front to back, not creation order: with the app inactive both keyWindow
    // and mainWindow are nil, and NSApp.windows would hand back the first
    // window made even while another sits in front.
    for (NSWindow *candidate in NSApp.orderedWindows) {
        if (candidate.isVisible && candidate.contentView) {
            return candidate;
        }
    }
    return nil;
}

BOOL VibeDumpWindowSnapshot(NSString *path) {
    NSWindow *window = VibeFrontWindow();
    return window && VibeDebugRenderWindow(window, path);
}

static BOOL VibeUsableRect(CGRect rect) {
    return rect.size.width > 0 && rect.size.height > 0 &&
            isfinite(rect.origin.x) && isfinite(rect.origin.y) &&
            isfinite(rect.size.width) && isfinite(rect.size.height) &&
            isfinite(CGRectGetMaxX(rect)) && isfinite(CGRectGetMaxY(rect));
}

static void VibeRenderLayers(NSView *view, CALayer *layer, CGContextRef ctx, CGFloat gray, NSUInteger *skipped) {
    NSMutableArray<NSView *> *glassViews = [NSMutableArray array];
    VibeCollectGlassViews(view, glassViews);
    NSMutableArray<CALayer *> *backdrops = [NSMutableArray array];
    VibeCollectBackdropLayers(layer, backdrops);
    if (!glassViews.count && !backdrops.count) {
        // The presentation tree captures animations mid-flight.
        CALayer *presentation = layer.presentationLayer ?: layer;
        [presentation renderInContext:ctx];
        return;
    }

    // Keep all changes in one transaction so the on-screen window never flickers.
    NSMutableArray<CALayer *> *fills = [NSMutableArray array];
    CGColorRef fillColor = CGColorCreateGenericGray(gray, 1.0);
    [CATransaction begin];
    @try {
        [CATransaction setDisableActions:YES];
        for (CALayer *backdrop in backdrops) {
            CGRect frame = backdrop.frame;
            CGFloat z = backdrop.zPosition;
            backdrop.hidden = YES;
            // Core Animation derives the fill's position from its frame.
            // Even a single NaN there makes setFrame: raise an exception.
            CGPoint position = backdrop.position;
            if (!VibeUsableRect(frame) || !VibeUsableRect(backdrop.bounds) ||
                    !isfinite(position.x) || !isfinite(position.y) || !isfinite(z)) {
                (*skipped)++;
                continue;
            }
            // Keep rows under toolbars and headers covered in the model tree.
            CALayer *fill = [CALayer layer];
            fill.frame = frame;
            fill.zPosition = z;
            fill.backgroundColor = fillColor;
            [fills addObject:fill];
            [backdrop.superlayer insertSublayer:fill above:backdrop];
        }
        for (NSView *glass in glassViews) {
            glass.layer.hidden = YES;
        }
        [layer renderInContext:ctx];
        // Draw the content of each glass view on top of the flat background.
        for (NSView *glass in glassViews) {
            glass.layer.hidden = NO;
            if (@available(macOS 26.0, *)) {
                NSView *content = ((NSGlassEffectView *)glass).contentView;
                if (content.layer && !content.isHidden) {
                    NSRect frame = [content convertRect:content.bounds toView:view];
                    if (view.isFlipped) {
                        frame.origin.y = NSHeight(view.bounds) - NSMaxY(frame);
                    }
                    if (!VibeUsableRect(frame)) {
                        (*skipped)++;
                        continue;
                    }
                    CGContextSaveGState(ctx);
                    CGContextTranslateCTM(ctx, NSMinX(frame), NSMinY(frame));
                    [content.layer renderInContext:ctx];
                    CGContextRestoreGState(ctx);
                }
            }
        }
    }
    @finally {
        CGColorRelease(fillColor);
        [fills makeObjectsPerformSelector:@selector(removeFromSuperlayer)];
        // Both collectors only record visible layers.
        for (CALayer *backdrop in backdrops) backdrop.hidden = NO;
        for (NSView *glass in glassViews) glass.layer.hidden = NO;
        [CATransaction commit];
    }
}

BOOL VibeDebugRenderWindow(NSWindow *window, NSString *path) {
    return VibeDebugRenderWindowWithReport(window, path, NULL);
}

BOOL VibeDebugRenderWindowWithReport(NSWindow *window, NSString *path, NSUInteger *skippedLayers) {
    NSUInteger skipped = 0;
    CGContextRef ctx = NULL;
    CGImageRef image = NULL;
    @try {
        NSView *view = window.contentView.superview ?: window.contentView;
        CGFloat scale = window.backingScaleFactor;
        if (!view || !VibeUsableRect(view.bounds) || !isfinite(scale) || scale <= 0) {
            return NO;
        }
        CGFloat width = round(view.bounds.size.width * scale);
        CGFloat height = round(view.bounds.size.height * scale);
        // Reject empty and overflowing bitmaps before converting to size_t.
        if (width < 1 || height < 1 || width * height >= (CGFloat)(SIZE_MAX / 4)) {
            return NO;
        }
        CGColorSpaceRef space = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
        ctx = CGBitmapContextCreate(NULL, (size_t)width, (size_t)height, 8, 0, space,
                (CGBitmapInfo)kCGImageAlphaPremultipliedFirst | kCGBitmapByteOrder32Host);
        CGColorSpaceRelease(space);
        if (!ctx) return NO;
        CGContextScaleCTM(ctx, scale, scale);
        CGFloat gray = window.effectiveAppearance.isDark ? 0.1 : 0.95;
        CGContextSetGrayFillColor(ctx, gray, 1.0);
        CGContextFillRect(ctx, view.bounds);
        if (view.layer) {
            [window displayIfNeeded];
            VibeRenderLayers(view, view.layer, ctx, gray, &skipped);
        }
        else {
            NSGraphicsContext *gc = [NSGraphicsContext graphicsContextWithCGContext:ctx flipped:NO];
            [NSGraphicsContext saveGraphicsState];
            @try {
                [NSGraphicsContext setCurrentContext:gc];
                [view displayRectIgnoringOpacity:view.bounds inContext:gc];
            }
            @finally {
                [NSGraphicsContext restoreGraphicsState];
            }
        }
        image = CGBitmapContextCreateImage(ctx);
        return image && VibeDebugWritePNG(image, scale, path);
    }
    @catch (NSException *exception) {
        LogError(@"Debug screenshot failed: %@", exception.name);
        return NO;
    }
    @finally {
        if (skippedLayers) *skippedLayers = skipped;
        if (image) CGImageRelease(image);
        if (ctx) CGContextRelease(ctx);
    }
}

BOOL VibeDebugWritePNG(CGImageRef image, CGFloat scale, NSString *path) {
    NSURL *url = [NSURL fileURLWithPath:path];
    CGImageDestinationRef dest = CGImageDestinationCreateWithURL((__bridge CFURLRef)url,
            (__bridge CFStringRef)UTTypePNG.identifier, 1, NULL);
    if (!dest) {
        return NO;
    }
    NSDictionary *properties = @{(__bridge NSString *)kCGImagePropertyDPIWidth: @(72.0 * scale),
                                 (__bridge NSString *)kCGImagePropertyDPIHeight: @(72.0 * scale)};
    CGImageDestinationAddImage(dest, image, (__bridge CFDictionaryRef)properties);
    BOOL written = CGImageDestinationFinalize(dest);
    CFRelease(dest);
    return written;
}

void VibeInstallDebugScreenshotHook(NSString *notificationName, NSString *path) {
    static int token;
    NSString *output = [path copy];
    notify_register_dispatch(notificationName.UTF8String, &token, dispatch_get_main_queue(), ^(int t) {
        VibeDumpWindowSnapshot(output);
    });
}

#endif
