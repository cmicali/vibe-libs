//
//  Symbols.h
//  vibe-libs
//
//  Symbols by name, Apple's or this piece's custom ones. A free function
//  because the image class differs per platform.
//

#import <Foundation/Foundation.h>
#import "PlatformTypes.h"

NS_ASSUME_NONNULL_BEGIN

// The waveform from the app icon: nine bars, the last four on the secondary
// layer. It is a custom symbol in Symbols.xcassets, which the app's target
// lists, so it sizes, weighs, and tints like a system symbol.
FOUNDATION_EXPORT NSString *const kVibeWaveformSymbolName;

// A system symbol, or, for a name starting "vibe.", a custom symbol from the
// app's asset catalogs, or from those of the bundle this code is linked into,
// such as a test bundle with no app. nil for a name neither has. A custom symbol is the
// catalog's shared image, so change a configured copy, never this one.
FOUNDATION_EXPORT VibeImage *_Nullable VibeSymbolImageNamed(NSString *name);

NS_ASSUME_NONNULL_END
