//
//  VibeMiniPlayerView.m
//  vibe-libs
//

#import "VibeMiniPlayerView.h"

#import "FileRow.h"
#import "VibeTrackRow.h"

// TRAP: the strip is 48pt, not negotiable. UITabAccessory frames its content
// at a fixed system height and ignores intrinsicContentSize and height
// constraints, without logging a conflict. A taller strip means giving up the
// accessory: Liquid Glass, inline collapse, and the automatic safe-area inset.
// No playhead bar: one fits 48pt only by crowding the art and labels.
static const CGFloat kArtSide = 38;
static const CGFloat kControlSide = 44;
static const CGFloat kGlyphPointSize = 19;
// Room for a short song's title and artist in full.
static const CGFloat kPreferredWidth = 360;

@interface VibeMiniPlayerView () <UIGestureRecognizerDelegate>
@end

@implementation VibeMiniPlayerView {
    UIImageView *_artView;
    UILabel     *_titleLabel;
    UILabel     *_subtitleLabel;
    UIStackView *_labels;
    UIButton    *_expandButton;
    UIButton    *_playPauseButton;
    UIButton    *_nextButton;
    BOOL        _playing;
    NSString   *_playLabel;
    NSString   *_pauseLabel;
    NSLayoutConstraint *_preferredWidth;
}

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        [self build];
    }
    return self;
}

