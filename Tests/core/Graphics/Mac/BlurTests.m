#import <XCTest/XCTest.h>
#import <Accelerate/Accelerate.h>
#import "PlatformImage.h"
#import "NSImage+Blur.h"

@interface BlurTests : XCTestCase
@end

@implementation BlurTests

#pragma mark - The routine as UIImage (VibeBlur) had it, kept to prove the move

static const CGFloat kBackdropExtent = 64;
static const CGFloat kBackdropBlurFraction = 0.14;
static const CGFloat kBackdropDarkening = 0.45;

static void OldBoxBlurContext(CGContextRef ctx, size_t width, size_t height) {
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

static CGImageRef OldRenderBlurredBackdrop(CGImageRef source) CF_RETURNS_RETAINED {
    if (!source) {
        return nil;
    }
    size_t sourceWidth = CGImageGetWidth(source);
    size_t sourceHeight = CGImageGetHeight(source);
    if (sourceWidth == 0 || sourceHeight == 0) {
        return nil;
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
        return nil;
    }
    CGContextSetInterpolationQuality(ctx, kCGInterpolationHigh);
    CGContextDrawImage(ctx, CGRectMake(0, 0, width, height), source);

    OldBoxBlurContext(ctx, width, height);

    CGContextSetRGBFillColor(ctx, 0, 0, 0, kBackdropDarkening);
    CGContextFillRect(ctx, CGRectMake(0, 0, width, height));

    CGImageRef blurred = CGBitmapContextCreateImage(ctx);
    CGContextRelease(ctx);
    return blurred;
}

#pragma mark - Sources

// A pattern with edges and gradients, so a changed blur shows.
static CGImageRef PatternImage(size_t width, size_t height, BOOL alpha, BOOL gray) CF_RETURNS_RETAINED {
    CGColorSpaceRef space = gray ? CGColorSpaceCreateDeviceGray() : CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGBitmapInfo info = gray ? (CGBitmapInfo)kCGImageAlphaNone
            : (CGBitmapInfo)(alpha ? kCGImageAlphaPremultipliedLast : kCGImageAlphaNoneSkipLast);
    CGContextRef ctx = CGBitmapContextCreate(NULL, width, height, 8, 0, space, info);
    CGColorSpaceRelease(space);
    for (size_t y = 0; y < height; y += 1) {
        for (size_t x = 0; x < width; x += 1) {
            CGFloat r = (CGFloat)x / width, g = (CGFloat)y / height, b = ((x / 7 + y / 5) % 2) ? 0.9 : 0.1;
            CGFloat a = alpha ? (CGFloat)((x * 13 + y * 7) % 256) / 255 : 1;
            CGContextSetRGBFillColor(ctx, r, g, b, a);
            CGContextFillRect(ctx, CGRectMake(x, y, 1, 1));
        }
    }
    CGImageRef image = CGBitmapContextCreateImage(ctx);
    CGContextRelease(ctx);
    return image;
}

static CGImageRef SolidImage(size_t width, size_t height, CGFloat white) CF_RETURNS_RETAINED {
    CGColorSpaceRef space = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGContextRef ctx = CGBitmapContextCreate(NULL, width, height, 8, 0, space, (CGBitmapInfo)kCGImageAlphaNoneSkipLast);
    CGColorSpaceRelease(space);
    CGContextSetRGBFillColor(ctx, white, white, white, 1);
    CGContextFillRect(ctx, CGRectMake(0, 0, width, height));
    CGImageRef image = CGBitmapContextCreateImage(ctx);
    CGContextRelease(ctx);
    return image;
}

// TRAP: only each row's pixels. A row's padding past them is never written,
// so it differs from run to run.
static NSData *Bytes(CGImageRef image) {
    NSData *all = CFBridgingRelease(CGDataProviderCopyData(CGImageGetDataProvider(image)));
    size_t rowBytes = CGImageGetBytesPerRow(image);
    size_t pixelBytes = CGImageGetWidth(image) * CGImageGetBitsPerPixel(image) / 8;
    NSMutableData *pixels = [NSMutableData dataWithCapacity:pixelBytes * CGImageGetHeight(image)];
    for (size_t y = 0; y < CGImageGetHeight(image); y += 1) {
        [pixels appendBytes:(const uint8_t *)all.bytes + y * rowBytes length:pixelBytes];
    }
    return pixels;
}

static NSImage *ImageOf(CGImageRef image) {
    return [[NSImage alloc] initWithCGImage:image size:NSZeroSize];
}

#pragma mark - The shared function

- (void)testMatchesTheOldRoutineByteForByte {
    struct { size_t width, height; BOOL alpha, gray; const char *name; } cases[] = {
        {300, 120, NO, NO, "wide"},
        {90, 400, NO, NO, "portrait"},
        {1, 1, NO, NO, "1x1"},
        {128, 128, YES, NO, "alpha"},
        {100, 70, NO, YES, "gray"},
        {64, 64, NO, NO, "at the extent"},
    };
    for (size_t i = 0; i < sizeof(cases) / sizeof(cases[0]); i += 1) {
        CGImageRef source = PatternImage(cases[i].width, cases[i].height, cases[i].alpha, cases[i].gray);
        CGImageRef expected = OldRenderBlurredBackdrop(source);
        CGImageRef actual = VibeCreateBlurredBackdrop(source);
        XCTAssert(expected && actual, @"%s", cases[i].name);
        XCTAssertEqual(CGImageGetWidth(actual), CGImageGetWidth(expected), @"%s", cases[i].name);
        XCTAssertEqual(CGImageGetHeight(actual), CGImageGetHeight(expected), @"%s", cases[i].name);
        XCTAssertEqual(CGImageGetBytesPerRow(actual), CGImageGetBytesPerRow(expected), @"%s", cases[i].name);
        XCTAssertEqual(CGImageGetBitmapInfo(actual), CGImageGetBitmapInfo(expected), @"%s", cases[i].name);
        XCTAssertEqualObjects(Bytes(actual), Bytes(expected), @"%s", cases[i].name);
        CGImageRelease(expected);
        CGImageRelease(actual);
        CGImageRelease(source);
    }
}

- (void)testTheLongSideIs64Pixels {
    CGImageRef wide = PatternImage(300, 120, NO, NO);
    CGImageRef tall = PatternImage(90, 400, NO, NO);
    CGImageRef dot = PatternImage(1, 1, NO, NO);
    CGImageRef a = VibeCreateBlurredBackdrop(wide);
    CGImageRef b = VibeCreateBlurredBackdrop(tall);
    CGImageRef c = VibeCreateBlurredBackdrop(dot);
    XCTAssertEqual(CGImageGetWidth(a), 64u);
    XCTAssertEqual(CGImageGetHeight(a), 26u);
    XCTAssertEqual(CGImageGetWidth(b), 14u);
    XCTAssertEqual(CGImageGetHeight(b), 64u);
    XCTAssertEqual(CGImageGetWidth(c), 64u);
    XCTAssertEqual(CGImageGetHeight(c), 64u);
    CGImageRelease(a); CGImageRelease(b); CGImageRelease(c);
    CGImageRelease(wide); CGImageRelease(tall); CGImageRelease(dot);
}

- (void)testIsDeterministic {
    CGImageRef source = PatternImage(200, 150, YES, NO);
    CGImageRef first = VibeCreateBlurredBackdrop(source);
    CGImageRef second = VibeCreateBlurredBackdrop(source);
    XCTAssertEqualObjects(Bytes(first), Bytes(second));
    CGImageRelease(first);
    CGImageRelease(second);
    CGImageRelease(source);
}

// White under black at 0.45 is 0.55 white in every channel.
- (void)testDarkensWhiteToJustOverHalf {
    CGImageRef source = SolidImage(80, 80, 1);
    CGImageRef backdrop = VibeCreateBlurredBackdrop(source);
    NSData *bytes = Bytes(backdrop);
    const uint8_t *px = bytes.bytes;
    size_t rowBytes = CGImageGetBytesPerRow(backdrop);
    for (size_t y = 0; y < CGImageGetHeight(backdrop); y += 1) {
        for (size_t x = 0; x < CGImageGetWidth(backdrop); x += 1) {
            // BGRX: skip the unused fourth byte.
            for (size_t c = 0; c < 3; c += 1) {
                uint8_t value = px[y * rowBytes + x * 4 + c];
                XCTAssert(value >= 139 && value <= 142, @"(%zu, %zu) channel %zu is %u", x, y, c, value);
            }
        }
    }
    CGImageRelease(backdrop);
    CGImageRelease(source);
}

- (void)testNullInputIsNull {
    XCTAssertTrue(VibeCreateBlurredBackdrop(NULL) == NULL);
}

#pragma mark - NSImage (VibeBlur)

- (void)testAnEmptyImageHasNoBackdrop {
    XCTAssertNil([NSImage new].vibeBlurredBackdrop);
}

- (void)testTheBackdropIsTheSharedOneMemoized {
    CGImageRef source = PatternImage(120, 120, NO, NO);
    NSImage *image = ImageOf(source);
    NSImage *backdrop = image.vibeBlurredBackdrop;
    XCTAssertNotNil(backdrop);
    XCTAssertEqual(image.vibeBlurredBackdrop, backdrop);
    XCTAssertEqual(backdrop.size.width, 64);
    CGImageRef expected = VibeCreateBlurredBackdrop(source);
    CGImageRef actual = [backdrop CGImageForProposedRect:NULL context:nil hints:nil];
    XCTAssertEqualObjects(Bytes(actual), Bytes(expected));
    CGImageRelease(expected);
    CGImageRelease(source);
}

- (void)testPreparationCallsBackOnMainWithTheMemoizedBackdrop {
    CGImageRef source = PatternImage(160, 90, NO, NO);
    NSImage *image = ImageOf(source);
    CGImageRelease(source);
    XCTAssertFalse(image.vibeBackdropPrepared);
    XCTestExpectation *first = [self expectationWithDescription:@"first"];
    XCTestExpectation *second = [self expectationWithDescription:@"second"];
    __block NSImage *firstResult;
    __block NSImage *secondResult;
    [image vibePrepareBackdrop:NSOperationQueuePriorityNormal completion:^(NSImage *backdrop) {
        XCTAssertTrue(NSThread.isMainThread);
        firstResult = backdrop;
        [first fulfill];
    }];
    [image vibePrepareBackdrop:NSOperationQueuePriorityHigh completion:^(NSImage *backdrop) {
        XCTAssertTrue(NSThread.isMainThread);
        secondResult = backdrop;
        [second fulfill];
    }];
    XCTAssertFalse(image.vibeBackdropPrepared);
    [self waitForExpectations:@[first, second] timeout:10];
    XCTAssertTrue(image.vibeBackdropPrepared);
    XCTAssertNotNil(firstResult);
    XCTAssertEqual(firstResult, secondResult);
    XCTAssertEqual(firstResult, image.vibeBlurredBackdrop);

    // Once prepared, a completion is called at once, on main.
    __block NSImage *lateResult;
    [image vibePrepareBackdrop:NSOperationQueuePriorityLow completion:^(NSImage *backdrop) {
        lateResult = backdrop;
    }];
    XCTAssertEqual(lateResult, firstResult);
}

@end
