//
//  PlatformImage.m
//  vibe-libs
//

#import "PlatformImage.h"
#import "PlatformImagePrivate.h"
#import <Accelerate/Accelerate.h>
#import <ImageIO/ImageIO.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import <objc/runtime.h>

#if TARGET_OS_OSX
#import <AppKit/AppKit.h>
#else
#import <UIKit/UIKit.h>
#endif

const CGFloat kVibeThumbnailArtDimension = 128.0;
const CGFloat kVibeDisplayArtDimension = 1024.0;
#if TARGET_OS_OSX
// The mac header renders at most ~525px.
const CGFloat kVibeArchivedDisplayArtDimension = 640.0;
#else
// Matches kVibeDisplayArtDimension, so the sidecar is pixel-equivalent to the
// live decode it stands in for.
const CGFloat kVibeArchivedDisplayArtDimension = 1024.0;
#endif

const CGFloat kVibeLargestArtDimension = 16384.0;

CGSize VibeEncodedImagePixelSize(NSData *data) {
    CGImageSourceRef source = data ? CGImageSourceCreateWithData((__bridge CFDataRef)data, NULL) : NULL;
    if (!source) {
        return CGSizeZero;
    }
    NSDictionary *properties = CFBridgingRelease(
            CGImageSourceCopyPropertiesAtIndex(source, 0, NULL));
    CFRelease(source);
    return CGSizeMake([properties[(id)kCGImagePropertyPixelWidth] doubleValue],
                      [properties[(id)kCGImagePropertyPixelHeight] doubleValue]);
}

static void VibeFreeScaledBitmap(void *userData, void *bitmap) {
    free(bitmap);
}

// A downscale decoded once — at the JPEG's own 1/2, 1/4 or 1/8 where that
// still covers the target — and scaled with vImage. ImageIO's thumbnail path
// draws its full decode through CoreGraphics instead, converting and
// resampling a row at a time, at three times the instructions on a 1000px
// cover (the component benchmarks' metadata.*). NULL leaves the image to that
// path: one that needs no downscale, carries an EXIF orientation, cannot be
// subsampled, or vImage refuses.
static CGImageRef _Nullable VibeCreateDownscaledImage(CGImageSourceRef source, NSDictionary *properties, double longest,
                                                      CGFloat maxPixelSize) CF_RETURNS_RETAINED {
    NSNumber *orientation = properties[(id)kCGImagePropertyOrientation];
    if (longest <= maxPixelSize || (orientation && orientation.intValue != 1)) {
        return NULL;
    }
    int factor = 1;
    while (factor < 8 && longest / (factor * 2) >= maxPixelSize) {
        factor *= 2;
    }
    // Lazy, so the size check below costs no decode.
    NSDictionary *options = @{(id)kCGImageSourceSubsampleFactor: @(factor)};
    CGImageRef decoded = CGImageSourceCreateImageAtIndex(source, 0, (__bridge CFDictionaryRef)options);
    if (!decoded) {
        return NULL;
    }
    // A format ImageIO cannot subsample (GIF, BMP, WebP) ignores the factor,
    // and its full-size decode plus vImage's copy would be two full-size
    // bitmaps.
    if (factor > 1 && MAX(CGImageGetWidth(decoded), CGImageGetHeight(decoded)) >= longest) {
        CGImageRelease(decoded);
        return NULL;
    }
    CGColorSpaceRef space = CGImageGetColorSpace(decoded);
    CGColorSpaceRef sRGB = NULL;
    if (!space || CGColorSpaceGetModel(space) != kCGColorSpaceModelRGB) {
        space = sRGB = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    }
    // Premultiplied, which is what a scale's filter must average.
    BOOL alpha = [properties[(id)kCGImagePropertyHasAlpha] boolValue];
    vImage_CGImageFormat format = {
            .bitsPerComponent = 8,
            .bitsPerPixel = 32,
            .colorSpace = space,
            .bitmapInfo = (CGBitmapInfo)(alpha ? kCGImageAlphaPremultipliedFirst : kCGImageAlphaNoneSkipFirst)
                    | kCGBitmapByteOrder32Big,
    };
    CGImageRef scaled = NULL;
    vImage_Buffer input = {0};
    if (space && vImageBuffer_InitWithCGImage(&input, &format, NULL, decoded, kvImageNoFlags) == kvImageNoError) {
        double scale = maxPixelSize / MAX(input.width, input.height);
        vImage_Buffer output = {0};
        if (vImageBuffer_Init(&output, MAX(1, (vImagePixelCount)llround(input.height * scale)),
                              MAX(1, (vImagePixelCount)llround(input.width * scale)), 32, kvImageNoFlags) == kvImageNoError) {
            // The image takes the scaled bitmap rather than a copy of it.
            if (vImageScale_ARGB8888(&input, &output, NULL, kvImageHighQualityResampling) == kvImageNoError) {
                scaled = vImageCreateCGImageFromBuffer(&output, &format, VibeFreeScaledBitmap, NULL,
                                                       kvImageNoAllocate, NULL);
            }
            if (!scaled) {
                free(output.data);
            }
        }
        free(input.data);
    }
    CGImageRelease(decoded);
    if (sRGB) {
        CGColorSpaceRelease(sRGB);
    }
    return scaled;
}

