//
//  VibeEQCurveView.m
//  vibe-libs
//
//  The parametric graph. The curve is sampled only when it draws, so a view
//  that isn't shown computes nothing.
//

#import "VibeEQEditorParts.h"

#import "VibeEQEditorFormat.h"
#import "VibeEQEditorMath.h"
#import "VibeListeningBiquad.h"
#import "NSView+DarkMode.h"

static const NSEdgeInsets kPlotInsets = {12, 38, 20, 12};  // top, left, bottom, right
static const CGFloat kNodeRadius = 8;
static const CGFloat kHitRadius = 12;

NSColor *VibeEQBandColor(NSUInteger index) {
    // Adjacent band numbers stay far apart in hue, even on a flat preset.
    static const unsigned short hues[] = {
        28, 153, 195, 249, 337, 54, 176, 217, 285, 8,
        99, 164, 233, 309, 42, 128, 185, 266, 324, 67,
    };
    static NSColor *palette[sizeof(hues) / sizeof(hues[0])];
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        for (NSUInteger i = 0; i < sizeof(hues) / sizeof(hues[0]); i++) {
            CGFloat hue = hues[i] / 360.0;
            palette[i] = [NSColor colorWithName:nil dynamicProvider:^NSColor *(NSAppearance *appearance) {
                BOOL dark = appearance.isDark;
                return [NSColor colorWithHue:hue saturation:dark ? 0.46 : 0.74 brightness:dark ? 0.94 : 0.64 alpha:1];
            }];
        }
    });
    return palette[index % (sizeof(hues) / sizeof(hues[0]))];
}

typedef NS_ENUM(NSInteger, VibeEQDragMode) {
    VibeEQDragModeNone,
    VibeEQDragModeMove,
    VibeEQDragModeQ,
};

@implementation VibeEQCurveView {
    // The curve, in dB, one per sample, and the range it needs. Empty until
    // asked for.
    NSMutableData *_samples;
    NSData *_frequencies;
    CGFloat _sampleWidth;
    double _gridRate;
    NSArray<VibeEQBand *> *_sampledBands;
    NSArray<NSData *> *_bandResponses;
    double _neededRange;
    BOOL _curveValid;
    // TRAP: a drag holds the axis, so the node stays under the pointer. It only
    // widens.
    double _heldRange;
    VibeEQDragMode _dragMode;
    NSPoint _dragAnchor;
    VibeEQBand *_dragAnchorBand;
    NSPoint _grabOffset;
    BOOL _changedInGesture;
    NSArray<VibeEQAccessibilitySlider *> *_elements;
    NSMapTable<NSData *, NSBezierPath *> *_bandPaths;
    NSRect _pathPlot;
    double _pathRange;
}

- (instancetype)initWithFrame:(NSRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        _bands = @[];
        _sampleRate = kVibeListeningPreviewRate;
        _selectedIndex = NSNotFound;
        _enabled = YES;
        _locale = NSLocale.currentLocale;
        _strings = [[VibeEQEditorStrings alloc] init];
        _samples = [NSMutableData data];
        [self setAccessibilityElement:YES];
        [self setAccessibilityRole:NSAccessibilityGroupRole];
    }
    return self;
}

- (BOOL)isOpaque {
    return NO;
}

#pragma mark - Values

- (void)setEqOptions:(VibeEQOptions)options {
    if (_eqOptions == options) return;
    _eqOptions = options;
    _sampledBands = nil;
    [self invalidateCurve];
}

- (void)setSampleRate:(double)sampleRate {
    double rate = VibeListeningRateOrPreview(sampleRate);
    if (_sampleRate != rate) {
        _sampleRate = rate;
        [self invalidateCurve];
    }
}

- (void)setBands:(NSArray<VibeEQBand *> *)bands {
    if ([_bands isEqualToArray:bands]) return;
    NSRect oldFocusRing = self.focusRingMaskBounds;
    NSUInteger oldCount = _bands.count;
    _bands = [bands copy];
    if (_selectedIndex != NSNotFound && _selectedIndex >= _bands.count) {
        _selectedIndex = NSNotFound;
    }
    if (_bands.count != oldCount) {
        _elements = nil;
        NSAccessibilityPostNotification(self, NSAccessibilityLayoutChangedNotification);
    }
    [self invalidateCurve];
    if (!NSEqualRects(oldFocusRing, self.focusRingMaskBounds)) [self noteFocusRingMaskChanged];
}

