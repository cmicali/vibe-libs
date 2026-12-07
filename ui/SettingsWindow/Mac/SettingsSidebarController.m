//
//  SettingsSidebarController.m
//  vibe-libs
//

#import "SettingsSidebarController.h"
#import "SettingsPaneViewController.h"
#import "SettingsPanesWindowController.h"
#import "SettingsFormViews.h"

static const CGFloat kSidebarSpacerHeight = 12;

// Tinted through backgroundStyle, which the row view pushes on mouse-down;
// tableViewSelectionDidChange: waits for mouse-up. With an app accent, the
// row view sets the colors instead (applyAccent:selected:).
@interface SettingsSidebarCellView : NSTableCellView
@property (nullable, nonatomic) NSColor *accentColor;
- (void)applyAccent:(nullable NSColor *)accent selected:(BOOL)selected;
@end

@implementation SettingsSidebarCellView

- (void)setBackgroundStyle:(NSBackgroundStyle)backgroundStyle {
    [super setBackgroundStyle:backgroundStyle];
    if (self.accentColor) return;
    self.imageView.contentTintColor =
            backgroundStyle == NSBackgroundStyleEmphasized ? NSColor.whiteColor : nil;
}

// Unselected, the icon takes the accent. Selected, the name and the icon are
// black on a light accent and white on a dark one.
- (void)applyAccent:(nullable NSColor *)accent selected:(BOOL)selected {
    BOOL had = self.accentColor != nil;
    self.accentColor = accent;
    if (!accent) {
        if (!had) return;
        self.textField.textColor = NSColor.labelColor;
        self.backgroundStyle = self.backgroundStyle;
        return;
    }
    NSColor *text = NSColor.labelColor;
    NSColor *icon = accent;
    if (selected) {
        NSColor *gray = [accent colorUsingColorSpace:NSColorSpace.genericGamma22GrayColorSpace];
        text = gray.whiteComponent > 0.46 ? NSColor.blackColor : NSColor.whiteColor;
        icon = text;
    }
    if (![self.textField.textColor isEqual:text]) self.textField.textColor = text;
    if (![self.imageView.contentTintColor isEqual:icon] && self.imageView.contentTintColor != icon) {
        self.imageView.contentTintColor = icon;
    }
}

@end

// With an app accent, the table draws no selection of its own; this row
// draws the accent's capsule where the source list draws its own.
@interface SettingsSidebarRowView : SettingsAccentRowView
@property (nullable, nonatomic) NSColor *accentColor;
@end

@implementation SettingsSidebarRowView {
    CALayer *_highlight;
}

- (void)setAccentColor:(nullable NSColor *)accentColor {
    _accentColor = accentColor;
    self.needsLayout = YES;
    [self updateHighlight];
}

- (NSBackgroundStyle)interiorBackgroundStyle {
    return self.accentColor ? NSBackgroundStyleNormal : [super interiorBackgroundStyle];
}

- (void)layout {
    [super layout];
    [self updateHighlight];
}

- (void)setSelected:(BOOL)selected {
    [super setSelected:selected];
    [self updateHighlight];
}

- (void)viewDidChangeEffectiveAppearance {
    [super viewDidChangeEffectiveAppearance];
    [self updateHighlight];
}

- (void)didAddSubview:(NSView *)subview {
    [super didAddSubview:subview];
    [self updateHighlight];
}

- (void)updateHighlight {
    NSColor *accent = self.accentColor;
    for (NSView *view in self.subviews) {
        if ([view isKindOfClass:SettingsSidebarCellView.class]) {
            [(SettingsSidebarCellView *)view applyAccent:accent selected:self.selected];
        }
    }
    if (!accent || !self.selected) {
        _highlight.hidden = YES;
        return;
    }
    if (!_highlight) {
        self.wantsLayer = YES;
        _highlight = [CALayer layer];
        _highlight.cornerRadius = 8;
        [self.layer insertSublayer:_highlight atIndex:0];
    }
    _highlight.hidden = NO;
    _highlight.frame = NSInsetRect(self.bounds, 10, 0);
    [self.effectiveAppearance performAsCurrentDrawingAppearance:^{
        self->_highlight.backgroundColor = accent.CGColor;
    }];
}

