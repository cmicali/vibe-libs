//
//  VibeAccentRowView.m
//  vibe-libs
//

#import "VibeAccentRowView.h"

#import "PlatformColor.h"

@implementation VibeAccentRowView {
    CALayer *_capsule;
}

- (void)setAccentColor:(nullable NSColor *)accentColor {
    _accentColor = accentColor;
    [self updateAccent];
}

- (void)setUnemphasizedFillColor:(nullable NSColor *)unemphasizedFillColor {
    _unemphasizedFillColor = unemphasizedFillColor;
    [self updateAccent];
}

- (NSBackgroundStyle)interiorBackgroundStyle {
    return self.accentColor ? NSBackgroundStyleNormal : [super interiorBackgroundStyle];
}

- (void)layout {
    [super layout];
    [self updateAccent];
}

- (void)setSelected:(BOOL)selected {
    [super setSelected:selected];
    [self updateAccent];
}

- (void)setEmphasized:(BOOL)emphasized {
    [super setEmphasized:emphasized];
    [self updateAccent];
}

- (void)viewDidChangeEffectiveAppearance {
    [super viewDidChangeEffectiveAppearance];
    [self updateAccent];
}

// A reused cell joins with its last row's colors.
- (void)didAddSubview:(NSView *)subview {
    [super didAddSubview:subview];
    if ([subview isKindOfClass:VibeAccentCellView.class]) {
        [(VibeAccentCellView *)subview updateAccentColors];
    }
}

- (void)updateAccent {
    [self updateCapsule];
    // A new accent changes the interior style, which the table pushes only
    // when the selection changes, so the cells take it here. The style
    // re-colors each cell (VibeAccentCellView's TRAP).
    NSBackgroundStyle style = self.interiorBackgroundStyle;
    for (NSView *view in self.subviews) {
        if ([view isKindOfClass:VibeAccentCellView.class]) {
            VibeAccentCellView *cell = (VibeAccentCellView *)view;
            if (cell.backgroundStyle != style) {
                cell.backgroundStyle = style;
            } else {
                [cell updateAccentColors];
            }
        }
    }
}

- (void)updateCapsule {
    NSColor *accent = self.accentColor;
    if (!accent || !self.selected) {
        _capsule.hidden = YES;
        return;
    }
    if (!_capsule) {
        self.wantsLayer = YES;
        _capsule = [CALayer layer];
        _capsule.cornerRadius = 8;
        // The capsule moves with the selection at once, as the source list's
        // does, and never fades.
        _capsule.actions = @{@"hidden": NSNull.null, @"frame": NSNull.null, @"bounds": NSNull.null,
                             @"position": NSNull.null, @"backgroundColor": NSNull.null};
        [self.layer insertSublayer:_capsule atIndex:0];
    }
    _capsule.hidden = NO;
    _capsule.frame = NSInsetRect(self.bounds, 10, 0);
    NSColor *fill = !self.emphasized && self.unemphasizedFillColor ? self.unemphasizedFillColor : accent;
    // A dynamic color resolves against the row's appearance, never the app's.
    [self.effectiveAppearance performAsCurrentDrawingAppearance:^{
        self->_capsule.backgroundColor = fill.CGColor;
    }];
}

@end

@implementation VibeAccentCellView {
    BOOL _onCapsule;
}

- (void)setDimmed:(BOOL)dimmed {
    if (dimmed != _dimmed) {
        _dimmed = dimmed;
        [self updateAccentColors];
    }
}

// TRAP: a label's new text color can stay undrawn, as a black name stayed on
// a row that lost the selection over a light accent, such as Graphite. A
// redraw or a layout of the label did not draw it. The background style,
// which the cell passes to its label, does. So every change goes through it,
// even when the style is the same.
- (void)updateAccentColors {
    NSBackgroundStyle style = self.backgroundStyle;
    [super setBackgroundStyle:style == NSBackgroundStyleNormal ? NSBackgroundStyleEmphasized
                                                               : NSBackgroundStyleNormal];
    self.backgroundStyle = style;
}

- (void)setBackgroundStyle:(NSBackgroundStyle)backgroundStyle {
    [super setBackgroundStyle:backgroundStyle];
    [self applyAccentColors];
}

- (void)applyAccentColors {
    VibeAccentRowView *row = [self.superview isKindOfClass:VibeAccentRowView.class]
            ? (VibeAccentRowView *)self.superview : nil;
    NSColor *accent = row.accentColor;
    BOOL onCapsule = accent && row.selected && row.emphasized;
    NSColor *text = self.dimmed ? NSColor.tertiaryLabelColor : NSColor.labelColor;
    NSColor *icon = accent;
    if (!accent && self.backgroundStyle == NSBackgroundStyleEmphasized) {
        icon = NSColor.whiteColor;
    }
    if (self.dimmed) {
        icon = nil;
    } else if (onCapsule) {
        text = icon = VibeContrastingTextColor(accent);
    }
    NSTextField *label = self.textField;
    if (![label.textColor isEqual:text]) {
        label.textColor = text;
    }
    if (self.imageView.contentTintColor != icon && ![self.imageView.contentTintColor isEqual:icon]) {
        self.imageView.contentTintColor = icon;
    }
    // The capsule changes how the name draws even when its color doesn't,
    // as a selected name draws bolder, so both redraw when it comes or goes.
    if (onCapsule != _onCapsule) {
        _onCapsule = onCapsule;
        label.needsDisplay = YES;
        self.imageView.needsDisplay = YES;
    }
}

@end