- (void)setSelectedIndex:(NSUInteger)selectedIndex {
    _selectedIndex = selectedIndex < _bands.count ? selectedIndex : NSNotFound;
    self.needsDisplay = YES;
    [self noteFocusRingMaskChanged];
}

- (void)setEnabled:(BOOL)enabled {
    _enabled = enabled;
    if (!enabled) {
        _dragMode = VibeEQDragModeNone;
    }
    self.needsDisplay = YES;
}

- (void)setLocale:(NSLocale *)locale {
    _locale = [locale copy];
    self.needsDisplay = YES;
}

- (void)setStrings:(VibeEQEditorStrings *)strings {
    _strings = [strings copy];
    self.accessibilityLabel = strings.curveAccessibilityLabel;
    _elements = nil;
}

- (void)invalidateCurve {
    _curveValid = NO;
    self.needsDisplay = YES;
}

- (void)setFrameSize:(NSSize)newSize {
    [super setFrameSize:newSize];
    [self invalidateCurve];
}

// Replaces one band and tells the owner, when it changed.
- (void)replaceBandAtIndex:(NSUInteger)index with:(VibeEQBand *)band {
    if (index >= _bands.count || [band isEqual:_bands[index]]) {
        return;
    }
    NSMutableArray<VibeEQBand *> *bands = [_bands mutableCopy];
    bands[index] = band;
    _bands = bands;
    _changedInGesture = YES;
    [self invalidateCurve];
    if (_dragMode == VibeEQDragModeNone) [self noteFocusRingMaskChanged];
    [self.owner face:self didChangeBands:_bands];
}

- (void)endEdit {
    if (_changedInGesture) {
        _changedInGesture = NO;
        [self.owner faceDidEndEditing:self];
    }
}

- (void)selectBand:(NSUInteger)index {
    if (index == _selectedIndex) {
        return;
    }
    self.selectedIndex = index;
    [self.owner face:self didSelectBandAtIndex:_selectedIndex];
}

static VibeEQBand *VibeEQBandMoved(VibeEQBand *band, double frequency, double gainDB, double q) {
    return VibeEQBandChanged(band, band.type, frequency, gainDB, q);
}

// "1,000 Hz, +3.0 dB, Q 1.4". A pass filter has no gain: "30 Hz, Q 0.71".
static NSString *VibeEQNodeAccessibilityValue(VibeEQBand *band, NSLocale *locale) {
    NSString *frequency = VibeEQFormatFrequency(band.frequency, locale);
    NSString *q = [@"Q " stringByAppendingString:VibeEQFormatQ(band.q, locale)];
    if (!VibeEQBandHasGain(band.type)) {
        return [NSString stringWithFormat:@"%@, %@", frequency, q];
    }
    return [NSString stringWithFormat:@"%@, %@, %@", frequency, VibeEQFormatGain(band.gainDB, locale), q];
}

#pragma mark - Geometry

- (NSRect)plotRect {
    return VibeEQPlotRect(self.bounds, kPlotInsets);
}

- (void)prepareFrequencyGrid:(CGFloat)width {
    if (_frequencies && width == _sampleWidth && _gridRate == _sampleRate) return;
    _sampleWidth = width;
    _gridRate = _sampleRate;
    _sampledBands = nil;
    NSUInteger count = width > 0 ? (NSUInteger)ceil(width) + 1 : 0;
    NSMutableData *grid = [NSMutableData dataWithLength:count * sizeof(double)];
    double *hz = grid.mutableBytes;
    for (NSUInteger i = 0; i < count; i++) {
        hz[i] = VibeEQFrequencyForX(MIN((CGFloat)i, width), 0, width);
        if (hz[i] > _sampleRate * 0.5) {
            grid.length = i * sizeof(double);
            break;
        }
    }
    _frequencies = grid;
}