VibeImage *VibeDecodedImageWithData(NSData *data, CGFloat maxPixelSize) {
    if (!data) {
        return nil;
    }
    CGImageSourceRef source = CGImageSourceCreateWithData((__bridge CFDataRef)data, NULL);
    if (!source) {
        return nil;
    }
    NSDictionary *properties = CFBridgingRelease(CGImageSourceCopyPropertiesAtIndex(source, 0, NULL));
    double longest = MAX([properties[(id)kCGImagePropertyPixelWidth] doubleValue],
                         [properties[(id)kCGImagePropertyPixelHeight] doubleValue]);
    // TRAP: ImageIO's HEIC decode takes time in step with the image's width,
    // whatever the size asked for: 0.95 s at 131,072 px. A 758-byte HEIC
    // claiming 327,696 by 16 took 5 s a decode (macOS 27). No cover comes
    // near this side, and art at it decodes in a quarter second. Found by
    // Tests/Fuzz's art.
    if (longest > kVibeLargestArtDimension) {
        CFRelease(source);
        return nil;
    }
    CGImageRef cgImage = VibeCreateDownscaledImage(source, properties, longest, maxPixelSize);
    if (!cgImage) {
        NSDictionary *options = @{
                (id)kCGImageSourceCreateThumbnailFromImageAlways: @YES,
                (id)kCGImageSourceCreateThumbnailWithTransform: @YES,
                (id)kCGImageSourceShouldCacheImmediately: @YES,
                (id)kCGImageSourceThumbnailMaxPixelSize: @(maxPixelSize),
        };
        cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, (__bridge CFDictionaryRef)options);
    }
    CFRelease(source);
    if (!cgImage) {
        return nil;
    }
#if TARGET_OS_OSX
    VibeImage *image = [[NSImage alloc] initWithCGImage:cgImage size:NSZeroSize];
#else
    VibeImage *image = [UIImage imageWithCGImage:cgImage];
#endif
    CGImageRelease(cgImage);
    return image;
}

NSData *VibeEncodedImageData(VibeImage *image) {
#if TARGET_OS_OSX
    CGImageRef cgImage = [image CGImageForProposedRect:NULL context:nil hints:nil];
#else
    CGImageRef cgImage = image.CGImage;
#endif
    if (!cgImage) {
        return nil;
    }
    CGImageAlphaInfo alphaInfo = CGImageGetAlphaInfo(cgImage);
    BOOL hasAlpha = !(alphaInfo == kCGImageAlphaNone ||
                      alphaInfo == kCGImageAlphaNoneSkipFirst ||
                      alphaInfo == kCGImageAlphaNoneSkipLast);
    NSString *type = hasAlpha ? UTTypePNG.identifier : UTTypeJPEG.identifier;
    NSMutableData *encoded = [NSMutableData data];
    CGImageDestinationRef destination =
        CGImageDestinationCreateWithData((__bridge CFMutableDataRef)encoded,
                                         (__bridge CFStringRef)type, 1, NULL);
    if (!destination) {
        return nil;
    }
    NSDictionary *options = hasAlpha ? @{} : @{(id)kCGImageDestinationLossyCompressionQuality: @0.85};
    CGImageDestinationAddImage(destination, cgImage, (__bridge CFDictionaryRef)options);
    BOOL finalized = CGImageDestinationFinalize(destination);
    CFRelease(destination);
    return finalized ? encoded : nil;
}

