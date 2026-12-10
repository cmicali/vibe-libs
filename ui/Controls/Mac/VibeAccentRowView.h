//
//  VibeAccentRowView.h
//  vibe-libs
//

#import <Cocoa/Cocoa.h>

NS_ASSUME_NONNULL_BEGIN

// A source-list row that draws its selection as a capsule in an app's own
// accent, where the source list draws its own. Its table's
// selectionHighlightStyle must be None while an accent is set. It re-colors
// each VibeAccentCellView in it.
@interface VibeAccentRowView : NSTableRowView

// Nil draws the table's own selection. Set, the cells get the normal
// background style, so they choose their own colors.
@property (nullable, strong, nonatomic) NSColor *accentColor;

// The capsule's fill while the row is not emphasized. Nil keeps the accent.
@property (nullable, strong, nonatomic) NSColor *unemphasizedFillColor;

// Runs on every change to the selection, the emphasis, the accent, the
// layout, or the appearance, and re-colors the row's cells.
- (void)updateAccent;

@end

// A row's cell, whose name and icon take their colors from its
// VibeAccentRowView. With an accent, the icon takes the accent, and on the
// emphasized capsule the name and the icon turn black or white by the
// accent's lightness. With no accent, the name is the label color, and the
// icon turns white on the table's emphasized selection. A dimmed cell's name
// is the tertiary label color, and its icon keeps its own.
@interface VibeAccentCellView : NSTableCellView

@property (nonatomic) BOOL dimmed;

// Re-colors the cell, through its background style, which draws a new
// color where a redraw doesn't. Its row runs it when the cell joins, and
// the cell when it dims.
- (void)updateAccentColors;

@end

NS_ASSUME_NONNULL_END