- (NSData *)responseForBand:(VibeEQBand *)band {
    NSMutableData *response = [NSMutableData dataWithLength:_frequencies.length];
    if (band.neutral) return response;
    const double *hz = _frequencies.bytes;
    double *db = response.mutableBytes;
    NSUInteger count = response.length / sizeof(double);
    VibeListeningBiquad filters[kVibeEQMaxSections];
    NSUInteger sections = VibeEQSectionCount(band);
    for (NSUInteger section = 0; section < sections; section++) {
        filters[section] = VibeEQFilter(band.type, band.frequency, band.gainDB,
                                        VibeEQSectionQ(band, section), _sampleRate, _eqOptions);
    }
    for (NSUInteger i = 0; i < count; i++) {
        db[i] = VibeEQResponseDB(filters, sections, hz[i], _sampleRate);
    }
    return response;
}

// During a drag only the moving band's response changes. Sum the responses
// in band order, just as the audio filters combine in dB.
- (void)ensureCurve {
    if (_curveValid) {
        return;
    }
    _curveValid = YES;
    [self prepareFrequencyGrid:NSWidth(self.plotRect)];
    _samples.length = _frequencies.length;
    [_samples resetBytesInRange:NSMakeRange(0, _samples.length)];
    double *samples = _samples.mutableBytes;
    NSUInteger count = _samples.length / sizeof(double);
    NSMutableArray *responses = [NSMutableArray arrayWithCapacity:_bands.count];
    double largest = 0;
    for (NSUInteger i = 0; i < _bands.count; i++) {
        VibeEQBand *band = _bands[i];
        NSData *response = i < _sampledBands.count && [band isEqual:_sampledBands[i]]
            ? _bandResponses[i] : [self responseForBand:band];
        [responses addObject:response];
        const double *db = response.bytes;
        for (NSUInteger j = 0; j < count; j++) samples[j] += db[j];
        if (band.enabled && VibeEQBandHasGain(band.type)) {
            largest = MAX(largest, fabs(band.gainDB));
        }
    }
    _sampledBands = [_bands copy];
    _bandResponses = responses;
    for (NSUInteger i = 0; i < count; i++) {
        if (isfinite(samples[i])) largest = MAX(largest, fabs(samples[i]));
    }
    _neededRange = VibeEQRangeForPeak(largest);
}

- (double)rangeDB {
    [self ensureCurve];
    return _dragMode != VibeEQDragModeNone ? MAX(_heldRange, _neededRange) : _neededRange;
}

- (NSPoint)nodeCenterForBandAtIndex:(NSUInteger)index {
    if (index >= _bands.count) {
        return NSZeroPoint;
    }
    VibeEQBand *band = _bands[index];
    NSRect plot = self.plotRect;
    // A pass filter's response at its cutoff is Q in linear amplitude.
    double gain = VibeEQBandHasGain(band.type) ? band.gainDB : 20 * log10(band.q);
    return NSMakePoint(VibeEQXForFrequency(band.frequency, NSMinX(plot), NSWidth(plot)),
                       VibeEQYForGain(gain, NSMinY(plot), NSHeight(plot), self.rangeDB));
}

- (NSUInteger)nodeIndexAtPoint:(NSPoint)point {
    NSUInteger count = MIN(_bands.count, kVibeListeningMaxBands);
    CGPoint nodes[kVibeListeningMaxBands];
    for (NSUInteger i = 0; i < count; i++) {
        nodes[i] = [self nodeCenterForBandAtIndex:i];
    }
    // The selected node is drawn on top, so it wins a tie.
    NSUInteger index = VibeEQNodeIndexAtPoint(nodes, count, point, kHitRadius);
    if (_selectedIndex != NSNotFound && index != NSNotFound && index != _selectedIndex) {
        CGFloat dx = nodes[_selectedIndex].x - point.x, dy = nodes[_selectedIndex].y - point.y;
        CGFloat ix = nodes[index].x - point.x, iy = nodes[index].y - point.y;
        if (dx * dx + dy * dy <= ix * ix + iy * iy) {
            return _selectedIndex;
        }
    }
    return index;
}

- (NSRect)nodeRectForBandAtIndex:(NSUInteger)index {
    NSPoint center = [self nodeCenterForBandAtIndex:index];
    return NSMakeRect(center.x - kNodeRadius, center.y - kNodeRadius, kNodeRadius * 2, kNodeRadius * 2);
}

#pragma mark - Drawing

