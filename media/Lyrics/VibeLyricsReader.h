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

// What the bytes were read as. The names are for logs and debug output.
typedef NS_ENUM(NSInteger, VibeLyricsFormat) {
    // Empty, over a limit, or nothing the reader knows.
    VibeLyricsFormatNone,
    VibeLyricsFormatPlain,
    VibeLyricsFormatLRC,
    VibeLyricsFormatYRC,
    VibeLyricsFormatQRC,
    VibeLyricsFormatKRC,
    // Lyricify Syllable, and Lyricify Lines.
    VibeLyricsFormatLYS,
    VibeLyricsFormatLYL,
    // SRT or WebVTT.
    VibeLyricsFormatCues,
    VibeLyricsFormatTTML,
};
FOUNDATION_EXPORT NSString *VibeLyricsFormatName(VibeLyricsFormat format);

// Reads lyrics as LRC, YRC, QRC, KRC, LYS, LYL, SRT, WebVTT, TTML, and plain
// text. It logs nothing, reads no file, and keeps no state, so any thread may
// call it.
@interface VibeLyricsReader : NSObject

// The lyrics in a file's bytes, or in a tag's, or nil when they are empty,
// broken, over a limit, or hold no line. The bytes alone tell the format, so
// a file's extension doesn't matter. AGENTS.md says what each format holds,
// and what of it is kept.
//
// Lines are sorted by time, in file order for equal times. A positive
// [offset:] moves every line sooner. Where a format gives its lines' ends, 5
// seconds or more with nothing sung is marked as a gap. A file with no line
// times keeps its text lines as plain lyrics. In a synced file, a line with no
// time is dropped. Text that is data, such as XML, JSON, or an encrypted file,
// is never answered as plain lyrics.
+ (nullable VibeLyrics *)lyricsFromData:(NSData *)data;

// The same, with the format met, which is set for a file that gave nil too.
+ (nullable VibeLyrics *)lyricsFromData:(NSData *)data format:(nullable VibeLyricsFormat *)format;

// The bytes as text, from Unicode or an older encoding (AGENTS.md, Text
// decoding). nil only for empty data.
+ (nullable NSString *)textFromData:(NSData *)data;

@end

NS_ASSUME_NONNULL_END
