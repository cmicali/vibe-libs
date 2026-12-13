//
//  VibeTrackCell.m
//  vibe-libs
//

#import "VibeTrackCell.h"

#import "EqualizerIndicatorView.h"
#import "FileRow.h"
#import "LoadingIndicatorMath.h"
#import "LoadingIndicatorView.h"
#import "VibeTrackRow.h"

static const CGFloat kGutterLeading = 12;
static const CGFloat kNumberColumnWidth = 26;
static const CGFloat kGutterArtGap = 8;
static const CGFloat kArtTextGap = 14;

@implementation VibeTrackCell {
    NSLayoutConstraint *_rowMinimum;
    NSLayoutConstraint *_artSide;
    NSLayoutConstraint *_gutterInset;
    UILabel                 *_numberLabel;
    EqualizerIndicatorView  *_indicatorView;
    LoadingIndicatorView    *_loadingView;
    UIImageView *_artView;
    UILabel     *_titleLabel;
    UILabel     *_subtitleLabel;
    UILabel     *_durationLabel;
    UIStackView *_textStack;
    // What renderRow: last drew, a copy, so the caller's later edits to its
    // row cannot match it. Holding the thumbnail strongly keeps its identity
    // from being reused by another image.
    VibeTrackRow *_renderedRow;
}

- (instancetype)initWithStyle:(UITableViewCellStyle)style
              reuseIdentifier:(NSString *)reuseIdentifier {
    self = [super initWithStyle:style reuseIdentifier:reuseIdentifier];
    if (self) {
        [self build];
        __weak VibeTrackCell *weakSelf = self;
        [self registerForTraitChanges:@[UITraitPreferredContentSizeCategory.class]
                          withHandler:^(__kindof id<UITraitEnvironment> environment,
                                        UITraitCollection *previous) {
            [weakSelf applyLineLimits];
        }];
    }
    return self;
}

- (void)prepareForReuse {
    [super prepareForReuse];
    _indicatorView.presentationVisible = NO;
    _indicatorView.audioOutputActive = NO;
    self.loading = NO;
    self.gutterAccessoryView = nil;
}