- (void)drawRect:(NSRect)dirtyRect {
    NSRect plot = self.plotRect;
    if (NSIsEmptyRect(plot)) {
        return;
    }
    double range = self.rangeDB;
    NSDictionary *labelAttributes = @{
        NSFontAttributeName: VibeEQLabelFont(),
        NSForegroundColorAttributeName: NSColor.secondaryLabelColor,
    };

    [[NSColor.labelColor colorWithAlphaComponent:0.04] setFill];
    [[NSBezierPath bezierPathWithRoundedRect:plot xRadius:4 yRadius:4] fill];

    // The frequency grid: a line at each 1 to 9 of a decade, labeled at 2, 5,
    // and 10.
    NSString *last = VibeEQFormatShortFrequency(kVibeEQMaxFrequency, self.locale);
    CGFloat lastStart = NSMaxX(plot) - [last sizeWithAttributes:labelAttributes].width;
    CGFloat previousEnd = -CGFLOAT_MAX;
    for (double decade = 10; decade <= 10000; decade *= 10) {
        for (int step = 1; step <= 10; step++) {
            double frequency = decade * step;
            if (frequency < kVibeEQMinFrequency || frequency > kVibeEQMaxFrequency || (step == 10 && decade < 10000)) {
                continue;
            }
            CGFloat x = round(VibeEQXForFrequency(frequency, NSMinX(plot), NSWidth(plot))) + 0.5;
            BOOL labeled = step == 1 || step == 2 || step == 5 || step == 10;
            [VibeEQGridColor(labeled ? kVibeEQMajorGridAlpha : kVibeEQMinorGridAlpha) setFill];
            NSRectFillUsingOperation(NSMakeRect(x - 0.5, NSMinY(plot), 1, NSHeight(plot)),
                                     NSCompositingOperationSourceOver);
            if (labeled) {
                BOOL endpoint = frequency == kVibeEQMaxFrequency;
                NSString *label = endpoint ? last : VibeEQFormatShortFrequency(frequency, self.locale);
                NSSize size = [label sizeWithAttributes:labelAttributes];
                CGFloat lx = VibeEQClamp(x - size.width / 2, NSMinX(plot), NSMaxX(plot) - size.width);
                if (!VibeEQLabelFits(lx, size.width, previousEnd, endpoint ? CGFLOAT_MAX : lastStart)) continue;
                [label drawAtPoint:NSMakePoint(lx, NSMinY(plot) - 4 - size.height) withAttributes:labelAttributes];
                previousEnd = lx + size.width;
            }
        }
    }

    VibeEQDrawGainGrid(plot, range, range > kVibeEQNarrowRangeDB ? 12 : 6);

    [NSGraphicsContext saveGraphicsState];
    NSRectClip(plot);
    BOOL dark = self.isDark;
    if (!_bandPaths || !NSEqualRects(_pathPlot, plot) || _pathRange != range) {
        // A response is immutable and reused until its band or frequency grid changes.
        _bandPaths = [NSMapTable mapTableWithKeyOptions:NSPointerFunctionsWeakMemory | NSPointerFunctionsObjectPointerPersonality
                                           valueOptions:NSPointerFunctionsStrongMemory];
        _pathPlot = plot;
        _pathRange = range;
    }
    for (NSUInteger i = 0; i < _bands.count; i++) {
        if (i != _selectedIndex) [self drawResponseAtIndex:i];
    }
    if (_selectedIndex != NSNotFound) [self drawResponseAtIndex:_selectedIndex];
    NSBezierPath *curve = [self pathForResponse:_samples range:range step:1];
    NSColor *total = dark ? [NSColor colorWithSRGBRed:0.96 green:0.95 blue:0.92 alpha:1]
                          : [NSColor colorWithWhite:0.19 alpha:1];
    [total setStroke];
    curve.lineWidth = 2;
    curve.lineJoinStyle = NSLineJoinStyleRound;
    [curve stroke];
    [NSGraphicsContext restoreGraphicsState];

    for (NSUInteger i = 0; i < _bands.count; i++) {
        if (i != _selectedIndex) {
            [self drawNodeAtIndex:i];
        }
    }
    if (_selectedIndex != NSNotFound) {
        [self drawNodeAtIndex:_selectedIndex];
    }
}

