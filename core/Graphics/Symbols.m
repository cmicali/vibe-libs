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

VibeImage *VibeSymbolImageNamed(NSString *name) {
    // Only the "vibe." names look in the catalogs, so a typed name never finds
    // an app's plain image, such as its icon.
    BOOL custom = [name hasPrefix:@"vibe."];
#if TARGET_OS_OSX
    // imageNamed: hands out one shared image, which a caller may resize.
    return custom ? [[NSImage imageNamed:name] copy] : [NSImage imageWithSystemSymbolName:name accessibilityDescription:nil];
#else
    return custom ? [UIImage imageNamed:name] : [UIImage systemImageNamed:name];
#endif
}
