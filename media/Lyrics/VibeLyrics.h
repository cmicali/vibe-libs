//
//  VibeLyrics.h
//  vibe-libs
//
//  A song's lyrics, as plain values made once and never changed, so they cross
//  threads freely. Times are song seconds. NAN means no time.
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

// The word times of one line as written, which every repeat of the line
// shares. Each offset counts from the line's own start.
@interface VibeLyricsWords : NSObject

@property (nonatomic, readonly) NSUInteger count;
// The time after the last word, which ends it, or NAN.
@property (nonatomic, readonly) NSTimeInterval closingOffset;

// Copies count offsets and ranges. Each range is the word's place in its
// line's text.
- (instancetype)initWithOffsets:(const NSTimeInterval *)offsets
                         ranges:(const NSRange *)ranges
                          count:(NSUInteger)count
                  closingOffset:(NSTimeInterval)closingOffset NS_DESIGNATED_INITIALIZER;
- (instancetype)init NS_UNAVAILABLE;
+ (instancetype)new NS_UNAVAILABLE;

- (NSTimeInterval)offsetAtIndex:(NSUInteger)index;
- (NSRange)rangeAtIndex:(NSUInteger)index;

@end

// How closely lyrics follow the song, from least to most.
typedef NS_ENUM(NSInteger, VibeLyricsTiming) {
    VibeLyricsTimingNone,
    VibeLyricsTimingLines,
    VibeLyricsTimingWords,
};

// One line on screen. A line with a time and no text marks a gap.
@interface VibeLyricsLine : NSObject

// Shared by every repeat of the line.
@property (nonatomic, copy, readonly) NSString *text;
// When the line starts, with the file's offset applied, so it may be below
// 0. NAN in plain lyrics.
@property (nonatomic, readonly) NSTimeInterval time;
// nil for a line with no word times. Shared by every repeat of the line.
@property (nonatomic, readonly, nullable) VibeLyricsWords *words;

- (instancetype)initWithText:(NSString *)text
                        time:(NSTimeInterval)time
                       words:(nullable VibeLyricsWords *)words NS_DESIGNATED_INITIALIZER;
- (instancetype)init NS_UNAVAILABLE;
+ (instancetype)new NS_UNAVAILABLE;

@end

@interface VibeLyrics : NSObject

// The file's ID tags, nil or NAN when absent.
@property (nonatomic, copy, readonly, nullable) NSString *title;
@property (nonatomic, copy, readonly, nullable) NSString *artist;
@property (nonatomic, copy, readonly, nullable) NSString *album;
@property (nonatomic, readonly) NSTimeInterval length;

// Synced lines are sorted by time. Plain lines are in file order.
@property (nonatomic, copy, readonly) NSArray<VibeLyricsLine *> *lines;
// YES when the lines have times.
@property (nonatomic, readonly, getter=isSynced) BOOL synced;
// Words when any line lights word by word, so an app can choose between two
// texts of one song.
@property (nonatomic, readonly) VibeLyricsTiming timing;

// lines are all timed and sorted by time, or all untimed.
- (instancetype)initWithLines:(NSArray<VibeLyricsLine *> *)lines
                        title:(nullable NSString *)title
                       artist:(nullable NSString *)artist
                        album:(nullable NSString *)album
                       length:(NSTimeInterval)length NS_DESIGNATED_INITIALIZER;
- (instancetype)init NS_UNAVAILABLE;
+ (instancetype)new NS_UNAVAILABLE;

// The line that is lit at time: the last one starting at or before it.
// NSNotFound before the first line and in plain lyrics.
- (NSUInteger)lineIndexAtTime:(NSTimeInterval)time;

// The rules below take the player's duration, 0 or less when it is unknown.
// They are VibeLyricsTimingRules.h's, for one line of these lyrics.

// When the line at index stops lighting: the next strictly later line's
// start, else the duration when it comes after the line's start, else NAN.
- (NSTimeInterval)endOfLineAtIndex:(NSUInteger)index duration:(NSTimeInterval)duration;

// YES when the line at index lights word by word. NO when it lights whole:
// it has no words, or its word times go backwards, fall outside the line, or
// come after its closing time.
- (BOOL)lightsWordByWordAtIndex:(NSUInteger)index duration:(NSTimeInterval)duration;

// When word starts in the line at index.
- (NSTimeInterval)startOfWord:(NSUInteger)word inLineAtIndex:(NSUInteger)index;

// When word stops lighting in the line at index: the next word's start, else
// the closing time, else the line's end, else the word's own start. Never
// after the line's end.
- (NSTimeInterval)endOfWord:(NSUInteger)word inLineAtIndex:(NSUInteger)index duration:(NSTimeInterval)duration;

@end

NS_ASSUME_NONNULL_END
