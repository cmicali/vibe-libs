//
//  VibeAccentRowViewTests.m
//  vibe-libs
//

#import <XCTest/XCTest.h>

#import "VibeAccentRowView.h"

@interface CountingAccentRowView : VibeAccentRowView
@property (nonatomic) NSUInteger updates;
@end

@implementation CountingAccentRowView
- (void)updateAccent {
    [super updateAccent];
    self.updates++;
}
@end

@interface VibeAccentRowViewTests : XCTestCase
@end

@implementation VibeAccentRowViewTests {
    CountingAccentRowView *_row;
    NSColor *_accent, *_gray;
}

- (void)setUp {
    [super setUp];
    _row = [[CountingAccentRowView alloc] initWithFrame:NSMakeRect(0, 0, 200, 28)];
    _row.appearance = [NSAppearance appearanceNamed:NSAppearanceNameAqua];
    _accent = [NSColor colorWithSRGBRed:0.6 green:0.2 blue:0.8 alpha:1];
    _gray = [NSColor colorWithSRGBRed:0.5 green:0.5 blue:0.5 alpha:1];
}

- (CALayer *)capsule {
    return _row.layer.sublayers.firstObject;
}

- (void)testNoAccentKeepsTheTablesSelection {
    _row.selected = YES;
    _row.emphasized = YES;
    XCTAssertEqual(_row.interiorBackgroundStyle, NSBackgroundStyleEmphasized);
    XCTAssertTrue(self.capsule == nil || self.capsule.hidden);
}

- (void)testAccentDrawsAnInsetCapsuleOnlyWhenSelected {
    _row.accentColor = _accent;
    XCTAssertEqual(_row.interiorBackgroundStyle, NSBackgroundStyleNormal);
    XCTAssertTrue(self.capsule == nil || self.capsule.hidden);

    _row.emphasized = YES;
    _row.selected = YES;
    XCTAssertFalse(self.capsule.hidden);
    XCTAssertEqual(self.capsule.cornerRadius, 8);
    XCTAssertTrue(NSEqualRects(self.capsule.frame, NSMakeRect(10, 0, 180, 28)));
    XCTAssertTrue(CGColorEqualToColor(self.capsule.backgroundColor, _accent.CGColor));

    _row.selected = NO;
    XCTAssertTrue(self.capsule.hidden);
}

- (void)testUnemphasizedFillReplacesTheAccentOnlyWhileUnemphasized {
    _row.accentColor = _accent;
    _row.unemphasizedFillColor = _gray;
    _row.selected = YES;
    _row.emphasized = NO;
    XCTAssertTrue(CGColorEqualToColor(self.capsule.backgroundColor, _gray.CGColor));
    _row.emphasized = YES;
    XCTAssertTrue(CGColorEqualToColor(self.capsule.backgroundColor, _accent.CGColor));
}

- (void)testClearingTheAccentHidesTheCapsule {
    _row.accentColor = _accent;
    _row.selected = YES;
    XCTAssertFalse(self.capsule.hidden);
    _row.accentColor = nil;
    XCTAssertTrue(self.capsule.hidden);
}

- (void)testEveryChangeRunsTheSubclassHook {
    NSUInteger before = _row.updates;
    _row.accentColor = _accent;
    _row.unemphasizedFillColor = _gray;
    _row.selected = YES;
    _row.emphasized = YES;
    XCTAssertGreaterThanOrEqual(_row.updates, before + 4);
}

@end
