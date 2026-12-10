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

- (VibeAccentCellView *)addCell {
    VibeAccentCellView *cell = [[VibeAccentCellView alloc] initWithFrame:_row.bounds];
    NSTextField *name = [NSTextField labelWithString:@"Name"];
    NSImageView *icon = [[NSImageView alloc] init];
    [cell addSubview:name];
    [cell addSubview:icon];
    cell.textField = name;
    cell.imageView = icon;
    [_row addSubview:cell];
    return cell;
}

// A light accent, as Graphite is: its selected name is black, and the name
// leaves black behind when the selection moves on.
- (void)testTheNameFollowsTheSelectionOnALightAccent {
    NSColor *light = [NSColor colorWithSRGBRed:0.8 green:0.8 blue:0.82 alpha:1];
    _row.accentColor = light;
    _row.emphasized = YES;
    VibeAccentCellView *cell = [self addCell];
    XCTAssertEqualObjects(cell.textField.textColor, NSColor.labelColor);
    XCTAssertEqualObjects(cell.imageView.contentTintColor, light);

    _row.selected = YES;
    XCTAssertEqualObjects(cell.textField.textColor, NSColor.blackColor);
    XCTAssertEqualObjects(cell.imageView.contentTintColor, NSColor.blackColor);

    _row.selected = NO;
    XCTAssertEqualObjects(cell.textField.textColor, NSColor.labelColor);
    XCTAssertEqualObjects(cell.imageView.contentTintColor, light);
}

- (void)testTheNameContrastsOnlyOnTheEmphasizedCapsule {
    _row.accentColor = _accent;
    _row.selected = YES;
    _row.emphasized = NO;
    VibeAccentCellView *cell = [self addCell];
    XCTAssertEqualObjects(cell.textField.textColor, NSColor.labelColor);
    _row.emphasized = YES;
    XCTAssertEqualObjects(cell.textField.textColor, NSColor.whiteColor);
}

- (void)testADimmedCellKeepsTheTertiaryColor {
    _row.accentColor = _accent;
    _row.emphasized = YES;
    _row.selected = YES;
    VibeAccentCellView *cell = [self addCell];
    cell.dimmed = YES;
    XCTAssertEqualObjects(cell.textField.textColor, NSColor.tertiaryLabelColor);
    XCTAssertNil(cell.imageView.contentTintColor);
}

// A reused cell joins with its last row's colors, and takes the new row's.
- (void)testACellJoiningARowTakesItsColors {
    VibeAccentCellView *cell = [self addCell];
    [cell removeFromSuperview];
    cell.textField.textColor = NSColor.blackColor;
    [_row addSubview:cell];
    XCTAssertEqualObjects(cell.textField.textColor, NSColor.labelColor);
}

// Cleared, the table's selection takes over, so the cell gets the row's
// emphasized style and a white icon on it.
- (void)testClearingTheAccentGivesTheCellsTheTablesStyle {
    _row.accentColor = _accent;
    _row.emphasized = YES;
    _row.selected = YES;
    VibeAccentCellView *cell = [self addCell];
    XCTAssertEqual(cell.backgroundStyle, NSBackgroundStyleNormal);
    _row.accentColor = nil;
    XCTAssertEqual(cell.backgroundStyle, NSBackgroundStyleEmphasized);
    XCTAssertEqualObjects(cell.textField.textColor, NSColor.labelColor);
    XCTAssertEqualObjects(cell.imageView.contentTintColor, NSColor.whiteColor);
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