@end

@implementation SettingsSidebarController {
    NSString *_searchPlaceholder, *_noResultsText;
    NSTableView *_tableView;
    NSSearchField *_searchField;
    NSTextField *_noResultsLabel;
    // A tab item per row, NSNull for a group's spacer. Rows come from the tab
    // controller's items, so the two cannot drift.
    NSArray *_rows;
    // TRAP: the reload and reselection post selection changes; treated as the
    // user's, one would switch panes under the search being typed.
    BOOL _reloadingRows;
    NSTableViewSelectionHighlightStyle _standardHighlightStyle;
}

- (instancetype)initWithSearchPlaceholder:(NSString *)placeholder noResultsText:(NSString *)noResultsText {
    self = [super initWithNibName:nil bundle:nil];
    if (self) {
        _searchPlaceholder = [placeholder copy];
        _noResultsText = [noResultsText copy];
        _groupStartIdentifiers = [NSSet set];
    }
    return self;
}

- (NSTableView *)tableView {
    (void)self.view;
    return _tableView;
}

- (NSSearchField *)searchField {
    (void)self.view;
    return _searchField;
}

- (void)loadView {
    NSTableView *table = [[NSTableView alloc] initWithFrame:NSZeroRect];
    table.style = NSTableViewStyleSourceList;
    table.headerView = nil;
    table.rowHeight = 28;
    table.allowsEmptySelection = YES;
    table.allowsMultipleSelection = NO;
    table.focusRingType = NSFocusRingTypeNone;
    [table addTableColumn:[[NSTableColumn alloc] initWithIdentifier:@"pane"]];
    table.dataSource = self;
    table.delegate = self;
    table.target = self;
    table.action = @selector(sidebarClicked:);
    _tableView = table;
    _standardHighlightStyle = table.selectionHighlightStyle;
    if (_accentColor) table.selectionHighlightStyle = NSTableViewSelectionHighlightStyleNone;

    NSScrollView *scroll = [[NSScrollView alloc] initWithFrame:NSZeroRect];
    scroll.translatesAutoresizingMaskIntoConstraints = NO;
    scroll.documentView = table;
    scroll.hasVerticalScroller = YES;
    scroll.autohidesScrollers = YES;
    scroll.drawsBackground = NO;

    _searchField = [[NSSearchField alloc] initWithFrame:NSZeroRect];
    _searchField.translatesAutoresizingMaskIntoConstraints = NO;
    _searchField.placeholderString = _searchPlaceholder;
    _searchField.delegate = self;
    _searchField.target = self;
    _searchField.action = @selector(searchChanged:);
    _searchField.sendsSearchStringImmediately = YES;

    _noResultsLabel = [NSTextField labelWithString:_noResultsText];
    _noResultsLabel.translatesAutoresizingMaskIntoConstraints = NO;
    _noResultsLabel.textColor = NSColor.secondaryLabelColor;
    _noResultsLabel.hidden = YES;

    NSView *view = [[NSView alloc] initWithFrame:NSZeroRect];
    [view addSubview:_searchField];
    [view addSubview:scroll];
    [view addSubview:_noResultsLabel];
    [NSLayoutConstraint activateConstraints:@[
        [_searchField.topAnchor constraintEqualToAnchor:view.safeAreaLayoutGuide.topAnchor constant:8],
        [_searchField.leadingAnchor constraintEqualToAnchor:view.leadingAnchor constant:10],
        [_searchField.trailingAnchor constraintEqualToAnchor:view.trailingAnchor constant:-10],
        [scroll.topAnchor constraintEqualToAnchor:_searchField.bottomAnchor constant:8],
        [scroll.leadingAnchor constraintEqualToAnchor:view.leadingAnchor],
        [scroll.trailingAnchor constraintEqualToAnchor:view.trailingAnchor],
        [scroll.bottomAnchor constraintEqualToAnchor:view.bottomAnchor],
        [_noResultsLabel.topAnchor constraintEqualToAnchor:_searchField.bottomAnchor constant:16],
        [_noResultsLabel.centerXAnchor constraintEqualToAnchor:view.centerXAnchor],
    ]];
    self.view = view;
    [self reloadRows];
}

