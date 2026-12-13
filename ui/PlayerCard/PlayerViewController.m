//
//  PlayerViewController.m
//  vibe-libs
//
//  The chrome, the update funnel and the playback events. The
//  categories share PlayerViewControllerInternal.h.
//

#import "PlayerViewControllerInternal.h"
#import "PlayerViewController+Delivery.h"
#import "PlayerViewController+Pager.h"

#import "AudioWaveformCache.h"
#import "FXPadView.h"
#import "PageWaveformCoordinator.h"
#import "TrackPageCell.h"
#import "VibeWeakProxy.h"
#import "WaveformScrubberView.h"

// Bounded because AVKit's end edge is not guaranteed.
static const NSTimeInterval kRoutePickerHoldSeconds = 10;

// No provider before a host is installed.
static BOOL WaveformBandsWanted(AudioWaveformCache *cache) {
    return cache.analysisProvider && cache.analysisProvider().bands;
}

// TRAP: requiring the scrubber's pan to fail is not enough. At a content edge,
// UIKit's nested-scroll arbitration never begins the scrubber's pan, so the
// requirement is met and the pager takes the drag, turning the page. Declining
// by hit-test keeps it with the scrubber; an override, since a scroll view owns
// its pan's delegate.
@interface TrackPagerView : UICollectionView
@end

@implementation TrackPagerView
- (BOOL)gestureRecognizerShouldBegin:(UIGestureRecognizer *)recognizer {
    if (recognizer == self.panGestureRecognizer) {
        UIView *hit = [self hitTest:[recognizer locationInView:self] withEvent:nil];
        for (UIView *view = hit; view && view != self; view = view.superview) {
            // The card's slider drags along the pager's axis, so it keeps
            // its touch, unless the model turned scrubbing off.
            if ([view isKindOfClass:[VibeTrackPageSlider class]]) {
                if (((UISlider *)view).enabled) {
                    return NO;
                }
                break;
            }
            if ([view isKindOfClass:[WaveformScrubberView class]]) {
                // An unloaded scrubber hands the gesture to the pager, or the
                // empty strip is a swipe dead zone.
                // So does one whose scrub the model turned off.
                if (((WaveformScrubberView *)view).isScrubbingEnabled) {
                    return NO;
                }
                break;
            }
        }
    }
    return [super gestureRecognizerShouldBegin:recognizer];
}
@end

@implementation PlayerViewController {
    // The model's 3 Hz tick is too coarse for a moving waveform.
    CADisplayLink           *_scrollLink;
    // The position the waveform last showed and the frame it showed it for;
    // -1 until a frame shows one (VibePlayheadShownPosition).
    NSTimeInterval           _shownPosition;
    CFTimeInterval           _shownFrameTime;
    // The waveform provider's bands answer as of the last settings change, so
    // only the change into a style reading them asks for the pages again.
    BOOL                     _waveformBandsWanted;

    UIView                  *_grabberView;
    UIButton                *_grabberTarget;
    UIPanGestureRecognizer  *_minimizePan;
}

#pragma mark - Lifecycle

- (instancetype)initWithPlayback:(id<VibePlayerCardPlayback>)playback {
    self = [super initWithNibName:nil bundle:nil];
    if (self) {
        _playback = playback;
        _playlist = playback.playlist;
    }
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    if (!VibePlayerCardUsesNeutralCanvas()) {
        self.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    }
    self.view.backgroundColor = [UIColor systemBackgroundColor];
    // Before buildUI, so the first cell to display already has it.
    [self restoreWaveformZoom];
    [self buildUI];

    _waveformCache = [[AudioWaveformCache alloc] init];
    [VibePlayerCardInstalledHost() playerCardConfigureWaveformCache:_waveformCache];
    _waveformBandsWanted = WaveformBandsWanted(_waveformCache);
    _waveformCoordinator = [[PageWaveformCoordinator alloc] initWithCache:_waveformCache delegate:self];
    _artHeldPages = [NSMutableIndexSet indexSet];
    _pagerHoldViews = [NSHashTable weakObjectsHashTable];

    _scrollLink = [CADisplayLink displayLinkWithTarget:[VibeWeakProxy proxyWithTarget:self]
                                              selector:@selector(scrollTick:)];
    // ~1pt/frame of motion gains nothing at 120 Hz.
    _scrollLink.preferredFrameRateRange = CAFrameRateRangeMake(30, 60, 60);
    _scrollLink.paused = YES;
    [_scrollLink addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];

    [_playback addObserver:self];
}

