//
//  VibeLyricsTTML.h
//  vibe-libs
//
//  TTML, as Apple Music and others write lyrics in it. Private to the piece.
//

#import <Foundation/Foundation.h>

@class VibeLyricsBuilder;

NS_ASSUME_NONNULL_BEGIN

// YES when the text opens as XML and holds a tt element near its start.
FOUNDATION_EXPORT BOOL VibeLyricsTextIsTTML(NSString *text);

// Adds each p as a line, with each timed span in it as a word. Times count
// from the song's start, as lyrics files write them. A span whose role is
// background vocals, a translation, or a romanization is left out, and so is
// ruby text. A damaged file keeps the lines before the
// damage. NO over a limit. No entity outside the text
// is ever fetched.
FOUNDATION_EXPORT BOOL VibeLyricsReadTTML(NSString *text, VibeLyricsBuilder *builder);

NS_ASSUME_NONNULL_END