- (void)drawResponseAtIndex:(NSUInteger)index {
    if (!_bands[index].enabled) return;
    NSData *response = _bandResponses[index];
    if (!response.length) return;
    NSBezierPath *path = [_bandPaths objectForKey:response];
    if (!path) {
        path = [self pathForResponse:response range:_pathRange step:2];
        [_bandPaths setObject:path forKey:response];
    }
    NSColor *color = VibeEQBandColor(index);
    BOOL selected = index == _selectedIndex;
    if (selected) {
        NSBezierPath *fill = [path copy];
        CGFloat zero = NSMidY(_pathPlot);
        [fill lineToPoint:NSMakePoint(path.currentPoint.x, zero)];
        [fill lineToPoint:NSMakePoint(NSMinX(_pathPlot), zero)];
        [fill closePath];
        [[color colorWithAlphaComponent:0.12] setFill];
        [fill fill];
    }
    [[color colorWithAlphaComponent:selected ? 0.95 : 0.52] setStroke];
    path.lineWidth = selected ? 1.6 : 1;
    [path stroke];
}

- (NSBezierPath *)pathForResponse:(NSData *)response range:(double)range step:(NSUInteger)step {
    NSRect plot = self.plotRect;
    const double *samples = response.bytes;
    NSUInteger count = response.length / sizeof(double);
    NSBezierPath *path = [NSBezierPath bezierPath];
    for (NSUInteger i = 0; i < count; i = MIN(i + step, count - 1)) {
        double db = isfinite(samples[i]) ? samples[i] : -range * 2;
        NSPoint point = NSMakePoint(NSMinX(plot) + MIN((CGFloat)i, NSWidth(plot)),
                                    NSMinY(plot) + NSHeight(plot) * (CGFloat)((db + range) / (2 * range)));
        i == 0 ? [path moveToPoint:point] : [path lineToPoint:point];
        if (i + 1 == count) break;
    }
    return path;
}

- (void)drawNodeAtIndex:(NSUInteger)index {
    VibeEQBand *band = _bands[index];
    NSRect rect = [self nodeRectForBandAtIndex:index];
    NSColor *rim = band.enabled ? VibeEQBandColor(index) : NSColor.systemGrayColor;
    [rim setStroke];
    if (index == _selectedIndex) {
        [[NSBezierPath bezierPathWithOvalInRect:NSInsetRect(rect, -3.5, -3.5)] stroke];
    }
    NSBezierPath *circle = [NSBezierPath bezierPathWithOvalInRect:rect];
    [[NSColor colorWithSRGBRed:0.15 green:0.16 blue:0.19 alpha:1] setFill];
    [circle fill];
    circle.lineWidth = 2;
    [circle stroke];

    NSString *number = [NSString stringWithFormat:@"%lu", (unsigned long)index + 1];
    NSDictionary *attributes = @{
        NSFontAttributeName: [NSFont monospacedDigitSystemFontOfSize:9 weight:NSFontWeightBold],
        NSForegroundColorAttributeName: NSColor.whiteColor,
    };
    NSSize size = [number sizeWithAttributes:attributes];
    [number drawAtPoint:NSMakePoint(NSMidX(rect) - size.width / 2, NSMidY(rect) - size.height / 2)
         withAttributes:attributes];
}

- (NSRect)focusRingMaskBounds {
    // The selection halo moves with the point. AppKit animates its keyboard
    // focus ring again whenever a moving mask is invalidated.
    if (!_enabled || _dragMode != VibeEQDragModeNone || _selectedIndex == NSNotFound) return NSZeroRect;
    return NSInsetRect([self nodeRectForBandAtIndex:_selectedIndex], -1, -1);
}

- (void)drawFocusRingMask {
    if (!NSIsEmptyRect(self.focusRingMaskBounds)) {
        [[NSBezierPath bezierPathWithOvalInRect:[self nodeRectForBandAtIndex:_selectedIndex]] fill];
    }
}

- (void)viewDidChangeEffectiveAppearance {
    [super viewDidChangeEffectiveAppearance];
    self.needsDisplay = YES;
}

#pragma mark - Mouse

- (BOOL)acceptsFirstMouse:(NSEvent *)event {
    return YES;
}