// All settings at once, visible pages only: a pooled cell is configured from
// scratch on its way back.
- (void)reloadSettings {
    // The pages in hand were likely decoded without the bands: forgotten,
    // each is asked for again as it comes up.
    BOOL bandsWanted = WaveformBandsWanted(_waveformCache);
    BOOL bandsChanged = bandsWanted && !_waveformBandsWanted;
    _waveformBandsWanted = bandsWanted;
    if (bandsChanged) {
        [_waveformCoordinator reset];
    }
    // What the pages showed, read before the configure below changes it.
    // With no page in hand there is nothing to switch.
    TrackPageCell *shownPage = _boundPage ?: (TrackPageCell *)_pagesView.visibleCells.firstObject;
    BOOL wasStandard = shownPage.standardScrubberShown;
    BOOL standard = [self usesStandardScrubber];
    if (standard && !wasStandard) {
        // Nothing draws a waveform now, so nothing loads one.
        [_waveformCoordinator cancelLoads];
    }
    for (TrackPageCell *cell in _pagesView.visibleCells) {
        NSIndexPath *path = [_pagesView indexPathForCell:cell];
        if (path) {
            [self configurePage:cell atIndex:(NSUInteger)path.item];
        }
        [self applyWaveformSettingsToCell:cell];
        // TRAP: a page dequeued under the slider was cleared and never
        // hydrated, and a complete page delivers nothing on request. So each
        // visible page draws what the coordinator holds.
        if (path && wasStandard && !standard) {
            [self hydrateWaveformInCell:cell atIndex:(NSUInteger)path.item];
        }
    }
    if (standard != wasStandard) {
        [self applyPlaybackLoadingToVisiblePages];
        [self updateScrollLinkState];
    }
    // A page the coordinator holds complete starts no load.
    if (!standard && (bandsChanged || wasStandard)) {
        [self requestCurrentWaveform];
        [self fetchNeighborWaveforms];
    }
    [self repaintTimesOnVisiblePages];
}

- (void)dealloc {
    [_scrollLink invalidate];
}

#pragma mark - The host

static id<VibePlayerCardHost> sHost;

void VibePlayerCardInstallHost(id<VibePlayerCardHost> host) {
    sHost = host;
}

id<VibePlayerCardHost> VibePlayerCardInstalledHost(void) {
    return sHost;
}

BOOL VibePlayerCardUsesNeutralCanvas(void) {
    return [sHost respondsToSelector:@selector(playerCardUsesNeutralCanvas)] && sHost.playerCardUsesNeutralCanvas;
}

NSString *VibePlayerCardLabelText(VibePlayerCardLabel label) {
    return [sHost playerCardLabel:label] ?: @"";
}

#pragma mark - The right time label's mode

NSString *VibeRightTimeText(NSTimeInterval position, NSTimeInterval duration) {
    id<VibePlayerCardHost> host = VibePlayerCardInstalledHost();
    if (!host.playerCardShowsRemainingTime) {
        return [host playerCardDuration:duration];
    }
    // Arithmetic notation, not prose, so not localized.
    return [@"-" stringByAppendingString:
            [host playerCardDuration:MAX(0, duration - position)]];
}

#pragma mark - UI construction

