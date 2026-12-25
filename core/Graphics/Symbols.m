//
//  Symbols.m
//  vibe-libs
//

#import "Symbols.h"

#if TARGET_OS_OSX
#import <AppKit/AppKit.h>
#else
#import <UIKit/UIKit.h>
#endif

NSString *const kVibeWaveformSymbolName = @"vibe.waveform";

// Names the bundle this code is linked into: the app, or a test bundle that
// runs with no app, whose main bundle is the test runner.
@interface VibeSymbolsHome : NSObject
@end

@implementation VibeSymbolsHome
@end

VibeImage *VibeSymbolImageNamed(NSString *name) {
    // Only the "vibe." names look in the catalogs, so a typed name never finds
    // an app's plain image, such as its icon.
    BOOL custom = [name hasPrefix:@"vibe."];
#if TARGET_OS_OSX
    if (!custom) {
        return [NSImage imageWithSystemSymbolName:name accessibilityDescription:nil];
    }
    return [NSImage imageNamed:name] ?: [[NSBundle bundleForClass:VibeSymbolsHome.class] imageForResource:name];
#else
    if (!custom) {
        return [UIImage systemImageNamed:name];
    }
    return [UIImage imageNamed:name inBundle:[NSBundle bundleForClass:VibeSymbolsHome.class] withConfiguration:nil];
#endif
}

static NSString *placeholderSymbolName;

void VibeSetPlaceholderSymbolName(NSString *name) {
    placeholderSymbolName = [name copy];
}

NSString *VibePlaceholderSymbolName(void) {
    // Looked up here and not in the setter, which runs at launch.
    NSString *name = placeholderSymbolName;
    return name && VibeSymbolImageNamed(name) ? name : kVibeWaveformSymbolName;
}