static const size_t kDominantSampleSide = 32;
static const NSInteger kDominantHueBins = 12;
// Under ~2% vivid pixels is a monochrome cover: a hue from that little signal
// would be random.
static const double kDominantVividFloor = 0.02;

// CoreGraphics rather than either platform's bitmap type, so one pixel loop
// serves both.
static CGImageRef VibeCGImageOfImage(VibeImage *image) {
#if TARGET_OS_OSX
    return [image CGImageForProposedRect:NULL context:nil hints:nil];
#else
    return image.CGImage;
#endif
}

// side x side, sRGB, 8-bit, premultiplied alpha last; row 0 is the image's
// TOP. The caller frees it; NULL when the image cannot be rasterized.
static unsigned char *_Nullable VibeSampledPixels(VibeImage *_Nullable image, size_t side) {
    CGImageRef source = image ? VibeCGImageOfImage(image) : NULL;
    if (!source) {
        return NULL;
    }
    CGColorSpaceRef space = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    if (!space) {
        return NULL;
    }
    const size_t bytesPerRow = side * 4;
    unsigned char *data = calloc(side * bytesPerRow, 1);
    if (!data) {
        CGColorSpaceRelease(space);
        return NULL;
    }
    CGBitmapInfo bitmapInfo = (CGBitmapInfo)kCGImageAlphaPremultipliedLast
            | kCGBitmapByteOrder32Big;
    CGContextRef context = CGBitmapContextCreate(data, side, side, 8, bytesPerRow, space,
                                                 bitmapInfo);
    CGColorSpaceRelease(space);
    if (!context) {
        free(data);
        return NULL;
    }
    CGContextSetInterpolationQuality(context, kCGInterpolationMedium);
    CGContextDrawImage(context, CGRectMake(0, 0, side, side), source);
    CGContextRelease(context);
    return data;
}

// One sampled pixel as straight sRGB, or NO when too transparent to count.
static BOOL VibeOpaquePixelRGB(const unsigned char *px, double *r, double *g, double *b) {
    double a = px[3] / 255.0;
    if (a < 0.5) {
        return NO;
    }
    *r = MIN(1.0, (px[0] / 255.0) / a);
    *g = MIN(1.0, (px[1] / 255.0) / a);
    *b = MIN(1.0, (px[2] / 255.0) / a);
    return YES;
}

BOOL VibeImageLowerBandIsDark(VibeImage *image, CGFloat fraction, BOOL backdropIsDark) {
    const size_t side = kDominantSampleSide;
    unsigned char *data = VibeSampledPixels(image, side);
    if (!data) {
        return backdropIsDark;
    }
    // Gamma-encoded sRGB taken as-is: the encoded midpoint is where either
    // button color starts to read.
    size_t firstRow = (size_t)floor(side * (1 - MIN(MAX(fraction, 0), 1)));
    double luminance = 0;
    NSInteger count = 0;
    for (size_t y = firstRow; y < side; y++) {
        const unsigned char *row = data + y * side * 4;
        for (size_t x = 0; x < side; x++) {
            double r, g, b;
            if (!VibeOpaquePixelRGB(row + x * 4, &r, &g, &b)) {
                continue;
            }
            luminance += 0.2126 * r + 0.7152 * g + 0.0722 * b;
            count++;
        }
    }
    free(data);
    return count == 0 ? backdropIsDark : luminance / count < 0.5;
}

