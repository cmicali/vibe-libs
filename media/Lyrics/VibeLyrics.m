//
//  VibeLyrics.m
//  vibe-libs
//

#import "VibeLyrics.h"
#import "VibeLyricsTimingRules.h"

@interface VibeLyricsWords ()
@property (nonatomic, readonly) const NSTimeInterval *offsets;
@end

@implementation VibeLyricsWords {
    NSData *_offsets;
    NSData *_ranges;
}

- (instancetype)initWithOffsets:(const NSTimeInterval *)offsets
                         ranges:(const NSRange *)ranges
                          count:(NSUInteger)count
                  closingOffset:(NSTimeInterval)closingOffset {
    self = [super init];
    if (self) {
        _count = count;
        _closingOffset = closingOffset;
        _offsets = [NSData dataWithBytes:offsets length:count * sizeof(NSTimeInterval)];
        _ranges = [NSData dataWithBytes:ranges length:count * sizeof(NSRange)];
    }
    return self;
}

- (const NSTimeInterval *)offsets {
    return _offsets.bytes;
}

- (NSTimeInterval)offsetAtIndex:(NSUInteger)index {
    NSParameterAssert(index < _count);
    return self.offsets[index];
}

- (NSRange)rangeAtIndex:(NSUInteger)index {
    NSParameterAssert(index < _count);
    return ((const NSRange *)_ranges.bytes)[index];
}

@end

@implementation VibeLyricsLine

- (instancetype)initWithText:(NSString *)text time:(NSTimeInterval)time words:(VibeLyricsWords *)words {
    self = [super init];
    if (self) {
        _text = [text copy];
        _time = time;
        _words = words;
    }
    return self;
}

@end

@implementation VibeLyrics {
    // Each line's time, for the rules' searches.
    NSData *_starts;
}

- (instancetype)initWithLines:(NSArray<VibeLyricsLine *> *)lines
                        title:(NSString *)title
                       artist:(NSString *)artist
                        album:(NSString *)album
                       length:(NSTimeInterval)length {
    self = [super init];
    if (self) {
        _lines = [lines copy];
        _title = [title copy];
        _artist = [artist copy];
        _album = [album copy];
        _length = length;
        _synced = lines.count > 0 && !isnan(lines.firstObject.time);
        NSMutableData *starts = [NSMutableData dataWithLength:(_synced ? lines.count : 0) * sizeof(double)];
        double *start = starts.mutableBytes;
        for (NSUInteger index = 0; _synced && index < lines.count; index++) {
            start[index] = lines[index].time;
        }
        _starts = starts;
    }
    return self;
}

- (const double *)starts {
    return _starts.bytes;
}

- (NSUInteger)startCount {
    return _starts.length / sizeof(double);
}

- (VibeLyricsTiming)timing {
    for (NSUInteger index = 0; index < _lines.count; index++) {
        if (_lines[index].words && [self lightsWordByWordAtIndex:index duration:0]) {
            return VibeLyricsTimingWords;
        }
    }
    return _synced ? VibeLyricsTimingLines : VibeLyricsTimingNone;
}

- (NSUInteger)lineIndexAtTime:(NSTimeInterval)time {
    return VibeLyricsLineIndexAtTime(self.starts, self.startCount, time);
}

- (NSTimeInterval)endOfLineAtIndex:(NSUInteger)index duration:(NSTimeInterval)duration {
    NSParameterAssert(index < _lines.count);
    return _synced ? VibeLyricsLineEnd(self.starts, self.startCount, index, duration) : NAN;
}

- (BOOL)lightsWordByWordAtIndex:(NSUInteger)index duration:(NSTimeInterval)duration {
    VibeLyricsLine *line = _lines[index];
    VibeLyricsWords *words = line.words;
    return _synced && words
        && VibeLyricsLightsWordByWord(line.time, [self endOfLineAtIndex:index duration:duration], words.offsets,
                                      words.count, words.closingOffset);
}

- (NSTimeInterval)startOfWord:(NSUInteger)word inLineAtIndex:(NSUInteger)index {
    VibeLyricsLine *line = _lines[index];
    NSParameterAssert(word < line.words.count);
    return line.time + [line.words offsetAtIndex:word];
}

- (NSTimeInterval)endOfWord:(NSUInteger)word inLineAtIndex:(NSUInteger)index duration:(NSTimeInterval)duration {
    VibeLyricsLine *line = _lines[index];
    VibeLyricsWords *words = line.words;
    NSParameterAssert(word < words.count);
    return VibeLyricsWordEnd(line.time, [self endOfLineAtIndex:index duration:duration], words.offsets, words.count,
                             word, words.closingOffset);
}

@end
