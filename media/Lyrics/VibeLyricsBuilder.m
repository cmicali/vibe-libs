//
//  VibeLyricsBuilder.m
//  vibe-libs
//

#import "VibeLyricsBuilder.h"

#import "VibeLyrics.h"
#import "VibeLyricsReader.h"
#import "VibeLyricsScan.h"

// The shortest stretch with nothing sung that is marked as a gap, when a
// format gives its lines' ends. Below it, a line stays lit until the next.
static const int64_t VibeLyricsGapMilliseconds = 5000;

// One time of a line, and the line it belongs to.
typedef struct {
    int64_t start;
    int64_t end;
    NSUInteger source;
} LyricsOccurrence;

static int CompareOccurrences(const void *a, const void *b) {
    int64_t left = ((const LyricsOccurrence *)a)->start;
    int64_t right = ((const LyricsOccurrence *)b)->start;
    return left < right ? -1 : left > right;
}

@implementation VibeLyricsBuilder {
    // Each timed line's text and words, once, however often it repeats.
    NSMutableArray<NSString *> *_texts;
    NSMutableArray *_words;
    NSMutableData *_occurrences;
    NSUInteger _wordTimeCount;
    NSMutableArray<NSString *> *_plain;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _length = NAN;
        _texts = [NSMutableArray array];
        _words = [NSMutableArray array];
        _occurrences = [NSMutableData data];
        _plain = [NSMutableArray array];
    }
    return self;
}

- (NSUInteger)occurrenceCount {
    return _occurrences.length / sizeof(LyricsOccurrence);
}

static NSRange TrimmedRange(const unichar *text, NSUInteger length) {
    NSUInteger start = 0, end = length;
    while (start < end && VibeLyricsIsSpace(text[start])) {
        start++;
    }
    while (end > start && VibeLyricsIsSpace(text[end - 1])) {
        end--;
    }
    return NSMakeRange(start, end - start);
}

// YES for a line break of another kind than those that end a file's lines.
static BOOL IsInnerBreak(unichar c) {
    return c == '\v' || c == '\f' || c == 0x0085 || c == 0x2028 || c == 0x2029;
}

static BOOL IsControl(unichar c) {
    return !IsInnerBreak(c) && ((c < 0x20 && c != '\t') || (c >= 0x7F && c < 0xA0));
}

// The text with a space for each of either, so every word stays in place.
static NSString *ShownText(const unichar *text, NSRange range, NSUInteger *controls) {
    NSMutableData *shown = [NSMutableData dataWithBytes:text + range.location length:range.length * sizeof(unichar)];
    unichar *c = shown.mutableBytes;
    for (NSUInteger index = 0; index < range.length; index++) {
        BOOL control = IsControl(c[index]);
        *controls += control;
        if (control || IsInnerBreak(c[index])) {
            c[index] = ' ';
        }
    }
    return [NSString stringWithCharacters:c length:range.length];
}

