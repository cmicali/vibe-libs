//
//  VibeLyricsBuilder.h
//  vibe-libs
//
//  Gathers the lines a format's reader finds, and makes the lyrics of them.
//  Private to the piece.
//

#import <Foundation/Foundation.h>

@class VibeLyrics;

NS_ASSUME_NONNULL_BEGIN

// One word time as written, and where its word starts in the line's text.
typedef struct {
    int64_t milliseconds;
    NSUInteger at;
} VibeLyricsWordTime;

// The end of a line whose format gives none.
static const int64_t VibeLyricsNoEnd = -1;

// Adds a word to words. previousEnd is when the word before it stops, or
// INT64_MAX. A pause between them is a word with no text, as LRC writes one.
static inline void VibeLyricsAppendWord(NSMutableData *words, VibeLyricsWordTime word, int64_t previousEnd) {
    if (previousEnd < word.milliseconds) {
        VibeLyricsWordTime pause = {previousEnd, word.at};
        [words appendBytes:&pause length:sizeof pause];
    }
    [words appendBytes:&word length:sizeof word];
}

@interface VibeLyricsBuilder : NSObject

@property (nonatomic, copy, nullable) NSString *title;
@property (nonatomic, copy, nullable) NSString *artist;
@property (nonatomic, copy, nullable) NSString *album;
// In seconds, NAN until set.
@property (nonatomic) NSTimeInterval length;
// In milliseconds. A positive one moves every line sooner.
@property (nonatomic) int64_t offset;
// How many control characters the lines held, each kept as a space. Line
// breaks are not counted.
@property (nonatomic, readonly) NSUInteger controlCount;

// Adds one line at each of starts, with its text trimmed. Word times are in
// the text's order, and the first of starts anchors them. Those with only
// space after them close the last word, and the last of them is the closing
// time. end is when the line stops, or VibeLyricsNoEnd. NO when a limit is
// passed, and the reader then gives up.
- (BOOL)addText:(const unichar *)text
         length:(NSUInteger)length
          words:(nullable const VibeLyricsWordTime *)words
      wordCount:(NSUInteger)wordCount
         starts:(const int64_t *)starts
     startCount:(NSUInteger)startCount
            end:(int64_t)end;

// Adds a line with no time, for lyrics that turn out to have none. Its
// limits count only then.
- (void)addPlainText:(const unichar *)text length:(NSUInteger)length;

// The lines sorted by time, in the order they were added for equal times,
// with a gap after each stretch whose end is given and is
// VibeLyricsGapMilliseconds or more before the next line. With no timed line,
// the plain ones, less the blank ones at each end. nil for no line, or over a
// limit.
- (nullable VibeLyrics *)lyrics;

@end

NS_ASSUME_NONNULL_END
