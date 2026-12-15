//
//  VibeDetentSlider.m
//  vibe-libs
//

#import "VibeDetentSlider.h"

@implementation VibeDetentSlider {
    BOOL _trackingMouse;
}

- (void)mouseDown:(NSEvent *)event {
    if (!self.enabled) return;
    if (event.clickCount == 2) {
        self.doubleValue = self.detentValue;
        [self sendAction:self.action to:self.target];
        return;
    }
    _trackingMouse = YES;
    [super mouseDown:event];
    _trackingMouse = NO;
}

- (BOOL)sendAction:(SEL)action to:(id)target {
    if (_trackingMouse && fabs(self.doubleValue - self.detentValue) < self.detentTolerance) {
        self.doubleValue = self.detentValue;
    }
    return [super sendAction:action to:target];
}

- (void)drawRect:(NSRect)dirtyRect {
    [super drawRect:dirtyRect];
    if (self.maxValue <= self.minValue) {
        return;
    }
    CGFloat knob = ((NSSliderCell *)self.cell).knobThickness;
    CGFloat fraction = (self.detentValue - self.minValue) / (self.maxValue - self.minValue);
    CGFloat x = round(knob / 2 + fraction * (NSWidth(self.bounds) - knob));
    CGFloat midY = NSMidY(self.bounds);
    [[NSColor.secondaryLabelColor colorWithAlphaComponent:0.6] setFill];
    NSRectFillUsingOperation(NSMakeRect(x - 0.5, midY + 5, 1, 4), NSCompositingOperationSourceOver);
    NSRectFillUsingOperation(NSMakeRect(x - 0.5, midY - 9, 1, 4), NSCompositingOperationSourceOver);
}

@end