- (void)mouseDown:(NSEvent *)event {
    if (!self.enabled) {
        return;
    }
    NSPoint point = [self convertPoint:event.locationInWindow fromView:nil];
    NSUInteger index = [self nodeIndexAtPoint:point];
    if (index == NSNotFound && event.clickCount == 2 && NSPointInRect(point, self.plotRect) &&
        _bands.count < kVibeListeningMaxBands) {
        VibeEQBand *band = [VibeEQBand bandWithType:VibeEQBandTypePeak
                                          frequency:[self frequencyAtX:point.x]
                                             gainDB:[self gainAtY:point.y]
                                                  q:1];
        [self commitBands:[_bands arrayByAddingObject:band] selecting:_bands.count];
        [self.window makeFirstResponder:self];
        return;
    }
    [self selectBand:index];
    if (index == NSNotFound) {
        if (self.window.firstResponder == self) [self.window makeFirstResponder:nil];
        return;
    }
    _heldRange = self.rangeDB;
    [self anchorDragAt:point option:(event.modifierFlags & NSEventModifierFlagOption) != 0];
    [self noteFocusRingMaskChanged];
    [self.window makeFirstResponder:self];
}

// The band values at a point of the plot, rounded and snapped as an edit
// stores them.
- (double)frequencyAtX:(CGFloat)x {
    NSRect plot = self.plotRect;
    return VibeEQRoundFrequency(VibeEQFrequencyForX(x, NSMinX(plot), NSWidth(plot)));
}

- (double)gainAtY:(CGFloat)y {
    NSRect plot = self.plotRect;
    return VibeEQSnapGain(VibeEQGainForY(y, NSMinY(plot), NSHeight(plot), self.rangeDB), kVibeEQParametricStepDB,
                          kVibeEQMaxGainDB);
}

- (void)commitBands:(NSArray<VibeEQBand *> *)bands selecting:(NSUInteger)next {
    self.bands = bands;
    [self.owner face:self didChangeBands:_bands];
    self.selectedIndex = next;
    [self.owner face:self didSelectBandAtIndex:_selectedIndex];
    [self.owner faceDidEndEditing:self];
}

- (NSMenu *)menuForEvent:(NSEvent *)event {
    NSPoint point = [self convertPoint:event.locationInWindow fromView:nil];
    NSUInteger index = [self nodeIndexAtPoint:point];
    if (!self.enabled) return nil;
    NSMenu *menu = [self.owner.menu copy];
    if (index == NSNotFound) return NSPointInRect(point, self.plotRect) ? menu : nil;
    [self selectBand:index];
    if (!menu) menu = [[NSMenu alloc] init];
    if (menu.numberOfItems) [menu insertItem:NSMenuItem.separatorItem atIndex:0];
    NSMenuItem *item = [menu insertItemWithTitle:_strings.removeBand action:@selector(removeClickedBand:) keyEquivalent:@"" atIndex:0];
    item.target = self;
    item.representedObject = _bands[index];
    return menu;
}

- (void)removeClickedBand:(NSMenuItem *)item {
    NSUInteger index = [_bands indexOfObjectIdenticalTo:item.representedObject];
    if (self.enabled && index != NSNotFound) {
        [self removeBandAtIndex:index];
    }
}

- (void)removeBandAtIndex:(NSUInteger)index {
    NSMutableArray *bands = [_bands mutableCopy];
    [bands removeObjectAtIndex:index];
    [self commitBands:bands selecting:VibeEQSelectionAfterRemoving(index, bands.count)];
}

// A drag's changes are measured from its anchor, which moves when Option is
// pressed or let go, so switching mid-drag never jumps.
- (void)anchorDragAt:(NSPoint)point option:(BOOL)option {
    _dragMode = option ? VibeEQDragModeQ : VibeEQDragModeMove;
    _dragAnchor = point;
    _dragAnchorBand = _bands[_selectedIndex];
    NSPoint center = [self nodeCenterForBandAtIndex:_selectedIndex];
    _grabOffset = NSMakePoint(center.x - point.x, center.y - point.y);
}

