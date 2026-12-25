//
//  FileRow.h
//  vibe-libs
//
//  The pieces file and track rows share: the menu action, the not-downloaded
//  mark, the file tile, the icon slot, the opening spinner and the viewport
//  test.
//

#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

UIAction *VibeMenuAction(NSString *title, NSString *symbol, void (^handler)(void));
// The accessory of a row whose file is not downloaded.
UIView *VibeNotDownloadedMark(void);
// File-list rows reserve this width for either art or a tile.
static const CGFloat kVibeFileTileSide = 40;
static const CGFloat kVibeFileTileCornerRadius = 8;
// A row's icon where it has no art: the placeholder symbol (Symbols.h) if the
// app names one, else Apple's waveform. A CUE sheet or an M3U has a note list.
UIImage *VibeFileTileImage(BOOL playlist);
// A song's art where it has none, in a track row and the strip: the
// placeholder symbol (Symbols.h) on the same fill.
UIImage *VibeSongTileImage(void);

@interface UIListContentConfiguration (VibeFileRow)

// Two lines, cut in the middle, secondary line in the secondary color.
- (void)vibeApplyFileNameStyle;

// A list row's icon slot: the folder glyph, else the art, else the file or
// playlist tile, at the tile's size and reserved in every row.
- (void)vibeApplyFileIconForFolder:(BOOL)folder playlist:(BOOL)playlist art:(nullable UIImage *)art;

@end

@interface UITableViewCell (VibeFileRow)

// Installs content, with a spinner in the icon slot while the open the row
// asked for runs. Every configuration of such a row goes through here, so a
// reused cell loses the spinner.
- (void)vibeApplyRowContent:(UIListContentConfiguration *)content opening:(BOOL)opening;

// Inside the table's viewport and the window: window attachment alone also
// counts the cells UIKit prepares beyond the screen.
- (BOOL)vibeIsInViewportOfTableView:(UITableView *)tableView;

@end

NS_ASSUME_NONNULL_END