- (void)build {
    UIView *content = self.contentView;

    // The subtitle's text style, so the columns scale together.
    UIFont *numbers = [[UIFontMetrics metricsForTextStyle:UIFontTextStyleFootnote]
            scaledFontForFont:[UIFont monospacedDigitSystemFontOfSize:13
                                                               weight:UIFontWeightRegular]];

    _numberLabel = [[UILabel alloc] init];
    _numberLabel.font = numbers;
    _numberLabel.adjustsFontForContentSizeCategory = YES;
    _numberLabel.textColor = UIColor.secondaryLabelColor;
    _numberLabel.textAlignment = NSTextAlignmentRight;
    _numberLabel.adjustsFontSizeToFitWidth = YES;
    _numberLabel.minimumScaleFactor = 0.6;
    _numberLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [content addSubview:_numberLabel];

    _indicatorView = [[EqualizerIndicatorView alloc] initWithFrame:CGRectZero];
    _indicatorView.hidden = YES;
    _indicatorView.translatesAutoresizingMaskIntoConstraints = NO;
    [content addSubview:_indicatorView];

    _loadingView = [[LoadingIndicatorView alloc] initWithFrame:CGRectZero];
    _loadingView.translatesAutoresizingMaskIntoConstraints = NO;
    [content addSubview:_loadingView];

    _artView = [[UIImageView alloc] init];
    _artView.contentMode = UIViewContentModeScaleAspectFill;
    _artView.clipsToBounds = YES;
    _artView.layer.cornerRadius = kVibeFileTileCornerRadius;
    _artView.layer.cornerCurve = kCACornerCurveContinuous;
    _artView.translatesAutoresizingMaskIntoConstraints = NO;
    [content addSubview:_artView];

    _titleLabel = [[UILabel alloc] init];
    _titleLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleBody];
    _titleLabel.adjustsFontForContentSizeCategory = YES;
    _titleLabel.textColor = UIColor.labelColor;
    _titleLabel.lineBreakMode = NSLineBreakByTruncatingTail;

    _subtitleLabel = [[UILabel alloc] init];
    _subtitleLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleFootnote];
    _subtitleLabel.adjustsFontForContentSizeCategory = YES;
    _subtitleLabel.textColor = UIColor.secondaryLabelColor;
    _subtitleLabel.lineBreakMode = NSLineBreakByTruncatingTail;

    // Negative: a label's height carries its font's leading.
    UIStackView *text = [[UIStackView alloc] initWithArrangedSubviews:@[_titleLabel, _subtitleLabel]];
    text.axis = UILayoutConstraintAxisVertical;
    text.alignment = UIStackViewAlignmentLeading;
    text.spacing = -2;
    text.translatesAutoresizingMaskIntoConstraints = NO;
    [content addSubview:text];
    _textStack = text;

    _durationLabel = [[UILabel alloc] init];
    _durationLabel.font = numbers;
    _durationLabel.adjustsFontForContentSizeCategory = YES;
    _durationLabel.textColor = UIColor.secondaryLabelColor;
    _durationLabel.textAlignment = NSTextAlignmentRight;
    _durationLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [content addSubview:_durationLabel];
    [_durationLabel setContentCompressionResistancePriority:UILayoutPriorityRequired
                                                    forAxis:UILayoutConstraintAxisHorizontal];

    _rowMinimum = [content.heightAnchor constraintGreaterThanOrEqualToConstant:kVibeTrackCellEstimatedHeight];
    _artSide = [_artView.widthAnchor constraintEqualToConstant:kVibeFileTileSide];
    _gutterInset = [_numberLabel.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:kGutterLeading];
    [NSLayoutConstraint activateConstraints:@[
        _rowMinimum, _gutterInset, _artSide,
        [_numberLabel.widthAnchor constraintEqualToConstant:kNumberColumnWidth],
        [_numberLabel.centerYAnchor constraintEqualToAnchor:content.centerYAnchor],
        [_numberLabel.topAnchor constraintGreaterThanOrEqualToAnchor:content.topAnchor constant:8],
        [_numberLabel.bottomAnchor constraintLessThanOrEqualToAnchor:content.bottomAnchor constant:-8],

        [_indicatorView.centerXAnchor constraintEqualToAnchor:_numberLabel.centerXAnchor],
        [_indicatorView.centerYAnchor constraintEqualToAnchor:content.centerYAnchor],
        [_indicatorView.widthAnchor constraintEqualToConstant:16],
        [_indicatorView.heightAnchor constraintEqualToConstant:14],

        [_loadingView.centerXAnchor constraintEqualToAnchor:_numberLabel.centerXAnchor],
        [_loadingView.centerYAnchor constraintEqualToAnchor:content.centerYAnchor],
        [_loadingView.widthAnchor constraintEqualToConstant:16],
        [_loadingView.heightAnchor constraintEqualToConstant:
                VibeLoadingIndicatorMetricsForStyle(VibeLoadingIndicatorStyleRow, 16).height],

        [_artView.leadingAnchor constraintEqualToAnchor:_numberLabel.trailingAnchor
                                                constant:kGutterArtGap],
        [_artView.centerYAnchor constraintEqualToAnchor:content.centerYAnchor],
        [_artView.heightAnchor constraintEqualToAnchor:_artView.widthAnchor],
        [_artView.topAnchor constraintGreaterThanOrEqualToAnchor:content.topAnchor constant:10],
        [_artView.bottomAnchor constraintLessThanOrEqualToAnchor:content.bottomAnchor constant:-10],

        [_textStack.leadingAnchor constraintEqualToAnchor:_artView.trailingAnchor
                                                 constant:kArtTextGap],
        [_textStack.centerYAnchor constraintEqualToAnchor:content.centerYAnchor],
        [_textStack.topAnchor constraintGreaterThanOrEqualToAnchor:content.topAnchor constant:8],
        [_textStack.bottomAnchor constraintLessThanOrEqualToAnchor:content.bottomAnchor constant:-8],
        [_textStack.trailingAnchor constraintLessThanOrEqualToAnchor:_durationLabel.leadingAnchor
                                                            constant:-8],

        [_durationLabel.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-16],
        [_durationLabel.centerYAnchor constraintEqualToAnchor:content.centerYAnchor],
        [_durationLabel.topAnchor constraintGreaterThanOrEqualToAnchor:content.topAnchor constant:8],
        [_durationLabel.bottomAnchor constraintLessThanOrEqualToAnchor:content.bottomAnchor constant:-8],
    ]];
}

+ (CGFloat)numberedSeparatorInset {
    return 18 + kNumberColumnWidth + kGutterArtGap + kArtTextGap;
}

- (void)setOmitsArtwork:(BOOL)omits {
    if (_omitsArtwork == omits) return;
    _omitsArtwork = omits;
    _rowMinimum.constant = omits ? 49 : kVibeTrackCellEstimatedHeight;
    _artSide.constant = omits ? 0 : kVibeFileTileSide;
    _gutterInset.constant = omits ? 18 : kGutterLeading;
    _numberLabel.textAlignment = omits ? NSTextAlignmentCenter : NSTextAlignmentRight;
    _artView.hidden = omits;
    [self applyLineLimits];
    _renderedRow = nil;
}

