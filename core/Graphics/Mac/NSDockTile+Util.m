//
//  NSDockTile+Util.m
//  vibe-libs
//

#import "NSDockTile+Util.h"
#import "NSImage+Util.h"

// So a slow composition cannot overwrite a newer icon or a reset. Main thread
// only, so unlocked.
static NSUInteger VibeDockIconGeneration = 0;

const CGFloat kVibeDockIconCanvasSize = 512;

// TRAP: clearing the tile's contentView and installing a view again leaks
// a Dock context. Swap images in the same view for artwork and resets.
static NSImageView *VibeDockIconView = nil;

static NSImage *VibeCurrentAppIcon(void) {
    // TRAP: applicationIconImage can still be nil during launch.
    return NSApp.applicationIconImage ?: [NSImage imageNamed:NSImageNameApplicationIcon];
}

static NSImageView *VibeInstalledDockIconView(void) {
    if (!VibeDockIconView) {
        VibeDockIconView = [[NSImageView alloc] initWithFrame:
                            NSMakeRect(0, 0, kVibeDockIconCanvasSize, kVibeDockIconCanvasSize)];
        // TRAP: the default scaling never enlarges a small app icon.
        VibeDockIconView.imageScaling = NSImageScaleProportionallyUpOrDown;
    }
    // TRAP: assigning applicationIconImage installs AppKit's image view.
    // Put ours back before showing artwork.
    if ([NSApp dockTile].contentView != VibeDockIconView) {
        [[NSApp dockTile] setContentView:VibeDockIconView];
    }
    return VibeDockIconView;
}

@implementation NSDockTile (Util)

+ (void) resetToAppIcon {
    VibeDockIconGeneration++;
    // Our view off the tile — none yet, or an app icon assignment replaced
    // it — means the Dock already draws the live icon. Installing one at
    // launch would show nothing.
    if (!VibeDockIconView || [NSApp dockTile].contentView != VibeDockIconView) {
        return;
    }
    VibeDockIconView.image = VibeCurrentAppIcon();
    [[NSApp dockTile] display];
}

// The system icon grid: content spans 824 of 1,024 points with a 185-point
// corner radius. The Dock draws a contentView edge to edge, so anything with
// less margin reads larger than its neighbors. nil when there is no context.
NSImage *_Nullable VibeMacStyleIconFromImage(NSImage *sourceImage, CGFloat canvasSize) {

    CGFloat size = canvasSize * (824.0 / 1024.0);
    CGFloat margin = (canvasSize - size) / 2;
    CGFloat cornerRadius = size * (185.0 / 824.0);
    // About 1.5 device pixels at Dock size.
    CGFloat rimWidth = size * 0.015;
    CGFloat shadowBlur = size * 0.06;
    CGFloat shadowOffsetY = -size * 0.03;

    return [NSImage imageWithSize:NSMakeSize(canvasSize, canvasSize) drawnBy:^{

        // The margin contains the shadow (blur plus offset is ~0.09 × size).
        NSRect drawingRect = NSMakeRect(margin, margin, size, size);

        NSBezierPath *clipPath = [NSBezierPath bezierPathWithRoundedRect:drawingRect
                                                                  xRadius:cornerRadius
                                                                  yRadius:cornerRadius];

        [NSGraphicsContext saveGraphicsState];

        NSShadow *shadow = [[NSShadow alloc] init];
        [shadow setShadowBlurRadius:shadowBlur];
        [shadow setShadowOffset:NSMakeSize(0, shadowOffsetY)];
        [shadow setShadowColor:[[NSColor blackColor] colorWithAlphaComponent:1]];
        [shadow set];
    
        [[NSColor clearColor] setFill];
        [clipPath fill];

        [NSGraphicsContext restoreGraphicsState];

        [clipPath addClip];

        NSSize srcSize = [sourceImage size];
        CGFloat scale = MIN(size / srcSize.width, size / srcSize.height);
        NSRect targetRect;
        targetRect.size.width = srcSize.width * scale;
        targetRect.size.height = srcSize.height * scale;
        targetRect.origin.x = drawingRect.origin.x + (drawingRect.size.width - targetRect.size.width) / 2.0;
        targetRect.origin.y = drawingRect.origin.y + (drawingRect.size.height - targetRect.size.height) / 2.0;

        [sourceImage drawInRect:targetRect
                       fromRect:NSZeroRect
                      operation:NSCompositingOperationSourceOver
                       fraction:1.0
                 respectFlipped:YES
                          hints:nil];

        // A rim light approximating the system bevel on Icon Composer icons.
        // A double-width stroke clipped to the shape leaves the inner band.
        CGContextRef ctx = [NSGraphicsContext currentContext].CGContext;
        CGContextSaveGState(ctx);
        CGPathRef rimPath = CGPathCreateWithRoundedRect(drawingRect, cornerRadius, cornerRadius, NULL);
        CGContextAddPath(ctx, rimPath);
        CGContextSetLineWidth(ctx, rimWidth * 2);
        CGContextReplacePathWithStrokedPath(ctx);
        CGContextClip(ctx);
        NSGradient *rim = [[NSGradient alloc] initWithStartingColor:[NSColor colorWithWhite:1 alpha:0.28]
                                                        endingColor:[NSColor colorWithWhite:1 alpha:0.55]];
        [rim drawInRect:drawingRect angle:90]; // brightest on top
        CGPathRelease(rimPath);
        CGContextRestoreGState(ctx);

    }];
}

+ (void)setDockIcon:(NSImage*)image shaped:(BOOL)shaped {
    CGFloat size = kVibeDockIconCanvasSize;
    NSUInteger generation = ++VibeDockIconGeneration;
    // Every theme apply re-installs the same instance, so reuse its
    // composition with no hop.
    static NSImage *composedFrom = nil, *composed = nil;
    if (!shaped || image == composedFrom) {
        VibeInstalledDockIconView().image = shaped ? composed : image;
        [[NSApp dockTile] display];
        return;
    }
    // Copy before hopping queues: the artwork views draw the caller's
    // instance on main, and NSImageRep's first-draw caching is not documented
    // thread-safe.
    NSImage *imageCopy = [image copy];
    // Keep image composition off the track-start UI path.
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        NSImage *customIcon = VibeMacStyleIconFromImage(imageCopy, size);
        if (!customIcon) {
            return;
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            if (generation != VibeDockIconGeneration) {
                return;
            }
            composedFrom = image;
            composed = customIcon;
            VibeInstalledDockIconView().image = customIcon;
            [[NSApp dockTile] display];
        });
    });
}

+ (void)setAppIcon:(NSImage *)image shaped:(BOOL)shaped {
    // Memoized on the source instance: every theme apply re-requests this.
    static NSImage *composedFrom = nil, *composed = nil, *assigned = nil;
    if (image && shaped && image != composedFrom) {
        composed = VibeMacStyleIconFromImage(image, kVibeDockIconCanvasSize);
        composedFrom = image;
    }
    NSImage *icon = !image ? nil : shaped ? composed : image;
    if (icon != assigned) {
        // TRAP: assigning nil after a custom icon clears the tile's view
        // and leaks a 256 KB Dock context. Copy the bundle icon before the
        // first change. AppKit updates the original image in place.
        static NSImage *bundleIcon = nil;
        if (!bundleIcon) {
            bundleIcon = [VibeCurrentAppIcon() copy];
        }
        assigned = icon;
        NSApp.applicationIconImage = icon ?: bundleIcon;
    }
}

@end
