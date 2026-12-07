//
//  VibeAccentRowView.m
//  vibe-libs
//

#import "VibeAccentRowView.h"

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

- (void)updateAccent {
    NSColor *accent = self.accentColor;
    if (!accent || !self.selected) {
        _capsule.hidden = YES;
        return;
    }
    if (!_capsule) {
        self.wantsLayer = YES;
        _capsule = [CALayer layer];
        _capsule.cornerRadius = 8;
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