- (void)mouseDragged:(NSEvent *)event {
    if (_dragMode == VibeEQDragModeNone || _selectedIndex == NSNotFound) {
        return;
    }
    NSPoint point = [self convertPoint:event.locationInWindow fromView:nil];
    BOOL option = (event.modifierFlags & NSEventModifierFlagOption) != 0;
    if (option != (_dragMode == VibeEQDragModeQ)) {
        [self anchorDragAt:point option:option];
    }
    VibeEQBand *band = _dragAnchorBand;
    if (_dragMode == VibeEQDragModeQ) {
        double q = VibeEQRoundQ(VibeEQQForVerticalDrag(band.q, point.y - _dragAnchor.y));
        [self replaceBandAtIndex:_selectedIndex with:VibeEQBandMoved(band, band.frequency, band.gainDB, q)];
        return;
    }
    double frequency = point.x == _dragAnchor.x ? band.frequency : [self frequencyAtX:point.x + _grabOffset.x];
    double gain = band.gainDB, q = band.q;
    if (point.y != _dragAnchor.y) {
        double db = [self gainAtY:point.y + _grabOffset.y];
        if (VibeEQBandHasGain(band.type)) gain = db;
        else q = VibeEQRoundQ(pow(10, db / 20));
    }
    [self replaceBandAtIndex:_selectedIndex with:VibeEQBandMoved(band, frequency, gain, q)];
    // A widened axis moves every node, so the grab is measured again.
    if (self.rangeDB > _heldRange) {
        _heldRange = self.rangeDB;
        [self anchorDragAt:point option:NO];
    }
}

- (void)mouseUp:(NSEvent *)event {
    if (_dragMode == VibeEQDragModeNone) {
        return;
    }
    _dragMode = VibeEQDragModeNone;
    self.needsDisplay = YES;
    [self noteFocusRingMaskChanged];
    [self endEdit];
}

- (void)scrollWheel:(NSEvent *)event {
    NSPoint point = [self convertPoint:event.locationInWindow fromView:nil];
    NSUInteger index = [self nodeIndexAtPoint:point];
    if (index == NSNotFound) {
        index = _selectedIndex;
    }
    if (!self.enabled || index == NSNotFound) {
        [super scrollWheel:event];
        return;
    }
    // Momentum after a trackpad's lift would edit after the edit ended.
    if (event.momentumPhase != NSEventPhaseNone) {
        return;
    }
    [self selectBand:index];
    CGFloat delta = event.hasPreciseScrollingDeltas ? event.scrollingDeltaY : event.scrollingDeltaY * 10;
    VibeEQBand *band = _bands[index];
    double q = VibeEQRoundQ(VibeEQQForScroll(band.q, delta));
    [self replaceBandAtIndex:index with:VibeEQBandMoved(band, band.frequency, band.gainDB, q)];
    if (event.phase == NSEventPhaseNone || (event.phase & (NSEventPhaseEnded | NSEventPhaseCancelled))) {
        [self endEdit];
    }
}

#pragma mark - Keys

- (BOOL)acceptsFirstResponder {
    return self.enabled;
}

- (BOOL)becomeFirstResponder {
    if (_selectedIndex == NSNotFound && _bands.count > 0) {
        [self selectBand:0];
    }
    self.needsDisplay = YES;
    return YES;
}

- (BOOL)resignFirstResponder {
    self.needsDisplay = YES;
    return YES;
}

- (void)keyDown:(NSEvent *)event {
    if (!self.enabled || ![self handleKey:event]) {
        [super keyDown:event];
    }
}