- (BOOL)addText:(const unichar *)text
         length:(NSUInteger)length
          words:(const VibeLyricsWordTime *)w
      wordCount:(NSUInteger)wordCount
         starts:(const int64_t *)starts
     startCount:(NSUInteger)startCount
            end:(int64_t)end {
    _wordTimeCount += wordCount * startCount;
    NSRange trimmed = TrimmedRange(text, length);
    if (self.occurrenceCount + startCount > VibeLyricsMaxLines || _wordTimeCount > VibeLyricsMaxWordTimes
        || trimmed.length > VibeLyricsMaxLineLength) {
        return NO;
    }
    VibeLyricsWords *words = nil;
    if (wordCount > 0 && trimmed.length > 0) {
        NSUInteger leading = trimmed.location, trailing = NSMaxRange(trimmed), count = wordCount;
        int64_t anchor = starts[0];
        NSTimeInterval closing = NAN;
        if (w[count - 1].at >= trailing) {
            closing = (w[count - 1].milliseconds - anchor) / 1000.0;
        }
        while (count > 0 && w[count - 1].at >= trailing) {
            count--;
        }
        // Text before the first word time starts with the line.
        BOOL leadingWord = (count > 0 ? w[0].at : trailing) > leading;
        NSUInteger total = count + leadingWord;
        NSMutableData *offsetData = [NSMutableData dataWithLength:total * sizeof(NSTimeInterval)];
        NSMutableData *rangeData = [NSMutableData dataWithLength:total * sizeof(NSRange)];
        NSTimeInterval *wordOffset = offsetData.mutableBytes;
        NSRange *wordRange = rangeData.mutableBytes;
        for (NSUInteger index = 0; index < total; index++) {
            BOOL isLeading = leadingWord && index == 0;
            NSUInteger from = isLeading ? leading : w[index - leadingWord].at;
            NSUInteger to = index + 1 < total ? w[index + 1 - leadingWord].at : trailing;
            from = MIN(MAX(from, leading), trailing);
            to = MIN(MAX(to, from), trailing);
            wordOffset[index] = isLeading ? 0 : (w[index - leadingWord].milliseconds - anchor) / 1000.0;
            wordRange[index] = NSMakeRange(from - leading, to - from);
        }
        words = [[VibeLyricsWords alloc] initWithOffsets:wordOffset ranges:wordRange count:total closingOffset:closing];
    }
    NSUInteger source = _texts.count;
    [_texts addObject:ShownText(text, trimmed, &_controlCount)];
    [_words addObject:words ?: NSNull.null];
    for (NSUInteger index = 0; index < startCount; index++) {
        LyricsOccurrence occurrence = {starts[index], end, source};
        [_occurrences appendBytes:&occurrence length:sizeof occurrence];
    }
    return YES;
}

- (void)addPlainText:(const unichar *)text length:(NSUInteger)length {
    [_plain addObject:ShownText(text, TrimmedRange(text, length), &_controlCount)];
}

- (VibeLyrics *)lyrics {
    NSMutableArray<VibeLyricsLine *> *lines = [NSMutableArray array];
    NSUInteger count = self.occurrenceCount;
    if (count > 0) {
        // mergesort is stable, so equal times keep the file's order.
        mergesort(_occurrences.mutableBytes, count, sizeof(LyricsOccurrence), CompareOccurrences);
        const LyricsOccurrence *occurrence = _occurrences.bytes;
        // When everything so far has stopped, or VibeLyricsNoEnd when a line
        // with no given end lasts until the next.
        int64_t stopped = VibeLyricsNoEnd;
        for (NSUInteger index = 0; index < count; index++) {
            int64_t start = occurrence[index].start, end = occurrence[index].end;
            if (stopped != VibeLyricsNoEnd && start - stopped >= VibeLyricsGapMilliseconds) {
                [lines addObject:[[VibeLyricsLine alloc] initWithText:@"" time:(stopped - _offset) / 1000.0 words:nil]];
            }
            id words = _words[occurrence[index].source];
            [lines addObject:[[VibeLyricsLine alloc] initWithText:_texts[occurrence[index].source]
                                                             time:(start - _offset) / 1000.0
                                                            words:words == NSNull.null ? nil : words]];
            // An end before its own start is no end.
            stopped = end < start ? VibeLyricsNoEnd : MAX(stopped, end);
        }
    } else {
        NSUInteger first = 0, last = _plain.count;
        while (first < last && _plain[first].length == 0) {
            first++;
        }
        while (last > first && _plain[last - 1].length == 0) {
            last--;
        }
        for (NSUInteger index = first; index < last; index++) {
            if (_plain[index].length > VibeLyricsMaxLineLength) {
                return nil;
            }
            [lines addObject:[[VibeLyricsLine alloc] initWithText:_plain[index] time:NAN words:nil]];
        }
    }
    if (lines.count == 0 || lines.count > VibeLyricsMaxLines) {
        return nil;
    }
    return [[VibeLyrics alloc] initWithLines:lines title:_title artist:_artist album:_album length:_length];
}

@end