#pragma mark Rows

- (NSString *)query {
    return [_searchField.stringValue stringByTrimmingCharactersInSet:
            NSCharacterSet.whitespaceAndNewlineCharacterSet];
}

- (void)reloadRows {
    NSString *query = [self query];
    NSMutableArray *rows = [NSMutableArray array];
    NSSet<NSString *> *groupStarts = self.groupStartIdentifiers;
    for (NSTabViewItem *item in self.tabs.tabViewItems) {
        if (query.length) {
            SettingsPaneViewController *pane = (SettingsPaneViewController *)item.viewController;
            if ([pane isKindOfClass:SettingsPaneViewController.class] && [pane matchesSearch:query]) {
                [rows addObject:item];
            }
            continue;
        }
        if (rows.count && [groupStarts containsObject:item.identifier]) {
            [rows addObject:NSNull.null];
        }
        [rows addObject:item];
    }
    _rows = rows;
    _noResultsLabel.hidden = query.length == 0 || rows.count > 0;
    _reloadingRows = YES;
    [_tableView reloadData];
    [self selectRowForTabItem:self.tabs.tabView.selectedTabViewItem];
    _reloadingRows = NO;
}

- (void)selectRowForTabItem:(NSTabViewItem *)item {
    NSUInteger row = item ? [_rows indexOfObjectIdenticalTo:item] : NSNotFound;
    if (row == NSNotFound) {
        [_tableView deselectAll:nil];
    } else if (_tableView.selectedRow != (NSInteger)row) {
        [_tableView selectRowIndexes:[NSIndexSet indexSetWithIndex:row] byExtendingSelection:NO];
    }
}

// Typing narrows the list; the pane on screen stays unless it no longer
// matches, when the first match takes over so its rows can show the hits.
- (void)searchChanged:(id)sender {
    [self reloadRows];
    NSString *query = [self query];
    if (query.length && _tableView.selectedRow < 0 && _rows.count) {
        [self.tabs.tabView selectTabViewItem:_rows.firstObject];
    }
    for (NSTabViewItem *item in self.tabs.tabViewItems) {
        SettingsPaneViewController *pane = (SettingsPaneViewController *)item.viewController;
        if ([pane isKindOfClass:SettingsPaneViewController.class]) {
            [pane setSearchHighlight:query.length ? query : nil];
        }
    }
}

- (NSArray<NSString *> *)visiblePaneIdentifiers {
    NSMutableArray<NSString *> *identifiers = [NSMutableArray array];
    for (id row in _rows) {
        if (row != NSNull.null) {
            [identifiers addObject:((NSTabViewItem *)row).identifier];
        }
    }
    return identifiers;
}

- (NSInteger)numberOfRowsInTableView:(NSTableView *)tableView {
    return (NSInteger)_rows.count;
}

- (CGFloat)tableView:(NSTableView *)tableView heightOfRow:(NSInteger)row {
    return _rows[(NSUInteger)row] == NSNull.null ? kSidebarSpacerHeight : tableView.rowHeight;
}

- (BOOL)tableView:(NSTableView *)tableView shouldSelectRow:(NSInteger)row {
    return _rows[(NSUInteger)row] != NSNull.null;
}