- (void)buildUI {
    UIView *root = self.view;

    _pagesLayout = [[UICollectionViewFlowLayout alloc] init];
    _pagesLayout.scrollDirection = UICollectionViewScrollDirectionHorizontal;
    _pagesLayout.minimumLineSpacing = 0;
    _pagesLayout.minimumInteritemSpacing = 0;
    if (root.bounds.size.width > 0 && root.bounds.size.height > 0) {
        _pagesLayout.itemSize = root.bounds.size;
    }
    _pagesView = [[TrackPagerView alloc] initWithFrame:CGRectZero
                                    collectionViewLayout:_pagesLayout];
    _pagesView.pagingEnabled = YES;
    _pagesView.showsHorizontalScrollIndicator = NO;
    _pagesView.allowsSelection = NO;
    // Two fingers are a waveform zoom, never a page swipe.
    _pagesView.panGestureRecognizer.maximumNumberOfTouches = 1;
    // alwaysBounce keeps the edge pull alive on a one-track playlist.
    _pagesView.bounces = YES;
    _pagesView.alwaysBounceHorizontal = YES;
    _pagesView.backgroundColor = [UIColor clearColor];
    // What an edge pull and the empty state reveal.
    UIImageView *backdrop = [[UIImageView alloc]
            initWithImage:VibePlayerCardInstalledHost().playerCardPlaceholderArt];
    backdrop.contentMode = UIViewContentModeScaleAspectFill;
    backdrop.clipsToBounds = YES;
    if (!VibePlayerCardUsesNeutralCanvas()) _pagesView.backgroundView = backdrop;
    // Pages must be exactly screen-sized for the paging math.
    _pagesView.contentInsetAdjustmentBehavior = UIScrollViewContentInsetAdjustmentNever;
    // A restored queue can lay out hidden pages, including their AirPlay
    // pickers, before the user first opens the card.
    if (self.isPresented) {
        _pagesView.dataSource = self;
    }
    _pagesView.delegate = self;
    [_pagesView registerClass:TrackPageCell.class
        forCellWithReuseIdentifier:TrackPageCell.reuseIdentifier];
    _pagesView.translatesAutoresizingMaskIntoConstraints = NO;
    [root addSubview:_pagesView];

    _grabberView = [[UIView alloc] init];
    _grabberView.backgroundColor = [(VibePlayerCardUsesNeutralCanvas() ? UIColor.labelColor : UIColor.whiteColor) colorWithAlphaComponent:0.35];
    _grabberView.layer.cornerRadius = 2.5;
    _grabberView.translatesAutoresizingMaskIntoConstraints = NO;
    [root addSubview:_grabberView];

    // The bar itself is five points tall.
    UIButton *grabberTarget = [UIButton buttonWithType:UIButtonTypeCustom];
    grabberTarget.backgroundColor = UIColor.clearColor;
    grabberTarget.accessibilityLabel = VibePlayerCardLabelText(VibePlayerCardLabelMinimize);
    [grabberTarget addTarget:self action:@selector(minimizeTapped)
            forControlEvents:UIControlEventTouchUpInside];
    grabberTarget.translatesAutoresizingMaskIntoConstraints = NO;
    [root addSubview:grabberTarget];
    _grabberTarget = grabberTarget;

    // A paging scroll view's pan begins on movement in ANY direction, so the
    // pager waits for this one, which fails itself on the first horizontal
    // move (gestureRecognizerShouldBegin:).
    _minimizePan = [[UIPanGestureRecognizer alloc] initWithTarget:self
                                                           action:@selector(minimizePanned:)];
    _minimizePan.delegate = self;
    [root addGestureRecognizer:_minimizePan];
    [_pagesView.panGestureRecognizer requireGestureRecognizerToFail:_minimizePan];

    UILayoutGuide *safe = root.safeAreaLayoutGuide;

    [NSLayoutConstraint activateConstraints:@[
        [_pagesView.topAnchor constraintEqualToAnchor:root.topAnchor],
        [_pagesView.bottomAnchor constraintEqualToAnchor:root.bottomAnchor],
        [_pagesView.leadingAnchor constraintEqualToAnchor:root.leadingAnchor],
        [_pagesView.trailingAnchor constraintEqualToAnchor:root.trailingAnchor],

        [_grabberView.centerXAnchor constraintEqualToAnchor:root.centerXAnchor],
        [_grabberView.topAnchor constraintEqualToAnchor:safe.topAnchor constant:6],
        [_grabberView.widthAnchor constraintEqualToConstant:46],
        [_grabberView.heightAnchor constraintEqualToConstant:5],

        [_grabberTarget.centerXAnchor constraintEqualToAnchor:_grabberView.centerXAnchor],
        [_grabberTarget.centerYAnchor constraintEqualToAnchor:_grabberView.centerYAnchor],
        [_grabberTarget.widthAnchor constraintEqualToConstant:120],
        [_grabberTarget.heightAnchor constraintEqualToConstant:44],
    ]];
}

