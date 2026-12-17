//
//  WaveformView.mm
//  vibe-libs
//

#import "WaveformViewInternal.h"
#import "WaveformView+Loading.h"
#import "WaveformRendererRegistry.h"
#import "WaveformMorphEngine.h"
#import "NSView+DarkMode.h"
#import "WaveformAccessibility.h"
#import "VibeMacros.h"
#import "VibeWeakProxy.h"

// A press that travels further than this is a drag, not a click.
static const CGFloat kWaveformDragHysteresis = 4;

@interface WaveformView ()
// In a window, on screen, and not occluded or hidden.
@property (nonatomic, readonly) BOOL showsFrames;
@end

// The morph's clock: the view's display link, at the screen's rate. It stops
// with the view, which then settles the morph (visibilityDidChange).
API_AVAILABLE(macos(14.0))
@interface WaveformDisplayLinkClock : NSObject <WaveformMorphClock>
- (instancetype)initWithView:(WaveformView *)view;
@end

@implementation WaveformDisplayLinkClock {
    __weak WaveformView *_view;
    // It holds the clock weakly, through a proxy, so a clock dropped without
    // stop still goes, and invalidates it.
    CADisplayLink *_link;
    void (^_tick)(void);
}

- (instancetype)initWithView:(WaveformView *)view {
    if ((self = [super init])) {
        _view = view;
    }
    return self;
}

- (void)dealloc {
    [_link invalidate];
}

- (BOOL)canTick {
    return _view.showsFrames;
}

