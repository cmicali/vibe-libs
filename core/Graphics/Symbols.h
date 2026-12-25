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

// The symbol drawn where a song has no art or a folder has no music. It is
// kVibeWaveformSymbolName unless the app names another: Apple's, or a "vibe."
// one from the app's catalogs. Main thread only. Set it once at launch, before
// any row draws, because the tiles are drawn together and kept. A name
// VibeSymbolImageNamed doesn't find gives the default. A file's tile shows the
// named symbol too, and Apple's waveform when the app names none.
FOUNDATION_EXPORT void VibeSetPlaceholderSymbolName(NSString *name);
FOUNDATION_EXPORT NSString *VibePlaceholderSymbolName(void);

NS_ASSUME_NONNULL_END