+ (void)renderRestingTimesForTrack:(id<VibePlayerCardItem>)track
                           elapsed:(UILabel *)elapsed
                         remaining:(TrackPageTimeControl *)remaining {
    BOOL known = track.duration > 0;
    elapsed.text = known
            ? [VibePlayerCardInstalledHost() playerCardDuration:0]
            : VibePlayerCardLabelText(VibePlayerCardLabelTimeUnknown);
    // Through the one rule, or a resting page would show a bare total beside
    // a playing one's minus-prefixed remaining.
    remaining.text = known ? VibeRightTimeText(0, track.duration)
                          : VibePlayerCardLabelText(VibePlayerCardLabelTimeUnknown);
}

- (void)renderRestingTimesForTrack:(id<VibePlayerCardItem>)track {
    [PlayerViewController renderRestingTimesForTrack:track
                                              elapsed:_elapsedLabel
                                            remaining:_remainingTimeControl];
}

#pragma mark - Gestures

// Downward and more vertical than horizontal; failing hands the pager the
// touch. TRAP: the test is on TRANSLATION, not velocity, which reads zero
// whenever the finger pauses — including when a slow drag crosses the slop,
// exactly when this is asked.
- (BOOL)gestureRecognizerShouldBegin:(UIGestureRecognizer *)recognizer {
    if (recognizer != _minimizePan) {
        return YES;
    }
    CGPoint translation = [_minimizePan translationInView:self.view];
    return translation.y > 0 && fabs(translation.y) > fabs(translation.x);
}

- (void)minimizePanned:(UIPanGestureRecognizer *)recognizer {
    CGFloat translation = MAX(0, [recognizer translationInView:self.view].y);
    [self.delegate playerViewController:self
                  didPanWithTranslation:translation
                               velocity:[recognizer velocityInView:self.view].y
                                  state:recognizer.state];
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer
       shouldReceiveTouch:(UITouch *)touch {
    // The minimize pan's. By class, not frame: every page carries its own
    // waveform. What hit-tests in the route view is AVKit's, so it is
    // declined by our own class.
    for (UIView *view = touch.view; view && view != self.view; view = view.superview) {
        if (view == _grabberTarget) {
            return gestureRecognizer == _minimizePan;
        }
        if ([view isKindOfClass:[UIControl class]]
                || [view isKindOfClass:[OutputRouteView class]]
                || [view isKindOfClass:[FXPadView class]]
                || [view isKindOfClass:[WaveformScrubberView class]]) {
            return NO;
        }
    }
    return YES;
}

#pragma mark - FXPadViewDelegate

// Every position goes to the model's one funnel, and the pager is held for
// the length of the hold exactly as it is for a scrub: the pad owns the
// touch, but UIKit would still chain an overscroll into the pager. The hold
// moves only on the edges; the frames between are positions alone.
- (void)fxPadView:(FXPadView *)view didChangePosition:(CGPoint)position engaged:(BOOL)engaged {
    [_playback setFXPadPosition:position engaged:engaged];
    if (engaged != [_pagerHoldViews containsObject:view]) {
        [self setPagerHeld:engaged byView:view];
    }
}

#pragma mark - OutputRouteViewDelegate

- (void)outputRouteView:(OutputRouteView *)view isPresentingRoutes:(BOOL)presenting {
    if (presenting == _routePickerPresenting) {
        return;
    }
    _routePickerPresenting = presenting;
    uint64_t generation = ++_routePickerHoldGeneration;
    [self updateScrollLinkState];
    if (presenting) {
        // AVKit's release may never come (see the flag). Overshooting a
        // sheet still up only animates a hidden waveform.
        __weak PlayerViewController *weakSelf = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                     (int64_t)(kRoutePickerHoldSeconds * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            PlayerViewController *strongSelf = weakSelf;
            if (!strongSelf || generation != strongSelf->_routePickerHoldGeneration) {
                return;
            }
            strongSelf->_routePickerPresenting = NO;
            [strongSelf updateScrollLinkState];
        });
        return;
    }
    // A destination picked against an inactive session posts no route
    // notification.
    [self updateOutputRoute];
}