- (void)build {
    self.backgroundColor = UIColor.clearColor;

    _expandButton = [UIButton buttonWithType:UIButtonTypeCustom];
    [_expandButton addTarget:self action:@selector(expandTapped)
            forControlEvents:UIControlEventTouchUpInside];
    _expandButton.translatesAutoresizingMaskIntoConstraints = NO;
    [self addSubview:_expandButton];

    _artView = [[UIImageView alloc] init];
    _artView.contentMode = UIViewContentModeScaleAspectFill;
    _artView.clipsToBounds = YES;
    _artView.isAccessibilityElement = NO;
    _artView.layer.cornerRadius = kVibeFileTileCornerRadius;
    _artView.layer.cornerCurve = kCACornerCurveContinuous;
    _artView.translatesAutoresizingMaskIntoConstraints = NO;
    [self addSubview:_artView];

    _titleLabel = [[UILabel alloc] init];
    _titleLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleSubheadline];
    _titleLabel.adjustsFontForContentSizeCategory = YES;
    _titleLabel.isAccessibilityElement = NO;
    _titleLabel.maximumContentSizeCategory = UIContentSizeCategoryExtraExtraExtraLarge;
    _titleLabel.textColor = UIColor.labelColor;
    _titleLabel.lineBreakMode = NSLineBreakByTruncatingTail;
    _titleLabel.translatesAutoresizingMaskIntoConstraints = NO;

    _subtitleLabel = [[UILabel alloc] init];
    _subtitleLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleCaption1];
    _subtitleLabel.adjustsFontForContentSizeCategory = YES;
    _subtitleLabel.isAccessibilityElement = NO;
    _subtitleLabel.maximumContentSizeCategory = UIContentSizeCategoryExtraExtraExtraLarge;
    _subtitleLabel.textColor = UIColor.secondaryLabelColor;
    _subtitleLabel.lineBreakMode = NSLineBreakByTruncatingTail;
    _subtitleLabel.translatesAutoresizingMaskIntoConstraints = NO;

    UIStackView *labels = [[UIStackView alloc] initWithArrangedSubviews:@[_titleLabel, _subtitleLabel]];
    _labels = labels;
    labels.axis = UILayoutConstraintAxisVertical;
    labels.alignment = UIStackViewAlignmentLeading;
    // Negative: a UILabel's height carries its font's leading.
    labels.spacing = -3;
    labels.userInteractionEnabled = NO;
    labels.translatesAutoresizingMaskIntoConstraints = NO;
    [self addSubview:labels];

    // Must match _playing's initial NO: setPlaying: skips an unchanged value.
    _playPauseButton = [self controlWithSymbol:@"play.fill" action:@selector(playPauseTapped)];
    _nextButton = [self controlWithSymbol:@"forward.end.fill" action:@selector(nextTapped)];

    UISwipeGestureRecognizer *swipe =
            [[UISwipeGestureRecognizer alloc] initWithTarget:self action:@selector(expandTapped)];
    swipe.direction = UISwipeGestureRecognizerDirectionUp;
    swipe.delegate = self;
    [self addGestureRecognizer:swipe];

    // TRAP: the row's designated give. On device (never the simulator) the
    // accessory container reports width ZERO on at least one pass; the rest of
    // the row is required and needs 162pt, so without a give UIKit breaks a
    // constraint and logs it. Any new required constraint across the row
    // reopens this.
    NSLayoutConstraint *artLeading =
            [_artView.leadingAnchor constraintEqualToAnchor:self.leadingAnchor constant:12];
    artLeading.priority = UILayoutPriorityRequired - 1;

    [NSLayoutConstraint activateConstraints:@[
        artLeading,
        [_artView.centerYAnchor constraintEqualToAnchor:self.centerYAnchor],
        [_artView.widthAnchor constraintEqualToConstant:kArtSide],
        [_artView.heightAnchor constraintEqualToConstant:kArtSide],

        [_expandButton.leadingAnchor constraintEqualToAnchor:_artView.leadingAnchor],
        [_expandButton.trailingAnchor constraintEqualToAnchor:_playPauseButton.leadingAnchor],
        [_expandButton.topAnchor constraintEqualToAnchor:self.topAnchor],
        [_expandButton.bottomAnchor constraintEqualToAnchor:self.bottomAnchor],

        [labels.leadingAnchor constraintEqualToAnchor:_artView.trailingAnchor constant:10],
        [labels.centerYAnchor constraintEqualToAnchor:_artView.centerYAnchor],
        [labels.trailingAnchor constraintLessThanOrEqualToAnchor:_playPauseButton.leadingAnchor constant:-6],

        [_nextButton.trailingAnchor constraintEqualToAnchor:self.trailingAnchor constant:-8],
        [_nextButton.centerYAnchor constraintEqualToAnchor:_artView.centerYAnchor],
        [_nextButton.widthAnchor constraintEqualToConstant:kControlSide],
        [_nextButton.heightAnchor constraintEqualToConstant:kControlSide],

        [_playPauseButton.trailingAnchor constraintEqualToAnchor:_nextButton.leadingAnchor],
        [_playPauseButton.centerYAnchor constraintEqualToAnchor:_artView.centerYAnchor],
        [_playPauseButton.widthAnchor constraintEqualToConstant:kControlSide],
        [_playPauseButton.heightAnchor constraintEqualToConstant:kControlSide],
    ]];

    // TRAP: in a regular width, UITabAccessory fits its width to this view's
    // content when the strip is installed and when the size class changes, and
    // never when the song changes. So the strip would keep the first song's
    // width, and a later, longer name would be cut. A preferred width gives
    // every song at least the same room. A name longer than that room can
    // still be cut. It stays below required, so the row's give above still
    // holds on a zero-width pass. It is off in a compact width, where the
    // system frames the strip, and inline, where there is no room. It is on
    // while the size class is unspecified, because UIKit fits the strip on
    // install before the strip has the window's traits.
    _preferredWidth = [self.widthAnchor constraintGreaterThanOrEqualToConstant:kPreferredWidth];
    _preferredWidth.priority = UILayoutPriorityDefaultHigh;

    // The place, the text size, and the size class decide the second line and
    // the preferred width. Inline beside the tab bar there is no room for two
    // lines, or for the width.
    __weak VibeMiniPlayerView *weakSelf = self;
    [self registerForTraitChanges:@[UITraitTabAccessoryEnvironment.class,
                                    UITraitPreferredContentSizeCategory.class,
                                    UITraitHorizontalSizeClass.class]
                      withHandler:^(id<UITraitEnvironment> environment, UITraitCollection *previous) {
        [weakSelf applyAccessoryEnvironment];
    }];
    [self applyAccessoryEnvironment];
}

