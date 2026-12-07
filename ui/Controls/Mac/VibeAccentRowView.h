//
//  VibeAccentRowView.h
//  vibe-libs
//

#import <Cocoa/Cocoa.h>

NS_ASSUME_NONNULL_BEGIN

// A source-list row that draws its selection as a capsule in an app's own
// accent, where the source list draws its own. Its table's
// selectionHighlightStyle must be None while an accent is set.
@interface VibeAccentRowView : NSTableRowView

// Nil draws the table's own selection. Set, the cells get the normal
// background style, so they choose their own colors.
@property (nullable, strong, nonatomic) NSColor *accentColor;

// The capsule's fill while the row is not emphasized. Nil keeps the accent.
@property (nullable, strong, nonatomic) NSColor *unemphasizedFillColor;

// Runs on every change to the selection, the emphasis, the accent, the
// layout, or the appearance. A subclass re-colors its cells here, after super.
- (void)updateAccent;

@end

NS_ASSUME_NONNULL_END
