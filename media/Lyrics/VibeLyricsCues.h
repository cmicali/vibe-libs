//
//  VibeLyricsCues.h
//  vibe-libs
//
//  SRT and WebVTT, whose text comes in cues. Private to the piece.
//

#import <Foundation/Foundation.h>

@class VibeLyricsBuilder;

NS_ASSUME_NONNULL_BEGIN

// YES when the text opens as WebVTT, or with a cue's time, alone or after its
// number, as SRT does.
FOUNDATION_EXPORT BOOL VibeLyricsTextIsCues(const unichar *c, NSUInteger length);

// Adds each cue as a line. Its lines of text are joined by spaces, its tags
// dropped, and WebVTT's times inside a cue kept as word times. NO over a limit.
FOUNDATION_EXPORT BOOL VibeLyricsReadCues(const unichar *c, NSUInteger length, VibeLyricsBuilder *builder);

NS_ASSUME_NONNULL_END