// The arrows move the selected node: left and right a twelfth of an octave
// (a third with Shift), up and down 0.5 dB (0.1 with Shift), Option with up
// and down changes Q. Tab moves between the nodes, then out of the graph.
- (BOOL)handleKey:(NSEvent *)event {
    NSString *characters = event.charactersIgnoringModifiers;
    if (characters.length != 1) {
        return NO;
    }
    unichar key = [characters characterAtIndex:0];
    NSEventModifierFlags flags = event.modifierFlags;
    BOOL shift = (flags & NSEventModifierFlagShift) != 0;
    BOOL option = (flags & NSEventModifierFlagOption) != 0;
    if (key == NSTabCharacter || key == NSBackTabCharacter) {
        BOOL back = key == NSBackTabCharacter || shift;
        NSUInteger count = _bands.count;
        if (!back && _selectedIndex != NSNotFound && _selectedIndex + 1 < count) {
            [self selectBand:_selectedIndex + 1];
        } else if (back && _selectedIndex != NSNotFound && _selectedIndex > 0) {
            [self selectBand:_selectedIndex - 1];
        } else if (back) {
            [self.window selectPreviousKeyView:self];
        } else {
            [self.window selectNextKeyView:self];
        }
        return YES;
    }
    if (_selectedIndex == NSNotFound) {
        return NO;
    }
    VibeEQBand *band = _bands[_selectedIndex];
    switch (key) {
        case NSLeftArrowFunctionKey:
        case NSRightArrowFunctionKey: {
            double octaves = (shift ? 1.0 / 3 : 1.0 / 12) * (key == NSLeftArrowFunctionKey ? -1 : 1);
            double frequency = VibeEQRoundFrequency(VibeEQFrequencyByOctaves(band.frequency, octaves));
            [self stepBand:VibeEQBandMoved(band, frequency, band.gainDB, band.q)];
            return YES;
        }
        case NSUpArrowFunctionKey:
        case NSDownArrowFunctionKey: {
            BOOL up = key == NSUpArrowFunctionKey;
            if (option) {
                double q = VibeEQRoundQ(band.q * (up ? 1.1 : 1 / 1.1));
                if (q == band.q) {
                    q = VibeEQClamp(band.q + (up ? 0.01 : -0.01), kVibeEQMinQ, kVibeEQMaxQ);
                }
                [self stepBand:VibeEQBandMoved(band, band.frequency, band.gainDB, q)];
            } else if (VibeEQBandHasGain(band.type)) {
                double step = shift ? kVibeEQParametricStepDB : kVibeEQGraphicStepDB;
                double gain = VibeEQSnapGain(band.gainDB + (up ? step : -step), kVibeEQParametricStepDB, kVibeEQMaxGainDB);
                [self stepBand:VibeEQBandMoved(band, band.frequency, gain, band.q)];
            }
            return YES;
        }
        case NSDeleteCharacter:
        case NSDeleteFunctionKey: {
            [self removeBandAtIndex:_selectedIndex];
            return YES;
        }
        default:
            return NO;
    }
}

- (void)stepBand:(VibeEQBand *)band {
    [self replaceBandAtIndex:_selectedIndex with:band];
    [self endEdit];
}

#pragma mark - Accessibility

- (NSArray<VibeEQAccessibilitySlider *> *)nodeElements {
    if (!_elements) {
        NSMutableArray<VibeEQAccessibilitySlider *> *elements = [NSMutableArray array];
        __weak VibeEQCurveView *weakSelf = self;
        for (NSUInteger i = 0; i < _bands.count; i++) {
            VibeEQAccessibilitySlider *element = [[VibeEQAccessibilitySlider alloc] init];
            element.accessibilityParent = self;
            element.accessibilityLabel = VibeEQBandName(self.strings, i);
            element.valueBlock = ^NSString * {
                VibeEQCurveView *view = weakSelf;
                return view && i < view.bands.count ? VibeEQNodeAccessibilityValue(view.bands[i], view.locale) : @"";
            };
            element.frameBlock = ^NSRect {
                return NSInsetRect([weakSelf nodeRectForBandAtIndex:i], -4, -4);
            };
            element.stepBlock = ^(BOOL up) {
                [weakSelf accessibilityStepBandAtIndex:i up:up];
            };
            element.focusBlock = ^{
                [weakSelf selectBand:i];
            };
            [elements addObject:element];
        }
        _elements = elements;
    }
    return _elements;
}

// A VoiceOver step moves a gain by 0.5 dB, and a pass filter's frequency by
// a twelfth of an octave.
- (void)accessibilityStepBandAtIndex:(NSUInteger)index up:(BOOL)up {
    if (index >= _bands.count) {
        return;
    }
    [self selectBand:index];
    VibeEQBand *band = _bands[index];
    if (VibeEQBandHasGain(band.type)) {
        double gain = VibeEQSnapGain(band.gainDB + (up ? kVibeEQGraphicStepDB : -kVibeEQGraphicStepDB),
                                     kVibeEQParametricStepDB, kVibeEQMaxGainDB);
        [self stepBand:VibeEQBandMoved(band, band.frequency, gain, band.q)];
    } else {
        double frequency = VibeEQRoundFrequency(VibeEQFrequencyByOctaves(band.frequency, up ? 1.0 / 12 : -1.0 / 12));
        [self stepBand:VibeEQBandMoved(band, frequency, band.gainDB, band.q)];
    }
}

- (NSArray *)accessibilityChildren {
    return self.nodeElements;
}

- (BOOL)isAccessibilityEnabled {
    return self.enabled;
}

@end