#pragma mark - Presentation

- (void)setPresented:(BOOL)presented {
    if (_presented == presented) {
        return;
    }
    _presented = presented;
    [self updateScrollLinkState];
    if (presented) {
        if (!_pagesView.dataSource) {
            _pagesView.dataSource = self;
            [_pagesView reloadData];
        }
        // Minimized, the card took no ticks.
        [self updateOutputRoute];
        [self updatePlaybackUI];
        [self renderHeaderForTrack:_playlist.currentTrack];
        [self scrollToCurrentPageAnimated:NO];
    }
}

- (void)setSceneActive:(BOOL)sceneActive {
    if (_sceneActive == sceneActive) {
        return;
    }
    _sceneActive = sceneActive;
    if (sceneActive) {
        // Settles a picker AVKit tore down silently, ahead of the deadline.
        _routePickerPresenting = NO;
        _routePickerHoldGeneration++;
    }
    [self updateScrollLinkState];
    if (sceneActive) {
        [self updateOutputRoute];
        [self updatePlaybackUI];
    }
}

- (BOOL)isSceneActive {
    return _sceneActive;
}

#pragma mark - Header rendering

- (void)renderHeaderForTrack:(id<VibePlayerCardItem>)track {
    // Here, not the currentIndex observer, so a park on the index already
    // current still moves the window.
    [self refreshArtWindow];
    [self refreshPageAtIndex:_playlist.currentIndex];
    TrackPageCell *cell = [self cellAtIndex:_playlist.currentIndex];
    if (cell) {
        [self bindChromeToCell:cell];
    }
    else {
        // A far jump: no live cell yet. Drop the bindings, or the incoming
        // track's state writes into the outgoing cell mid-scroll;
        // willDisplayCell rebinds.
        [_boundPage setScrubbingAvailable:YES];
        _boundPage = nil;
        _waveformView = nil;
        _elapsedLabel = nil;
        _remainingTimeControl = nil;
        _transportView = nil;
        _routeView = nil;
        _fxPadView = nil;
        _actionBar = nil;
    }
}

- (void)updatePlayButton {
    [_boundPage setGlyphPlaying:_playback.isPlaying];
    [self updateChrome];
}

- (CGFloat)chromeAlpha {
    return _playback.screenState == VibePlayerScreenStateEmpty ? 0 : 1;
}

- (void)updateChrome {
    CGFloat rowAlpha = [self chromeAlpha];
    if (!_boundPage || _boundPage.chromeAlpha == rowAlpha) {
        return;
    }
    [UIView animateWithDuration:0.3 animations:^{
        self->_boundPage.chromeAlpha = rowAlpha;
    }];
}

// Every visible page, or a neighbor keeps the old route until recycled.
- (void)updateOutputRoute {
    VibeOutputRouteKind kind = _playback.outputRouteKind;
    NSString *name = _playback.outputRouteName;
    for (TrackPageCell *cell in _pagesView.visibleCells) {
        [cell setOutputRouteKind:kind deviceName:name];
    }
}

// Paused unless the playhead moves where someone can see it. A swipe or a
// size transition counts as unseen and takes the frame-budget hold (+Pager):
// the swipe needs those frames, and during a resize each write re-composites
// the live tree.
- (void)updateScrollLinkState {
    // A paused link's next frame starts from the player's position.
    _shownPosition = -1;
    // The slider moves a few pixels a second, so it rides the model's 3 Hz
    // tick (updatePlaybackUI).
    _scrollLink.paused = !(_playback.isPlaying && _sceneActive && self.isPresented
                           && !_pagerScrolling && !_pagerProgrammaticScrolling
                           && !_windowResizeInFlight && !_routePickerPresenting
                           && ![self usesStandardScrubber]);
}