- (void)setWrapsTextAtAccessibilitySizes:(BOOL)wraps {
    if (_wrapsTextAtAccessibilitySizes == wraps) {
        return;
    }
    _wrapsTextAtAccessibilitySizes = wraps;
    [self applyLineLimits];
}

- (void)setWrapsTitle:(BOOL)wrapsTitle {
    if (_wrapsTitle == wrapsTitle) return;
    _wrapsTitle = wrapsTitle;
    [self applyLineLimits];
}
- (void)applyLineLimits {
    BOOL wraps = _omitsArtwork || (_wrapsTextAtAccessibilitySizes &&
                 UIContentSizeCategoryIsAccessibilityCategory(self.traitCollection.preferredContentSizeCategory));
    _titleLabel.numberOfLines = wraps || _wrapsTitle ? 0 : 1;
    _subtitleLabel.numberOfLines = wraps ? 2 : 1;
}

+ (CGFloat)separatorLeadingInset {
    return kGutterLeading + kNumberColumnWidth + kGutterArtGap + kVibeFileTileSide + kArtTextGap;
}

- (void)setLevelSource:(id<EqualizerLevelSource>)levelSource {
    _indicatorView.levelSource = levelSource;
}

- (id<EqualizerLevelSource>)levelSource {
    return _indicatorView.levelSource;
}

- (void)setEqualizerAudioOutputActive:(BOOL)equalizerAudioOutputActive {
    _indicatorView.audioOutputActive = equalizerAudioOutputActive;
}

- (BOOL)equalizerAudioOutputActive {
    return _indicatorView.audioOutputActive;
}

- (void)setEqualizerPresentationVisible:(BOOL)equalizerPresentationVisible {
    _indicatorView.presentationVisible = equalizerPresentationVisible;
}

- (BOOL)equalizerPresentationVisible {
    return _indicatorView.presentationVisible;
}

- (void)setLoading:(BOOL)loading {
    if (_loading == loading && _loadingView.isActive == loading) {
        return;
    }
    _loading = loading;
    [self resolveGutter];
}

- (void)setLoadingProgress:(float)loadingProgress {
    _loadingProgress = loadingProgress;
    _loadingView.progress = loadingProgress;
}

- (void)setGutterAccessoryView:(UIView *)view {
    if (view == _gutterAccessoryView) {
        return;
    }
    [_gutterAccessoryView removeFromSuperview];
    _gutterAccessoryView = view;
    if (view) {
        view.translatesAutoresizingMaskIntoConstraints = NO;
        [self.contentView addSubview:view];
        [NSLayoutConstraint activateConstraints:@[
            [view.centerXAnchor constraintEqualToAnchor:_numberLabel.centerXAnchor],
            [view.centerYAnchor constraintEqualToAnchor:_numberLabel.centerYAnchor],
        ]];
    }
    [self resolveGutter];
}

- (void)resolveGutter {
    _loadingView.active = _loading;
    _gutterAccessoryView.hidden = _loading;
    _numberLabel.hidden = _loading || _gutterAccessoryView || _renderedRow.playing;
    _indicatorView.hidden = _loading || _gutterAccessoryView || !_renderedRow.playing;
}

- (BOOL)renderRow:(VibeTrackRow *)row {
    // Every appearance renders twice, since willDisplayCell: re-renders a
    // prepared cell, and the second usually finds nothing changed.
    if ([row isEqual:_renderedRow]) {
        return NO;
    }
    // A title edit can change the height even with the same subtitle.
    // Skip the first render, before the table measures the row.
    BOOL titleResized = _renderedRow && (_wrapsTitle || _omitsArtwork) &&
                        ![(_renderedRow.title ?: @"") isEqualToString:row.title ?: @""];
    _renderedRow = [row copy];
    _numberLabel.text = row.numberText;
    [self resolveGutter];
    _artView.image = _omitsArtwork ? nil : (row.thumbnail ?: VibeSongTileImage());
    _titleLabel.textColor = _omitsArtwork && row.playing ? UIColor.tintColor : UIColor.labelColor;
    _durationLabel.text = row.durationText;
    _titleLabel.text = row.title ?: @"";
    // Hidden rather than blank, so the title centres on its own.
    NSString *subtitle = row.subtitle;
    BOOL hidden = subtitle.length == 0;
    BOOL heightMoved = hidden != _subtitleLabel.isHidden;
    _subtitleLabel.text = subtitle ?: @"";
    _subtitleLabel.hidden = hidden;
    return heightMoved || titleResized;
}

@end