- (void)startWithTick:(void (^)(void))tick {
    [self stop];
    WaveformView *view = _view;
    if (!view) {
        return;
    }
    _tick = [tick copy];
    _link = [view displayLinkWithTarget:[VibeWeakProxy proxyWithTarget:self] selector:@selector(step:)];
    float fastest = (float)MAX(view.window.screen.maximumFramesPerSecond, (NSInteger)60);
    _link.preferredFrameRateRange = CAFrameRateRangeMake(60, fastest, fastest);
    [_link addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
}

- (void)step:(CADisplayLink *)link {
    if (_tick) {
        _tick();
    }
}

- (void)stop {
    [_link invalidate];
    _link = nil;
    _tick = nil;
}

@end

@implementation WaveformView {
    NSString                    *_styleIdentifier;
    CGFloat                     _progress;
    NSUInteger                  _progressTracker;
    // The progress sweep's front: bars left of it have already been dipped.
    double                      _convertSweepFraction;
    BOOL                        _didClickInside;
    NSTrackingArea*             _hoverTrackingArea;
    // The gesture's state, valid while _didClickInside: dragSeeks is stashed
    // at mouse-down so a push cannot change it mid-drag.
    BOOL                        _gestureSeeks;
    // dragsWindow, stashed at every mouse-down for the same reason.
    BOOL                        _gestureDragsWindow;
    NSPoint                     _mouseDownPoint;
    NSPoint                     _windowOriginAtMouseDown;
    BOOL                        _isDragSeeking;
    // Keep the renderer's tree below the view's playhead and loading overlays.
    CALayer*                    _rendererHost;
    // The theme's playhead line; hidden until a theme asks for it.
    CALayer*                    _playheadLine;
}

- (instancetype)initWithFrame:(NSRect)frameRect {
    self = [super initWithFrame:frameRect];
    if (self) {
        [self setup];
    }
    return self;
}

- (instancetype)initWithCoder:(NSCoder *)coder {
    self = [super initWithCoder:coder];
    if (self) {
        [self setup];
    }
    return self;
}

- (void)setup  {

    // Layer before wantsLayer, or the view ends up layer-backed rather than
    // layer-hosting.
    self.layer = [[CALayer alloc] init];
    self.wantsLayer = YES;

    _rendererHost = [CALayer layer];
    _rendererHost.anchorPoint = CGPointZero;
    _rendererHost.frame = self.bounds;
    [self.layer addSublayer:_rendererHost];

    _playheadLine = [CALayer layer];
    _playheadLine.hidden = YES;
    [self.layer addSublayer:_playheadLine];

    _progress = 0;
    _progressTracker = 0;
    _didClickInside = NO;
    // The renderer's own defaults, for a view nothing pushes.
    _barDensity = 1;
    _barWidthScale = 1;
    _centered = YES;
    _dragsWindow = YES;
    _seekable = YES;
}

- (void)setWaveformStyle:(NSString*)identifier {
    NSString *style = [WaveformRendererRegistry resolveStyleIdentifier:identifier];
    if (!_currentWaveformRenderer || ![_styleIdentifier isEqualToString:style]) {
        _styleIdentifier = style;
        _currentWaveformRenderer = [WaveformRendererRegistry rendererForResolvedIdentifier:style
                layer:_rendererHost bounds:self.bounds isDark:self.isDark];
        if (@available(macOS 14.0, *)) {
            _currentWaveformRenderer.morphClock = [[WaveformDisplayLinkClock alloc] initWithView:self];
        }
        [self visibilityDidChange];
        [self applyPictureColorSpace];
        [self applyResolvedTheme];
    }
    _currentWaveformRenderer.barDensity = _barDensity;
    _currentWaveformRenderer.barWidthScale = _barWidthScale;
    _currentWaveformRenderer.centered = _centered;
    _currentWaveformRenderer.normalizesLevels = _normalizesLevels;
    _currentWaveformRenderer.gainDB = _gainDB;
    [self drawWaveform];
    [self updateRendererProgress];
}

// The one resolution site on this view: the provider's answer for the
// appearance and artworkThemeColor into the renderer's palette.
- (void)applyResolvedTheme {
    if (!_currentWaveformRenderer) {
        return;
    }
    BOOL isDark = self.isDark;
    WaveformTheme *theme = _themeProvider ? _themeProvider(isDark, self.artworkThemeColor)
            : [WaveformTheme themeForIdentifier:SETTINGS_VALUE_WAVEFORM_THEME_MONO isDark:isDark
                                   artworkColor:nil customPlayed:nil customUnplayed:nil];
    _currentWaveformRenderer.theme = theme;
    [_currentWaveformRenderer updateColors:isDark];
    [self.delegate waveformViewDidResolveTheme:self];
}

- (void)refreshThemeColors {
    if (!_currentWaveformRenderer) {
        return;
    }
    [self applyResolvedTheme];
    // Spectrum's coloring is part of the target. updateColors: only marks it
    // stale, and only a draw refills it.
    [self drawWaveform];
    // updateColors: left the -1 boundary sentinel; this repaints everything.
    [self updateRendererProgress];
}

- (void)drawWaveform {
    VibeSignpostBegin(waveform_update);
    [_currentWaveformRenderer updateWaveform:self.bounds progress:[self playedProgress]
                                    waveform:self.waveform.waveform];
    [self layoutPlayheadLine];
    VibeSignpostEnd(waveform_update);
}

- (void)updateRendererProgress {
    VibeSignpostBegin(waveform_progress);
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    [_currentWaveformRenderer updateProgress:[self playedProgress] waveform:self.waveform.waveform];
    [CATransaction commit];
    [self layoutPlayheadLine];
    VibeSignpostEnd(waveform_progress);
}

// Under a playhead line the renderer draws the whole waveform as played, and
// the line alone carries the position.
- (CGFloat)playedProgress {
    return _currentWaveformRenderer.theme.playheadColor ? 1 : _progress;
}

// Hidden with nothing loaded, as hover and seek are.
- (void)layoutPlayheadLine {
    VibeColor *color = _waveform ? _currentWaveformRenderer.theme.playheadColor : nil;
    if (!color && _playheadLine.hidden) {
        return;
    }
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    _playheadLine.hidden = !color;
    if (color) {
        CGRect bounds = self.bounds;
        _playheadLine.backgroundColor = color.CGColor;
        _playheadLine.frame = VibePlayheadLineRect(bounds.size.width * _progress,
                [_currentWaveformRenderer seekHitBandForBounds:bounds], bounds.size.width,
                VibeBackingScaleOrDefault(self.window.backingScaleFactor));
    }
    [CATransaction commit];
}

- (void)mouseDown:(NSEvent *)event {
    _didClickInside = NO;
    _isDragSeeking = NO;
    _gestureDragsWindow = _dragsWindow;
    if (!_waveform || !_currentWaveformRenderer || self.bounds.size.width <= 0 || !_seekable) {
        // Nothing to scrub (empty, loading, parked, or not seekable): the
        // surface drags the window.
        [self dragWindowWithEvent:event];
        return;
    }
    NSPoint e = [event locationInWindow];
    NSPoint mouseLoc = [self convertPoint:e fromView:nil];
    if ([self mouse:mouseLoc inRect:self.bounds]) {
        NSRect band = [_currentWaveformRenderer seekHitBandForBounds:self.bounds];
        if (mouseLoc.y >= NSMinY(band) && mouseLoc.y <= NSMaxY(band)) {
            _didClickInside = YES;
            _gestureSeeks = _dragSeeks;
            _mouseDownPoint = mouseLoc;
            _windowOriginAtMouseDown = self.window.frame.origin;
            return;
        }
    }
    // Outside the seek band the drag is the window's in every mode.
    [self dragWindowWithEvent:event];
}

// Past the hysteresis a seeking drag tracks the cursor with the hover
// highlight and seeks once on release; otherwise the gesture goes to the
// window.
- (void)mouseDragged:(NSEvent *)event {
    if (!_didClickInside) {
        return;
    }
    NSPoint p = [self convertPoint:event.locationInWindow fromView:nil];
    if (!_isDragSeeking &&
        hypot(p.x - _mouseDownPoint.x, p.y - _mouseDownPoint.y) <= kWaveformDragHysteresis) {
        return;
    }
    if (!_gestureSeeks) {
        // Disarmed first: a mouseUp that still arrives must not seek.
        _didClickInside = NO;
        [self dragWindowWithEvent:event];
        return;
    }
    // Once past the hysteresis the drag tracks even outside the band or the
    // view; the clamp decides the column, like every system slider.
    _isDragSeeking = YES;
    CGFloat x = [self clampedSeekX:p.x];
    [_currentWaveformRenderer setHoverHighlightX:x];
    [self reportScrubProgress:x / self.bounds.size.width];
}

- (void)reportScrubProgress:(CGFloat)progress {
    id<WaveformViewDelegate> delegate = self.delegate;
    if ([delegate respondsToSelector:@selector(waveformView:didScrubToProgress:)]) {
        [delegate waveformView:self didScrubToProgress:progress];
    }
}

- (void)mouseUp:(NSEvent *)event {
    BOOL wasDragSeeking = _isDragSeeking;
    _isDragSeeking = NO;
    if (!_didClickInside) {
        return;
    }
    _didClickInside = NO;
    if (!_waveform || !_currentWaveformRenderer || self.bounds.size.width <= 0) {
        if (wasDragSeeking) {
            [self reportScrubProgress:-1];
        }
        return;
    }
    NSPoint e = [event locationInWindow];
    NSPoint mouseLoc = [self convertPoint:e fromView:nil];
    if (wasDragSeeking) {
        // May legitimately end outside the view: no containment test.
        [self.delegate waveformView:self
                            didSeek:(float) ([self clampedSeekX:mouseLoc.x] / self.bounds.size.width)];
        [self reportScrubProgress:-1];
        if (!NSPointInRect(mouseLoc, self.bounds)) {
            [self hideHoverIndicator];
        }
        return;
    }
    if (!_gestureSeeks) {
        // A moved mouse never seeks. The window-origin check catches a drag
        // that moved the window with the cursor, where the local point barely
        // moves.
        NSPoint origin = self.window.frame.origin;
        if (hypot(origin.x - _windowOriginAtMouseDown.x,
                  origin.y - _windowOriginAtMouseDown.y) > kWaveformDragHysteresis ||
            hypot(mouseLoc.x - _mouseDownPoint.x,
                  mouseLoc.y - _mouseDownPoint.y) > kWaveformDragHysteresis) {
            return;
        }
    }
    if ([self mouse:mouseLoc inRect:[self bounds]]) {
        CGFloat x = mouseLoc.x - self.bounds.origin.x;
        float p = (float) (x / self.bounds.size.width);
        [self.delegate waveformView:self didSeek:p];
    }
}

// The gesture goes to the window, unless the app turned that off. Then it
// does nothing: the press is already disarmed, so its mouse-up cannot seek.
- (void)dragWindowWithEvent:(NSEvent *)event {
    if (_gestureDragsWindow) {
        [self.window performWindowDragWithEvent:event];
    }
}

- (CGFloat)clampedSeekX:(CGFloat)x {
    return MAX((CGFloat) 0, MIN(x, self.bounds.size.width));
}

- (BOOL)isOpaque {
    return NO;
}

// TRAP: a constant NO. AppKit caches this answer in the window's movable
// region when the view joins the window, so one derived from the drag setting
// or the loaded state goes stale — seek mode then scrubbed while the window
// moved. Moving the window is per gesture, via performWindowDragWithEvent:.
- (BOOL)mouseDownCanMoveWindow {
    return NO;
}

#pragma mark - Hover scrubbing affordance

- (void)updateTrackingAreas {
    [super updateTrackingAreas];
    if (_hoverTrackingArea) {
        [self removeTrackingArea:_hoverTrackingArea];
    }
    // ActiveAlways, so the hover shows in an inactive window too.
    _hoverTrackingArea = [[NSTrackingArea alloc]
            initWithRect:NSZeroRect
                 options:NSTrackingActiveAlways | NSTrackingInVisibleRect |
                         NSTrackingMouseEnteredAndExited | NSTrackingMouseMoved
                   owner:self userInfo:nil];
    [self addTrackingArea:_hoverTrackingArea];
}

- (void)mouseEntered:(NSEvent *)event {
    [self updateHoverForEvent:event];
}

- (void)mouseMoved:(NSEvent *)event {
    [self updateHoverForEvent:event];
}

- (void)mouseExited:(NSEvent *)event {
    [self hideHoverIndicator];
}

- (void)updateHoverForEvent:(NSEvent *)event {
    NSPoint p = [self convertPoint:event.locationInWindow fromView:nil];
    if (!_waveform || !_seekable || !NSPointInRect(p, self.bounds)) {
        [self hideHoverIndicator];
        return;
    }
    [_currentWaveformRenderer setHoverHighlightX:p.x];
}

- (void)hideHoverIndicator {
    [_currentWaveformRenderer setHoverHighlightX:-1];
}

- (void)setProgress:(CGFloat)progress {
    // Stored unconditionally; only the repaint is gated, per device pixel. A
    // track-proportional step would stall the boundary for seconds on an
    // hour-long mix and swallow small seeks.
    _progress = progress;
    NSUInteger steps = MAX((NSUInteger)1, (NSUInteger)self.devicePixelWidth);
    NSUInteger p = static_cast<NSUInteger>(progress * steps);
    if (_progressTracker != p) {
        _progressTracker = p;
        [self updateRendererProgress];
    }
}

- (CGFloat)progress {
    return _progress;
}

- (CGFloat)devicePixelWidth {
    return self.bounds.size.width * VibeBackingScaleOrDefault(self.window.backingScaleFactor);
}

- (double)convertSweepFraction {
    return _convertSweepFraction;
}

// Only the span newly crossed is dipped: bars behind the front are already
// easing home.
- (void)setConvertSweepFraction:(double)fraction {
    if (fraction <= _convertSweepFraction) {
        _convertSweepFraction = MAX(0.0, fraction);
        return;
    }
    if (_waveform && _currentWaveformRenderer) {
        [_currentWaveformRenderer dipBarsFromFraction:_convertSweepFraction toFraction:fraction];
    }
    _convertSweepFraction = fraction;
}

// A press or a drag in flight ends with no seek, and a drag says so.
- (void)cancelGesture {
    [self hideHoverIndicator];
    BOOL wasDragSeeking = _isDragSeeking;
    _didClickInside = NO;
    _isDragSeeking = NO;
    if (wasDragSeeking) {
        [self reportScrubProgress:-1];
    }
}

- (void)setSeekable:(BOOL)seekable {
    _seekable = seekable;
    if (!seekable) {
        [self cancelGesture];
    }
}

// Every presentation reset's shared teardown, so the three cannot drift.
// Callers hide their overlays and redraw themselves.
- (void)resetWaveformContentState {
    [self cancelGesture];
    _convertSweepFraction = 0;
    _waveform = nil;
    self.progress = 0;
}

- (void)prepareForWaveformLoad {
    [self hideLoadingIndicator];
    [self hideEmptyPlaceholder];
    [self resetWaveformContentState];
    [self drawWaveform];
}

// TRAP: feed every delivery directly into the running morph. Holding the
// first leaves an empty strip after a skip; settling partials breaks the ease.
// A window no one can see settles each one at once, since every eased frame
// is a full raster on main.
- (void)showWaveform:(CodableAudioWaveform *)waveform {
    _waveform = waveform;
    [self drawWaveform];
    if (!self.showsFrames) {
        [_currentWaveformRenderer settleMorphImmediately];
    }
}

- (void)setFrameSize:(NSSize)newSize {
    BOOL sizeChanged = !NSEqualSizes(newSize, self.frame.size);
    [super setFrameSize:newSize];
    if (!sizeChanged) {
        return;
    }
    // Before the redraw, which the renderer lays out from the host.
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    _rendererHost.frame = self.bounds;
    [CATransaction commit];
    if (_currentWaveformRenderer) {
        // Even with no waveform: a collapse morph in flight would otherwise
        // keep rebuilding at the old size.
        [self drawWaveform];
    }
    if (_loadingIndicator) {
        [self layoutLoadingLayer];
    }
    if (_placeholderLayer) {
        [self layoutPlaceholderLayer];
    }
}

#pragma mark - Visibility

- (BOOL)showsFrames {
    NSWindow *window = self.window;
    return window && (window.occlusionState & NSWindowOcclusionStateVisible) && !self.isHiddenOrHasHiddenAncestor;
}

- (void)viewWillMoveToWindow:(NSWindow *)newWindow {
    [super viewWillMoveToWindow:newWindow];
    if (self.window) {
        [NSNotificationCenter.defaultCenter removeObserver:self name:NSWindowDidChangeOcclusionStateNotification
                                                    object:self.window];
    }
}

- (void)viewDidMoveToWindow {
    [super viewDidMoveToWindow];
    if (self.window) {
        [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(windowOcclusionDidChange:)
                                                   name:NSWindowDidChangeOcclusionStateNotification
                                                 object:self.window];
    }
    [self visibilityDidChange];
}

- (void)windowOcclusionDidChange:(NSNotification *)notification {
    [self visibilityDidChange];
}

- (void)viewDidHide {
    [super viewDidHide];
    [self visibilityDidChange];
}

- (void)viewDidUnhide {
    [super viewDidUnhide];
    [self visibilityDidChange];
}

// Pictures draw off main only while someone sees them. Unseen, the display
// link stops, so the ease lands at once, in one picture drawn on main.
- (void)visibilityDidChange {
    BOOL shows = self.showsFrames;
    _currentWaveformRenderer.rastersOffMain = shows;
    if (!shows) {
        [_currentWaveformRenderer settleMorphImmediately];
    }
}

// Layer-hosted, so AppKit does not manage contentsScale for us.
- (void)viewDidChangeBackingProperties {
    [super viewDidChangeBackingProperties];
    CGFloat scale = VibeBackingScaleOrDefault(self.window.backingScaleFactor);
    VibeApplyContentsScale(self.layer, scale);
    [_loadingIndicator updateContentsScale:scale];
    [self applyPictureColorSpace];
    // Settled geometry is snapped to the old pixel grid and the same-size draw
    // skips the rebuild. After the re-stamp above, which the rebuild reads.
    [_currentWaveformRenderer backingScaleDidChange];
    [self layoutPlayheadLine];
}

// The window's space, which a picture is painted in. A space that is not RGB
// leaves sRGB: a picture's pixels are RGB.
- (void)applyPictureColorSpace {
    CGColorSpaceRef space = self.window.colorSpace.CGColorSpace;
    _currentWaveformRenderer.pictureColorSpace =
            space && CGColorSpaceGetModel(space) == kCGColorSpaceModelRGB ? space : NULL;
}

- (void)viewDidChangeEffectiveAppearance {
    [super viewDidChangeEffectiveAppearance];
    if (_currentWaveformRenderer) {
        BOOL isDark = self.isDark;
        if (_currentWaveformRenderer.isDark != isDark) {
            // Re-resolved, not just recolored: the mono base and the album-art
            // clamp both depend on isDark.
            [self applyResolvedTheme];
            [self updateRendererProgress];
        }
    }
    if (_placeholderLayer) {
        [self updatePlaceholderColor];
    }
    [self updateLoadingColors];
}

#pragma mark - Accessibility

// A slider over the track: the only pointer seek. The app labels it.

- (BOOL)isAccessibilityElement {
    return YES;
}

- (NSAccessibilityRole)accessibilityRole {
    return NSAccessibilitySliderRole;
}

- (id)accessibilityValue {
    if (_accessibilityValueProvider) {
        return _accessibilityValueProvider(MAX(0.0, MIN(1.0, isfinite(_progress) ? _progress : 0))) ?: @"";
    }
    return VibeWaveformAccessibilityValue(_progress);
}

- (BOOL)accessibilityPerformIncrement {
    return [self seekAccessibilityByDelta:kWaveformAccessibilityStep];
}

- (BOOL)accessibilityPerformDecrement {
    return [self seekAccessibilityByDelta:-kWaveformAccessibilityStep];
}

// The position comes back through setProgress:, as for a click. Writing
// _progress here would show a playhead that has not moved and fight the tick.
- (BOOL)seekAccessibilityByDelta:(CGFloat)delta {
    if (!_waveform || !_currentWaveformRenderer || !_seekable) {
        return NO;
    }
    CGFloat target = MAX(0.0, MIN(1.0, _progress + delta));
    if (target == _progress) {
        return NO;
    }
    [self.delegate waveformView:self didSeek:(float)target];
    return YES;
}

#pragma mark - Keyboard

// Only for an app that asks, while keyboard navigation is on, as a slider
// takes focus, and only with something to seek.
- (BOOL)acceptsFirstResponder {
    return _takesKeyboardFocus && _seekable && _waveform && NSApp.isFullKeyboardAccessEnabled;
}

- (BOOL)canBecomeKeyView {
    return self.acceptsFirstResponder;
}

// The arrows step as VoiceOver does. Every other key goes up the chain.
- (void)keyDown:(NSEvent *)event {
    NSString *characters = event.charactersIgnoringModifiers;
    unichar key = characters.length ? [characters characterAtIndex:0] : 0;
    NSEventModifierFlags flags = event.modifierFlags & (NSEventModifierFlagCommand | NSEventModifierFlagOption |
                                                        NSEventModifierFlagControl | NSEventModifierFlagShift);
    if (_takesKeyboardFocus && !flags && (key == NSRightArrowFunctionKey || key == NSLeftArrowFunctionKey)) {
        [self seekAccessibilityByDelta:key == NSRightArrowFunctionKey ? kWaveformAccessibilityStep
                                                                      : -kWaveformAccessibilityStep];
        return;
    }
    [super keyDown:event];
}

- (NSRect)focusRingMaskBounds {
    return self.bounds;
}

- (void)drawFocusRingMask {
    NSRectFill(self.bounds);
}

#if DEBUG
- (BOOL)debugWaveformEasing {
    return _currentWaveformRenderer &&
           (!_currentWaveformRenderer.isSettled || _currentWaveformRenderer.hasPendingPicture);
}
#endif

@end