- (BOOL)usesStandardScrubber {
    id<VibePlayerCardHost> host = VibePlayerCardInstalledHost();
    return [host respondsToSelector:@selector(playerCardScrubber)]
            && host.playerCardScrubber == VibePlayerCardScrubberStandard;
}

- (void)scrollTick:(CADisplayLink *)link {
    if (self.presentedViewController) {
        // A sheet covers the waveform; the 3 Hz tick keeps progress current.
        return;
    }
    if (_boundPage.isScrubbing) {
        return;
    }
    // The seek target FIRST: a parked scrub is Loading and in flight at once,
    // and zeroing there is the snap-back it prevents. A track change clears
    // seekInFlight.
    if (_playback.seekInFlight) {
        _boundPage.scrubProgress = _playback.pendingSeekProgress;
        return;
    }
    if (_playback.screenState == VibePlayerScreenStateLoading) {
        _boundPage.scrubProgress = 0;
        return;
    }
    NSTimeInterval duration = _playback.duration;
    if (duration > 0) {
        _shownPosition = VibePlayheadShownPosition(_shownPosition, link.targetTimestamp - _shownFrameTime,
                                                   _playback.position);
        _shownFrameTime = link.targetTimestamp;
        _boundPage.scrubProgress = _shownPosition / duration;
    }
}

- (void)updatePlaybackUI {
    [self updatePlaybackUIForTick:NO];
}

- (void)updatePlaybackUIForTick:(BOOL)tick {
    // A model that says nothing allows a scrub.
    [_boundPage setScrubbingAvailable:(![_playback respondsToSelector:@selector(scrubbingAvailable)]
                                       || _playback.scrubbingAvailable)];
    if (_boundPage.isScrubbing) {
        // The scrub owns the readout (didScrubToProgress:).
        return;
    }
    if (VibePlayerScreenRendersRestingTimes(_playback.screenState)) {
        // scrollTick:'s precedence.
        if (_playback.seekInFlight) {
            _boundPage.scrubProgress = _playback.pendingSeekProgress;
            [self renderRestingTimesForTrack:_playlist.currentTrack];
            return;
        }
        [self renderRestingTimesForTrack:_playlist.currentTrack];
        _boundPage.scrubProgress = 0;
        return;
    }
    NSTimeInterval position = _playback.position;
    NSTimeInterval duration = _playback.duration;
    if (duration > 0) {
        // Both change once a second; the control skips an unchanged text itself.
        NSString *elapsed = [VibePlayerCardInstalledHost() playerCardDuration:position];
        if (![_elapsedLabel.text isEqualToString:elapsed]) {
            _elapsedLabel.text = elapsed;
        }
        _remainingTimeControl.text = VibeRightTimeText(position, duration);
        // A coarse tick between frames would snap the moving waveform
        // back to the audio buffer's position. A sheet stops scrollTick:.
        BOOL frameOwnsProgress = tick && _scrollLink && !_scrollLink.paused && !self.presentedViewController;
        if (!frameOwnsProgress && !_playback.seekInFlight) {
            _boundPage.scrubProgress = position / duration;
        }
    }
    else {
        _elapsedLabel.text = VibePlayerCardLabelText(VibePlayerCardLabelTimeUnknown);
        _remainingTimeControl.text = VibePlayerCardLabelText(VibePlayerCardLabelTimeUnknown);
    }
}

#pragma mark - Transport actions

- (void)playPauseTapped {
    [_playback playPause];
}

- (void)previousTapped {
    [_playback previous];
}

- (void)nextTapped {
    [_playback next];
}

- (void)shuffleTapped {
    [_playback toggleShuffle];
}

- (void)repeatTapped {
    [_playback cycleRepeatMode];
}