VibeColor *VibeDominantColorOfImage(VibeImage *image) {
    const size_t side = kDominantSampleSide;
    const size_t bytesPerRow = side * 4;
    unsigned char *data = VibeSampledPixels(image, side);
    if (!data) {
        return nil;
    }

    // Vivid pixels vote for their hue band; grays and shadows abstain but
    // still feed the monochrome fallback average.
    double binWeight[kDominantHueBins], binR[kDominantHueBins];
    double binG[kDominantHueBins], binB[kDominantHueBins];
    memset(binWeight, 0, sizeof(binWeight));
    memset(binR, 0, sizeof(binR));
    memset(binG, 0, sizeof(binG));
    memset(binB, 0, sizeof(binB));
    double avgR = 0, avgG = 0, avgB = 0;
    NSInteger avgCount = 0;
    for (size_t y = 0; y < side; y++) {
        const unsigned char *row = data + y * bytesPerRow;
        for (size_t x = 0; x < side; x++) {
            double r, g, b;
            if (!VibeOpaquePixelRGB(row + x * 4, &r, &g, &b)) {
                continue;
            }
            avgR += r; avgG += g; avgB += b;
            avgCount++;
            double maxc = MAX(r, MAX(g, b));
            double minc = MIN(r, MIN(g, b));
            double brightness = maxc;
            double saturation = maxc > 0 ? (maxc - minc) / maxc : 0;
            if (saturation < 0.15 || brightness < 0.1) {
                continue;
            }
            // saturation >= 0.15 guarantees delta > 0.
            double delta = maxc - minc;
            double hue;
            if (maxc == r)      hue = fmod((g - b) / delta + 6.0, 6.0) / 6.0;
            else if (maxc == g) hue = ((b - r) / delta + 2.0) / 6.0;
            else                hue = ((r - g) / delta + 4.0) / 6.0;
            double weight = saturation * brightness;
            // Red straddles the hue seam: rounding plus the modulo lands both
            // edges in bin 0, where flooring would split red's vote in two.
            NSInteger bin = ((NSInteger)lround(hue * kDominantHueBins)) % kDominantHueBins;
            binWeight[bin] += weight;
            binR[bin] += r * weight;
            binG[bin] += g * weight;
            binB[bin] += b * weight;
        }
    }
    free(data);
    if (avgCount == 0) {
        return nil;
    }
    NSInteger best = 0;
    for (NSInteger i = 1; i < kDominantHueBins; i++) {
        if (binWeight[i] > binWeight[best]) {
            best = i;
        }
    }
    double red, green, blue;
    if (binWeight[best] < kDominantVividFloor * side * side) {
        red = avgR / avgCount; green = avgG / avgCount; blue = avgB / avgCount;
    }
    else {
        red = binR[best] / binWeight[best];
        green = binG[best] / binWeight[best];
        blue = binB[best] / binWeight[best];
    }
#if TARGET_OS_OSX
    return [NSColor colorWithSRGBRed:red green:green blue:blue alpha:1];
#else
    // UIColor's component initializer is already sRGB.
    return [UIColor colorWithRed:red green:green blue:blue alpha:1];
#endif
}

// The long side, in pixels, the source is downsampled to before blurring.
// The blur's cost scales with it, and the full-size source is never blurred.
static const CGFloat kBackdropExtent = 64;

// A fraction of the box, so the softness is scale-free.
static const CGFloat kBackdropBlurFraction = 0.14;

// Black over the blur, so light text reads over any artwork.
static const CGFloat kBackdropDarkening = 0.45;

// Three box passes approximate a gaussian. vImage cannot convolve in place,
// so the passes ping-pong through a scratch buffer.
static void VibeBoxBlurContext(CGContextRef ctx, size_t width, size_t height) {
    CGFloat radius = kBackdropExtent * kBackdropBlurFraction;
    uint32_t kernel = (uint32_t)floor(radius * 3 * sqrt(2 * M_PI) / 4 + 0.5);
    kernel |= 1;  // vImage requires an odd kernel
    if (kernel < 3) {
        return;
    }
    size_t bytesPerRow = CGBitmapContextGetBytesPerRow(ctx);
    void *scratchBytes = malloc(bytesPerRow * height);
    if (!scratchBytes) {
        return;
    }
    vImage_Buffer inBuffer = {
        .data = CGBitmapContextGetData(ctx), .width = width, .height = height,
        .rowBytes = bytesPerRow
    };
    vImage_Buffer scratch = {
        .data = scratchBytes, .width = width, .height = height, .rowBytes = bytesPerRow
    };
    vImage_Flags flags = kvImageEdgeExtend;
    vImageBoxConvolve_ARGB8888(&inBuffer, &scratch, NULL, 0, 0, kernel, kernel, NULL, flags);
    vImageBoxConvolve_ARGB8888(&scratch, &inBuffer, NULL, 0, 0, kernel, kernel, NULL, flags);
    vImageBoxConvolve_ARGB8888(&inBuffer, &scratch, NULL, 0, 0, kernel, kernel, NULL, flags);
    memcpy(inBuffer.data, scratchBytes, bytesPerRow * height);
    free(scratchBytes);
}