- (UIButton *)controlWithSymbol:(NSString *)symbol action:(SEL)action {
    UIButtonConfiguration *config = [UIButtonConfiguration plainButtonConfiguration];
    config.image = [UIImage systemImageNamed:symbol
                            withConfiguration:[UIImageSymbolConfiguration
                                    configurationWithPointSize:kGlyphPointSize]];
    config.baseForegroundColor = UIColor.labelColor;
    config.contentInsets = NSDirectionalEdgeInsetsZero;
    UIButton *button = [UIButton buttonWithConfiguration:config primaryAction:nil];
    [button addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    button.translatesAutoresizingMaskIntoConstraints = NO;
    [self addSubview:button];
    return button;
}

- (void)setEmphasizesTitle:(BOOL)emphasizes {
    _emphasizesTitle = emphasizes;
    UIFont *title = [UIFont systemFontOfSize:15 weight:emphasizes ? UIFontWeightSemibold : UIFontWeightRegular];
    _titleLabel.font = [[UIFontMetrics metricsForTextStyle:UIFontTextStyleSubheadline] scaledFontForFont:title];
    _subtitleLabel.font = [UIFont preferredFontForTextStyle:emphasizes ? UIFontTextStyleFootnote : UIFontTextStyleCaption1];
    _labels.spacing = emphasizes ? -1 : -3;
    [self applyAccessoryEnvironment];
}

- (void)applyAccessoryEnvironment {
    BOOL inline_ = self.traitCollection.tabAccessoryEnvironment == UITabAccessoryEnvironmentInline;
    BOOL accessibilitySize = UIContentSizeCategoryIsAccessibilityCategory(
            self.traitCollection.preferredContentSizeCategory);
    // With the larger footnote, two lines use the whole accessory at XXXL.
    BOOL singleLine = _emphasizesTitle && [self.traitCollection.preferredContentSizeCategory
                                            isEqualToString:UIContentSizeCategoryExtraExtraExtraLarge];
    _subtitleLabel.hidden = inline_ || accessibilitySize || singleLine || _subtitleLabel.text.length == 0;
    _expandButton.accessibilityValue = _emphasizesTitle && _subtitleLabel.text.length && _titleLabel.text.length
        ? [@[_titleLabel.text, _subtitleLabel.text] componentsJoinedByString:@", "]
        : _titleLabel.text;
    _preferredWidth.active = !inline_
            && self.traitCollection.horizontalSizeClass != UIUserInterfaceSizeClassCompact;
}

#pragma mark - Rendering

- (void)renderRow:(VibeTrackRow *)row {
    _titleLabel.text = row.title ?: @"";
    _subtitleLabel.text = row.subtitle ?: @"";
    _artView.image = row.thumbnail ?: VibeSongTileImage();
    [self applyAccessoryEnvironment];
}

- (void)setAccessibilityLabelsForExpand:(NSString *)expand
                                   play:(NSString *)play
                                  pause:(NSString *)pause
                                   next:(NSString *)next {
    _expandButton.accessibilityLabel = expand;
    _nextButton.accessibilityLabel = next;
    _playLabel = [play copy];
    _pauseLabel = [pause copy];
    [self applyPlayPauseAccessibilityLabel];
}

- (void)applyPlayPauseAccessibilityLabel {
    _playPauseButton.accessibilityLabel = _playing ? _pauseLabel : _playLabel;
}

- (void)setPlaying:(BOOL)playing {
    if (_playing == playing) {
        return;
    }
    _playing = playing;
    UIButtonConfiguration *config = _playPauseButton.configuration;
    config.image = [UIImage systemImageNamed:(playing ? @"pause.fill" : @"play.fill")
                           withConfiguration:[UIImageSymbolConfiguration
                                   configurationWithPointSize:kGlyphPointSize]];
    _playPauseButton.configuration = config;
    [self applyPlayPauseAccessibilityLabel];
}

#pragma mark - Actions

- (void)expandTapped {
    [self.delegate miniPlayerViewDidRequestExpand:self];
}

- (void)playPauseTapped {
    [self.delegate miniPlayerViewDidTapPlayPause:self];
}

- (void)nextTapped {
    [self.delegate miniPlayerViewDidTapNext:self];
}

#pragma mark - UIGestureRecognizerDelegate

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer
       shouldReceiveTouch:(UITouch *)touch {
    for (UIView *view = touch.view; view && view != self; view = view.superview) {
        if (view == _expandButton) {
            return YES;
        }
        if ([view isKindOfClass:UIControl.class]) {
            return NO;
        }
    }
    return YES;
}

@end