- (void)remainingTimeTapped {
    id<VibePlayerCardHost> host = VibePlayerCardInstalledHost();
    host.playerCardShowsRemainingTime = !host.playerCardShowsRemainingTime;
    [self repaintTimesOnVisiblePages];
}

// Neighbors are drawn at rest and would keep the old mode until recycled.
- (void)repaintTimesOnVisiblePages {
    for (TrackPageCell *cell in _pagesView.visibleCells) {
        if (cell == _boundPage) {
            continue;   // updatePlaybackUI has it
        }
        NSInteger index = [_pagesView indexPathForCell:cell].item;
        if (index >= 0 && (NSUInteger)index < (NSInteger)_playlist.count) {
            [PlayerViewController renderRestingTimesForTrack:[_playlist trackAtIndex:(NSUInteger)index]
                                                     elapsed:cell.elapsedLabel
                                                   remaining:cell.remainingTimeControl];
        }
    }
    [self updatePlaybackUI];
}

- (void)minimizeTapped {
    [self.delegate playerViewControllerDidRequestMinimize:self];
}

- (void)queueTapped {
    if ([self.delegate respondsToSelector:@selector(playerViewControllerDidRequestQueue:)]) {
        [self.delegate playerViewControllerDidRequestQueue:self];
    }
}

#pragma mark - VibePlayerCardObserver: the playlist

- (void)playbackDidReplacePlaylist:(id<VibePlayerCardPlayback>)playback {
    [_artHeldPages removeAllIndexes];
    [_waveformCoordinator reset];
    [_pagesView reloadData];
    [self scrollToCurrentPageAnimated:NO];
}

- (void)playback:(id<VibePlayerCardPlayback>)playback didAppendTracksAtIndexes:(NSIndexSet *)indexes {
    [self changePagesAtIndexes:indexes inserted:YES];
}

- (void)playback:(id<VibePlayerCardPlayback>)playback didRemoveTracksAtIndexes:(NSIndexSet *)indexes {
    [self changePagesAtIndexes:indexes inserted:NO];
}

// What the card holds by a page's place, its waveform and its held art, moves
// with the page, so a row joining or leaving beside the current page keeps
// what every other page shows.
//
// Inserted or deleted, not reloaded: a reload re-dequeues the visible pages,
// which blanks their waveforms and regrows them. Only when the view's count is
// the one before the change; one not yet counted already reads the new count.
// The visible pages keep their configure, so their Next is re-read here: the
// last page's was dimmed.
- (void)changePagesAtIndexes:(NSIndexSet *)indexes inserted:(BOOL)inserted {
    if (inserted) {
        [_waveformCoordinator insertPagesAtIndexes:indexes];
    }
    else {
        [_waveformCoordinator removePagesAtIndexes:indexes];
    }
    _artHeldPages = VibePlayerPagesMoved(_artHeldPages, ^NSUInteger(NSUInteger page) {
        return inserted ? VibePlayerPageAfterInsert(page, indexes) : VibePlayerPageAfterRemoval(page, indexes);
    });
    if (!_pagesView.dataSource) {
        return;
    }
    NSUInteger before = inserted ? _playlist.count - indexes.count : _playlist.count + indexes.count;
    NSMutableArray<NSIndexPath *> *paths = [NSMutableArray arrayWithCapacity:indexes.count];
    [indexes enumerateIndexesUsingBlock:^(NSUInteger index, BOOL *stop) {
        [paths addObject:[NSIndexPath indexPathForItem:(NSInteger)index inSection:0]];
    }];
    if ((NSUInteger)[_pagesView numberOfItemsInSection:0] != before) {
        [_pagesView reloadData];
    }
    else if (inserted) {
        [_pagesView insertItemsAtIndexPaths:paths];
    }
    else {
        [_pagesView deleteItemsAtIndexPaths:paths];
    }
    // Rows before the current page move it, and the offset stays put.
    if (indexes.firstIndex <= _playlist.currentIndex) {
        [self scrollToCurrentPageAnimated:NO];
    }
    [self applyPlayOrderToVisiblePages];
    // A row beside the current page makes a new neighbor with no cursor move.
    [self fetchNeighborWaveforms];
}

