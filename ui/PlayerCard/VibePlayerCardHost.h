//
//  VibePlayerCardHost.h
//  vibe-libs
//
//  The app as the now-playing card sees it: the card's words, how it formats
//  times and info lines, and the settings it draws from. The card reads no
//  setting, string or formatter of the app's. It asks the host, live, so a
//  setting written anywhere shows at the next render. The app installs one
//  host at launch, before any card is made.
//
//  Main thread only.
//

#import <UIKit/UIKit.h>

#import "AudioWaveformCache.h"
#import "VibePlayerCardPlayback.h"

@class WaveformScrubberView;

NS_ASSUME_NONNULL_BEGIN

// Every word the card shows or speaks.
typedef NS_ENUM(NSInteger, VibePlayerCardLabel) {
    // A time the card does not know yet.
    VibePlayerCardLabelTimeUnknown,
    VibePlayerCardLabelBuffering,
    // VoiceOver labels.
    VibePlayerCardLabelMinimize,
    VibePlayerCardLabelOutputRoute,
    VibePlayerCardLabelWaveform,
    // The right time, a button that flips its mode.
    VibePlayerCardLabelTime,
    VibePlayerCardLabelShuffle,
    VibePlayerCardLabelPrevious,
    VibePlayerCardLabelNext,
    VibePlayerCardLabelPlay,
    VibePlayerCardLabelPause,
    // The FX pad: its pill, its two axis captions, and its VoiceOver label
    // and hint.
    VibePlayerCardLabelFXPill,
    VibePlayerCardLabelFXAxisLowCut,
    VibePlayerCardLabelFXAxisReverbDelay,
    VibePlayerCardLabelFXPad,
    VibePlayerCardLabelFXPadHint,
    // The queue control's VoiceOver label, asked for only when the host gives
    // a queue symbol.
    VibePlayerCardLabelQueue,
    // The standard scrubber's VoiceOver label, asked for only when the host
    // chooses it (VibePlayerCardScrubberStandard).
    VibePlayerCardLabelPosition,
};

// What a page scrubs with.
typedef NS_ENUM(NSInteger, VibePlayerCardScrubber) {
    VibePlayerCardScrubberWaveform,
    // A plain slider in the waveform's place.
    VibePlayerCardScrubberStandard,
};

@protocol VibePlayerCardBackground <NSObject>
// Cleared when the cover changes, then filled from the scrubber's color lookup.
- (void)setArtworkColor:(nullable UIColor *)color;
@end

@protocol VibePlayerCardHost <NSObject>

- (NSString *)playerCardLabel:(VibePlayerCardLabel)label;
// The repeat button's VoiceOver label, which names the mode it is in.
- (NSString *)playerCardRepeatTitle:(VibeRepeatMode)mode;

// A track time, such as 3:05.
- (NSString *)playerCardDuration:(NSTimeInterval)duration;
// The codec line and the tempo line. nil hides the line.
- (nullable NSString *)playerCardFileInfoForItem:(id<VibePlayerCardItem>)item;
- (nullable NSString *)playerCardTempoForItem:(id<VibePlayerCardItem>)item;
// The non-empty fields joined into one info line.
- (NSString *)playerCardInfoLineFromFields:(NSArray<NSString *> *)fields;

// The right time shows what is left, minus-prefixed, rather than the
// duration. A tap on it writes the flipped value.
@property (nonatomic) BOOL playerCardShowsRemainingTime;
@property (nonatomic, readonly) BOOL playerCardShowsFXPad;
@property (nonatomic, readonly) BOOL playerCardShowsShuffleRepeat;
// The waveform's zoom, as the visible fraction the user last asked for.
// 0 before the first write, which the card's clamp sends to the default.
@property (nonatomic) double playerCardWaveformZoom;
// The art a page draws when its track has none.
@property (nonatomic, readonly) UIImage *playerCardPlaceholderArt;

// Pushes every waveform setting into a page's scrubber, which reads no store:
// the style, Centered, the playhead line and the theme provider.
- (void)playerCardConfigureWaveformView:(WaveformScrubberView *)view;
// Once, when the card makes its waveform cache, before the first lookup.
// The host sets the cache's analysis provider, which is asked once per
// request, and may queue an invalidation.
- (void)playerCardConfigureWaveformCache:(AudioWaveformCache *)cache;

@optional

// A neutral canvas that follows system appearance and gives portrait art
// more room above a shorter scrubber. Read once when building the card.
@property (nonatomic, readonly) BOOL playerCardUsesNeutralCanvas;

// One fresh view per neutral page. Returning nil keeps the built-in gradient.
- (nullable UIView<VibePlayerCardBackground> *)playerCardMakeBackgroundView;

// Optional on neutral pages with a queue button. Return a 56 pt control
// (44 pt in wide layouts), reconfiguring the page's last view when possible.
// Return nil to give its space back to the route or the labels.
- (nullable UIView *)playerCardAccessoryForItem:(id<VibePlayerCardItem>)item
                                   reusingView:(nullable UIView *)view;

// An optional transparent button over the title or artist. The page supplies
// its frame and spoken label. Return nil for ordinary, noninteractive text.
// The artist button is hidden while that line shows an error or buffering.
- (nullable UIButton *)playerCardTextButtonForItem:(id<VibePlayerCardItem>)item
                                            artist:(BOOL)artist
                                     reusingButton:(nullable UIButton *)button;

// A styled version of the tempo field. The cell keeps its typography,
// VoiceOver text, and any mode glyphs. nil uses the ordinary tempo string.
- (nullable NSAttributedString *)playerCardStyledTempoForItem:(id<VibePlayerCardItem>)item;

// The filled part of the standard scrubber. Read again on reloadSettings.
@property (nonatomic, readonly) UIColor *playerCardProgressColor;

// The queue control: an SF Symbol's name, or nil for none. Its VoiceOver
// label is VibePlayerCardLabelQueue, and its tap goes to the card's delegate
// (playerViewControllerDidRequestQueue:). Without it the page has no queue
// control and lays out as it always has.
@property (nonatomic, readonly, copy, nullable) NSString *playerCardQueueSymbol;

// What a page scrubs with, read on every configure, so reloadSettings applies
// a change. The waveform without it. The slider's VoiceOver label is
// VibePlayerCardLabelPosition. A switch to the slider cancels the waveform
// loads under way, and the card requests and draws none while the slider
// shows, so noteCompleteWaveform:forTrack: stops too.
@property (nonatomic, readonly) VibePlayerCardScrubber playerCardScrubber;

@end

// Once, at launch, before any card is made.
void VibePlayerCardInstallHost(id<VibePlayerCardHost> host);
// nil before the install.
id<VibePlayerCardHost> _Nullable VibePlayerCardInstalledHost(void);
BOOL VibePlayerCardUsesNeutralCanvas(void);
// The host's word, or empty before the install.
NSString *VibePlayerCardLabelText(VibePlayerCardLabel label);

NS_ASSUME_NONNULL_END
