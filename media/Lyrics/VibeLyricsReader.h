//
//  VibeLyricsReader.h
//  vibe-libs
//

#import <Foundation/Foundation.h>

@class VibeLyrics;

NS_ASSUME_NONNULL_BEGIN

// The reader's limits. A file over any of them reads as nil. Every repeat of
// a line counts toward the line and word totals.
FOUNDATION_EXPORT const NSUInteger VibeLyricsMaxFileBytes;       // 1 MiB
FOUNDATION_EXPORT const NSUInteger VibeLyricsMaxLineLength;      // UTF-16 units of one line's text
FOUNDATION_EXPORT const NSUInteger VibeLyricsMaxLines;
FOUNDATION_EXPORT const NSUInteger VibeLyricsMaxWordTimes;       // every word time and closing time

// Reads LRC lyrics. It logs nothing, reads no file, and keeps no state, so any
// thread may call it.
@interface VibeLyricsReader : NSObject

// The lyrics in an LRC file's bytes, or nil when they are empty, over a
// limit, or hold no line.
//
// A line takes times as [mm:ss.xx], [mm:ss.xxx], [mm:ss], or [mm:ss:xx], with
// minutes of up to nine digits. A fraction is read to the millisecond. Each
// time before its text makes a line, and lines are sorted by time, in file
// order for equal times. Word times are <mm:ss.xx> before each word. The
// last of the times after the last word is its closing time. The first time written on a line anchors its word times, so each
// repeat keeps their spacing. A time with no text marks a gap. [offset:] is
// in milliseconds, and a positive one moves every line sooner. An ID tag is
// [key:value] alone on a line, with a key of 1 to 10 ASCII letters, digits,
// or #. The ti, ar, al, and length tags are kept. Any other bracketed line,
// such as [Verse 1: Name], is text. A file with no line times keeps its text
// lines as plain lyrics. In a synced file, a line with no time is dropped.
+ (nullable VibeLyrics *)lyricsFromData:(NSData *)data;

// The bytes as text: core/Common's Unicode checks, then a guess among
// GB18030, Shift-JIS, Big5, EUC-KR, and Windows-1252 that decodes the whole
// file and encodes back to the same bytes, then core/Common's single-byte
// fallbacks. nil only for empty data.
+ (nullable NSString *)textFromData:(NSData *)data;

@end

NS_ASSUME_NONNULL_END