// No cursor-move handler, and no art discarded on a move: the departing page
// is usually the arriving one's neighbor. The art window owns retention.

#pragma mark - VibePlayerCardObserver: the current track

- (void)playbackDidMoveToCurrentTrack:(id<VibePlayerCardPlayback>)playback animated:(BOOL)animated {
    [self scrollToCurrentPageAnimated:animated];
    // Request the current page before optional neighbor reads.
    [self requestCurrentWaveform];
    [_waveformCoordinator pruneAroundIndex:playback.currentIndex];
    [self fetchNeighborWaveforms];
}

- (void)playbackDidRenderCurrentTrack:(id<VibePlayerCardPlayback>)playback {
    [self renderHeaderForTrack:playback.currentTrack];
}

// A track change ends every held interaction, including one on an outgoing
// page. Each view releases its own pager hold without committing a seek.
- (void)playback:(id<VibePlayerCardPlayback>)playback didChangeCurrentIndexFromIndex:(NSUInteger)previousIndex {
    [self applyPlaybackLoadingToVisiblePages];
    [_pagerHoldViews.allObjects makeObjectsPerformSelector:@selector(cancelInteraction)];
    // Only the current page reads Next from the play order.
    [self applyPlayOrderToVisiblePages];
}

- (void)playbackDidChangePlayOrder:(id<VibePlayerCardPlayback>)playback {
    [self applyPlayOrderToVisiblePages];
}

// A parked model may send no tick, so its scrubbingAvailable is read here
// too (updatePlaybackUI).
- (void)playbackDidChangePlayState:(id<VibePlayerCardPlayback>)playback {
    [self updateScrollLinkState];
    [self updatePlayButton];
    [self updatePlaybackUI];
}

- (void)playbackDidChangeOutputRoute:(id<VibePlayerCardPlayback>)playback {
    [self updateOutputRoute];
}

- (void)playbackDidTick:(id<VibePlayerCardPlayback>)playback {
    [self updatePlaybackUIForTick:YES];
}

#pragma mark - VibePlayerCardObserver: the current track's open

- (void)playbackDidBeginLoading:(id<VibePlayerCardPlayback>)playback {
    [self hydrateWaveformInCell:[self cellAtIndex:playback.currentIndex] atIndex:playback.currentIndex];
    [self applyPlaybackLoadingToVisiblePages];
}

- (void)playback:(id<VibePlayerCardPlayback>)playback didUpdateLoadingProgress:(float)fraction {
    if ([self usesStandardScrubber]) {
        return;  // the waveform is hidden
    }
    [_waveformView setLoadingProgress:fraction];
}

// Not hideLoadingIndicator: the waveform decode may still be streaming. The
// open state and download fill end here; a cached waveform can arrive
// mid-download and must leave them alone.
//
// The waveform request for a track that was not on disk when the cursor
// moved: the cursor's request skipped it (requestCurrentWaveform). A page
// still loading or complete ignores this one.
- (void)playbackDidFinishLoading:(id<VibePlayerCardPlayback>)playback {
    [self updatePlaybackUI];
    [self applyPlaybackLoadingToVisiblePages];
    [self hydrateWaveformInCell:[self cellAtIndex:playback.currentIndex] atIndex:playback.currentIndex];
    [self requestCurrentWaveform];
}

- (void)playbackDidFailCurrentTrack:(id<VibePlayerCardPlayback>)playback {
    [self applyPlaybackLoadingToVisiblePages];
    [_waveformView hideLoadingIndicator];
}

#pragma mark - VibePlayerCardObserver: deliveries

- (void)playback:(id<VibePlayerCardPlayback>)playback didLoadMetadataForTrack:(id<VibePlayerCardItem>)track {
    NSInteger row = [_playlist getIndexForTrack:track];
    if (row < 0) {
        return;
    }
    // Before the repaint: until this delivery the art dispatch is a message
    // to nil.
    if (NSLocationInRange((NSUInteger)row, [self artWindow])) {
        [self refreshArtWindow];
    }
    [self refreshPageAtIndex:(NSUInteger)row];
}

@end