- (NSView *)tableView:(NSTableView *)tableView viewForTableColumn:(NSTableColumn *)tableColumn row:(NSInteger)row {
    if (_rows[(NSUInteger)row] == NSNull.null) {
        return nil;
    }
    SettingsSidebarCellView *cell = [tableView makeViewWithIdentifier:@"pane" owner:nil];
    if (!cell) {
        cell = [[SettingsSidebarCellView alloc] initWithFrame:NSZeroRect];
        cell.identifier = @"pane";
        NSImageView *icon = [[NSImageView alloc] initWithFrame:NSZeroRect];
        icon.translatesAutoresizingMaskIntoConstraints = NO;
        NSTextField *label = [NSTextField labelWithString:@""];
        label.translatesAutoresizingMaskIntoConstraints = NO;
        label.font = [NSFont systemFontOfSize:13];
        label.lineBreakMode = NSLineBreakByTruncatingTail;
        [cell addSubview:icon];
        [cell addSubview:label];
        cell.imageView = icon;
        cell.textField = label;
        [NSLayoutConstraint activateConstraints:@[
            [icon.leadingAnchor constraintEqualToAnchor:cell.leadingAnchor constant:2],
            [icon.centerYAnchor constraintEqualToAnchor:cell.centerYAnchor],
            [icon.widthAnchor constraintEqualToConstant:20],
            [label.leadingAnchor constraintEqualToAnchor:icon.trailingAnchor constant:6],
            [label.trailingAnchor constraintLessThanOrEqualToAnchor:cell.trailingAnchor constant:-4],
            [label.centerYAnchor constraintEqualToAnchor:cell.centerYAnchor],
        ]];
    }
    NSTabViewItem *item = _rows[(NSUInteger)row];
    cell.imageView.image = item.image;
    cell.textField.stringValue = item.label ?: @"";
    return cell;
}

- (NSTableRowView *)tableView:(NSTableView *)tableView rowViewForRow:(NSInteger)row {
    SettingsSidebarRowView *view = [SettingsSidebarRowView new];
    view.accentColor = self.accentColor;
    return view;
}

// TRAP: no reloadData, which would move the selection; the rows on screen
// take the accent in place.
- (void)setAccentColor:(nullable NSColor *)accentColor {
    if (accentColor == _accentColor || [accentColor isEqual:_accentColor]) return;
    _accentColor = [accentColor copy];
    if (!_tableView) return;
    _tableView.selectionHighlightStyle =
            _accentColor ? NSTableViewSelectionHighlightStyleNone : _standardHighlightStyle;
    [_tableView enumerateAvailableRowViewsUsingBlock:^(NSTableRowView *rowView, NSInteger row) {
        if ([rowView isKindOfClass:SettingsSidebarRowView.class]) {
            ((SettingsSidebarRowView *)rowView).accentColor = self->_accentColor;
        }
    }];
}

- (void)tableViewSelectionDidChange:(NSNotification *)notification {
    if (_reloadingRows) {
        return;
    }
    NSInteger row = _tableView.selectedRow;
    if (row < 0) {
        // A click below the rows; the pane on screen keeps its row.
        [self selectRowForTabItem:self.tabs.tabView.selectedTabViewItem];
        return;
    }
    NSTabViewItem *item = _rows[(NSUInteger)row];
    if (item != self.tabs.tabView.selectedTabViewItem) {
        [self.tabs.tabView selectTabViewItem:item];
    }
}

- (void)sidebarClicked:(NSTableView *)sender {
    NSInteger row = sender.clickedRow;
    if (row < 0 || _rows[(NSUInteger)row] != self.tabs.tabView.selectedTabViewItem) {
        return;
    }
    // Clicking the selected row does not post a selection change.
    SettingsPanesWindowController *controller =
            (SettingsPanesWindowController *)self.view.window.windowController;
    [controller paneWillBecomeSelected:_rows[(NSUInteger)row]];
}

@end