CGImageRef VibeCreateBlurredBackdrop(CGImageRef source) {
    if (!source) {
        return NULL;
    }
    size_t sourceWidth = CGImageGetWidth(source);
    size_t sourceHeight = CGImageGetHeight(source);
    if (sourceWidth == 0 || sourceHeight == 0) {
        return NULL;
    }
    CGFloat scale = kBackdropExtent / (CGFloat)MAX(sourceWidth, sourceHeight);
    size_t width = MAX((size_t)lround((CGFloat)sourceWidth * scale), (size_t)1);
    size_t height = MAX((size_t)lround((CGFloat)sourceHeight * scale), (size_t)1);

    // Opaque: no premultiplication for the box passes to handle.
    CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
    CGBitmapInfo bitmapInfo = (CGBitmapInfo)kCGImageAlphaNoneSkipFirst | kCGBitmapByteOrder32Little;
    CGContextRef ctx = CGBitmapContextCreate(NULL, width, height, 8, 0, space, bitmapInfo);
    CGColorSpaceRelease(space);
    if (!ctx) {
        return NULL;
    }
    CGContextSetInterpolationQuality(ctx, kCGInterpolationHigh);
    CGContextDrawImage(ctx, CGRectMake(0, 0, width, height), source);

    VibeBoxBlurContext(ctx, width, height);

    CGContextSetRGBFillColor(ctx, 0, 0, 0, kBackdropDarkening);
    CGContextFillRect(ctx, CGRectMake(0, 0, width, height));

    CGImageRef blurred = CGBitmapContextCreateImage(ctx);
    CGContextRelease(ctx);
    return blurred;
}

CGImageRef VibeCreateBlurredBackdropOfImage(VibeImage *image) {
    return VibeCreateBlurredBackdrop(image ? VibeCGImageOfImage(image) : NULL);
}

typedef void (^VibeImageResultDelivery)(id);

@interface VibeImagePreparation : NSObject
@property (nonatomic) NSMutableArray<VibeImageResultDelivery> *waiting;
@property (nonatomic, weak) NSBlockOperation *operation;
@property (nonatomic) id result;
@end
@implementation VibeImagePreparation
@end

BOOL VibeImageResultPrepared(VibeImage *image, SEL key) {
    VibeImagePreparation *work = objc_getAssociatedObject(image, key);
    return work && !work.waiting;
}

void VibePrepareImageResult(VibeImage *image, SEL key, NSOperationQueuePriority priority,
                            id (^produce)(VibeImage *), void (^completion)(id)) {
    NSCAssert(NSThread.isMainThread, @"Artwork is requested on main");
    VibeImagePreparation *work = objc_getAssociatedObject(image, key);
    if (work) {
        if (work.operation && priority > work.operation.queuePriority) {
            work.operation.queuePriority = priority;
            if (priority >= NSOperationQueuePriorityHigh) work.operation.qualityOfService = NSQualityOfServiceUserInitiated;
        }
        if (completion) {
            if (work.waiting) {
                [work.waiting addObject:[completion copy]];
            } else {
                completion(work.result);
            }
        }
        return;
    }
    work = [VibeImagePreparation new];
    work.waiting = [NSMutableArray array];
    if (completion) {
        [work.waiting addObject:[completion copy]];
    }
    objc_setAssociatedObject(image, key, work, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    static NSOperationQueue *queue;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        queue = [NSOperationQueue new];
        queue.name = @"vibe.artwork.preparation";
        queue.maxConcurrentOperationCount = 2;
    });
    __weak VibeImage *weakImage = image;
    NSBlockOperation *operation = [NSBlockOperation blockOperationWithBlock:^{
        id result = produce(weakImage);
        dispatch_async(dispatch_get_main_queue(), ^{
            work.result = result;
            work.operation = nil;
            NSArray<VibeImageResultDelivery> *waiting = work.waiting;
            work.waiting = nil;
            for (VibeImageResultDelivery deliver in waiting) deliver(result);
        });
    }];
    operation.queuePriority = priority;
    operation.qualityOfService = priority >= NSOperationQueuePriorityHigh
            ? NSQualityOfServiceUserInitiated : NSQualityOfServiceUtility;
    work.operation = operation;
    [queue addOperation:operation];
}
