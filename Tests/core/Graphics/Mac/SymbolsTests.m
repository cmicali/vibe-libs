#import <XCTest/XCTest.h>
#import <AppKit/AppKit.h>
#import "NSImage+Util.h"
#import "Symbols.h"

@interface SymbolsTests : XCTestCase
@end

@implementation SymbolsTests

// The catalog lands in the test bundle, not the runner's main bundle, so this
// also checks that the loader looks in the bundle its code is linked into.
- (NSImage *)waveform {
    return VibeSymbolImageNamed(kVibeWaveformSymbolName);
}

- (void)testWaveformIsASymbolThatSizesLikeTheSystemOnes {
    NSImage *waveform = self.waveform;
    XCTAssertNotNil(waveform, @"the catalog compiled the symbol");
    XCTAssertTrue(waveform.template);
    NSImage *small = [waveform imageWithSymbolConfiguration:[NSImageSymbolConfiguration configurationWithPointSize:13
                                                                                                           weight:NSFontWeightRegular]];
    NSImage *large = [waveform imageWithSymbolConfiguration:[NSImageSymbolConfiguration configurationWithPointSize:48
                                                                                                           weight:NSFontWeightRegular]];
    XCTAssertNotNil(small);
    XCTAssertGreaterThan(large.size.height, small.size.height * 3, @"a point size scales it");
    XCTAssertGreaterThan(large.size.width, large.size.height, @"wider than tall, as the icon's bars are");
    NSImage *note = [[NSImage imageWithSystemSymbolName:@"music.note" accessibilityDescription:nil]
            imageWithSymbolConfiguration:[NSImageSymbolConfiguration configurationWithPointSize:48
                                                                                         weight:NSFontWeightRegular]];
    XCTAssertEqualWithAccuracy(large.size.height, note.size.height, note.size.height * 0.3,
                               @"about as tall as the note it replaces");
}

- (void)testSystemNamesStillComeFromTheSystem {
    XCTAssertNotNil(VibeSymbolImageNamed(@"music.note"));
    XCTAssertNil(VibeSymbolImageNamed(@"no.such.symbol"));
    XCTAssertNil(VibeSymbolImageNamed(@"vibe.no.such.symbol"));
    XCTAssertEqualObjects([NSImage availableSymbolName:@"no.such.symbol" fallback:@"music.note"], @"music.note");
}

- (void)testTypedNamesNeverFindAPlainImage {
    // NSImage knows this name, but it is not a symbol, nor a "vibe." one.
    XCTAssertNil(VibeSymbolImageNamed(NSImageNameFolder));
}

- (void)testThePlaceholderIsTheWaveformUntilTheAppNamesAnother {
    [self addTeardownBlock:^{ VibeSetPlaceholderSymbolName(kVibeWaveformSymbolName); }];
    XCTAssertEqualObjects(VibePlaceholderSymbolName(), kVibeWaveformSymbolName);
    VibeSetPlaceholderSymbolName(@"music.note");
    XCTAssertEqualObjects(VibePlaceholderSymbolName(), @"music.note");
}

- (void)testAPlaceholderNothingHasLeavesTheWaveform {
    [self addTeardownBlock:^{ VibeSetPlaceholderSymbolName(kVibeWaveformSymbolName); }];
    for (NSString *name in @[@"no.such.symbol", @"vibe.no.such.symbol", NSImageNameFolder, @""]) {
        // Named first, so a missing name is seen to undo it.
        VibeSetPlaceholderSymbolName(@"music.note");
        VibeSetPlaceholderSymbolName(name);
        XCTAssertEqualObjects(VibePlaceholderSymbolName(), kVibeWaveformSymbolName, @"%@", name);
        XCTAssertNotNil(VibeSymbolImageNamed(VibePlaceholderSymbolName()), @"%@ blanks no tile", name);
    }
}

@end
