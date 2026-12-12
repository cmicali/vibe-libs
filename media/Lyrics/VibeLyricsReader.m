//
//  VibeLyricsReader.m
//  vibe-libs
//

#import "VibeLyricsReader.h"
#import "VibeLyrics.h"
#import "VibeTextDecoding.h"

#include <stdlib.h>

const NSUInteger VibeLyricsMaxFileBytes = 1 << 20;
const NSUInteger VibeLyricsMaxLineLength = 4096;
const NSUInteger VibeLyricsMaxLines = 10000;
const NSUInteger VibeLyricsMaxWordTimes = 100000;

// One line time as written, and the line it belongs to.
typedef struct {
    int64_t milliseconds;
    NSUInteger source;
} LyricsOccurrence;

// One word time as written, and where its word starts in the line's text.
typedef struct {
    int64_t milliseconds;
    NSUInteger at;
} LyricsWordTime;

static BOOL IsSpace(unichar c) {
    return c == ' ' || c == '\t' || c == '\v' || c == '\f' || c == 0x00A0 || c == 0x3000 || c == 0xFEFF;
}

static BOOL IsDigit(unichar c) {
    return c >= '0' && c <= '9';
}

static BOOL IsTagKeyCharacter(unichar c) {
    return IsDigit(c) || (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || c == '#';
}

// One to maxDigits digits at *pos.
static BOOL ReadNumber(const unichar *c, NSUInteger *pos, NSUInteger end, NSUInteger maxDigits,
                       int64_t *value, NSUInteger *digits) {
    NSUInteger p = *pos;
    int64_t number = 0;
    while (p < end && p - *pos < maxDigits && IsDigit(c[p])) {
        number = number * 10 + (c[p] - '0');
        p++;
    }
    if (p == *pos) {
        return NO;
    }
    *digits = p - *pos;
    *pos = p;
    *value = number;
    return YES;
}

// mm:ss, mm:ss.f, or mm:ss:f at *pos, where mm is up to nine digits and f
// is a fraction of a second, read to the millisecond. *pos moves past it.
static BOOL ReadTime(const unichar *c, NSUInteger *pos, NSUInteger end, int64_t *milliseconds) {
    NSUInteger p = *pos, digits = 0;
    int64_t minutes = 0, seconds = 0, fraction = 0;
    if (!ReadNumber(c, &p, end, 9, &minutes, &digits) || p >= end || c[p] != ':') {
        return NO;
    }
    p++;
    if (!ReadNumber(c, &p, end, 2, &seconds, &digits)) {
        return NO;
    }
    if (p + 1 < end && (c[p] == '.' || c[p] == ':') && IsDigit(c[p + 1])) {
        p++;
        ReadNumber(c, &p, end, 3, &fraction, &digits);
        for (; digits < 3; digits++) {
            fraction *= 10;
        }
        // Digits past the third are below a millisecond.
        while (p < end && IsDigit(c[p])) {
            p++;
        }
    }
    *pos = p;
    *milliseconds = (minutes * 60 + seconds) * 1000 + fraction;
    return YES;
}

// A time between open and close at *pos. *pos moves past close.
static BOOL ReadBracketedTime(const unichar *c, NSUInteger *pos, NSUInteger end, unichar open, unichar close,
                              int64_t *milliseconds) {
    NSUInteger p = *pos;
    if (p >= end || c[p] != open) {
        return NO;
    }
    p++;
    if (!ReadTime(c, &p, end, milliseconds) || p >= end || c[p] != close) {
        return NO;
    }
    *pos = p + 1;
    return YES;
}

static NSString *StringOf(const unichar *c, NSUInteger start, NSUInteger end) {
    return [NSString stringWithCharacters:c + start length:end - start];
}

// A legacy encoding Foundation picks for the whole file, kept only when it
// decodes without loss and encodes back to the same bytes.
static NSString *GuessedText(NSData *data) {
    static NSArray<NSNumber *> *candidates;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        candidates = @[
            @(CFStringConvertEncodingToNSStringEncoding(kCFStringEncodingGB_18030_2000)),
            @(NSShiftJISStringEncoding),
            @(CFStringConvertEncodingToNSStringEncoding(kCFStringEncodingBig5)),
            @(CFStringConvertEncodingToNSStringEncoding(kCFStringEncodingEUC_KR)),
            @(NSWindowsCP1252StringEncoding),
        ];
    });
    NSString *text = nil;
    BOOL lossy = YES;
    NSStringEncoding encoding = [NSString stringEncodingForData:data
                                                encodingOptions:@{
                                                    NSStringEncodingDetectionSuggestedEncodingsKey: candidates,
                                                    NSStringEncodingDetectionUseOnlySuggestedEncodingsKey: @YES,
                                                    NSStringEncodingDetectionAllowLossyKey: @NO,
                                                }
                                                convertedString:&text
                                            usedLossyConversion:&lossy];
    if (encoding == 0 || !text || lossy) {
        return nil;
    }
    return [[text dataUsingEncoding:encoding allowLossyConversion:NO] isEqualToData:data] ? text : nil;
}

static int CompareOccurrences(const void *a, const void *b) {
    int64_t left = ((const LyricsOccurrence *)a)->milliseconds;
    int64_t right = ((const LyricsOccurrence *)b)->milliseconds;
    return left < right ? -1 : left > right;
}

@implementation VibeLyricsReader

+ (NSString *)textFromData:(NSData *)data {
    return VibeUnicodeTextFromData(data) ?: GuessedText(data) ?: VibeSingleByteTextFromData(data);
}

+ (VibeLyrics *)lyricsFromData:(NSData *)data {
    if (data.length == 0 || data.length > VibeLyricsMaxFileBytes) {
        return nil;
    }
    NSString *text = [self textFromData:data];
    NSUInteger length = text.length;
    NSMutableData *characters = [NSMutableData dataWithLength:length * sizeof(unichar)];
    unichar *c = characters.mutableBytes;
    [text getCharacters:c range:NSMakeRange(0, length)];

    NSString *title = nil, *artist = nil, *album = nil;
    NSTimeInterval songLength = NAN;
    int64_t offset = 0;

    // Each timed line's text and words, once, however often it repeats.
    NSMutableArray<NSString *> *texts = [NSMutableArray array];
    NSMutableArray *sourceWords = [NSMutableArray array];
    NSMutableData *occurrences = [NSMutableData data];
    NSUInteger wordTimeCount = 0;
    // Lines with no time, for a file that turns out to have none.
    NSMutableData *plainRanges = [NSMutableData data];

    NSMutableData *lineTimes = [NSMutableData data];
    NSMutableData *wordTimes = [NSMutableData data];
    NSMutableData *lineText = [NSMutableData data];

    NSUInteger next = 0;
    while (next < length) {
        NSUInteger start = next, end = next;
        while (end < length && c[end] != '\n' && c[end] != '\r') {
            end++;
        }
        next = end + ((end + 1 < length && c[end] == '\r' && c[end + 1] == '\n') ? 2 : 1);
        while (start < end && IsSpace(c[start])) {
            start++;
        }
        while (end > start && IsSpace(c[end - 1])) {
            end--;
        }

        lineTimes.length = 0;
        NSUInteger occurrenceCount = occurrences.length / sizeof(LyricsOccurrence);
        NSUInteger pos = start;
        int64_t milliseconds = 0;
        while (ReadBracketedTime(c, &pos, end, '[', ']', &milliseconds)) {
            if (occurrenceCount + lineTimes.length / sizeof(int64_t) >= VibeLyricsMaxLines) {
                return nil;
            }
            [lineTimes appendBytes:&milliseconds length:sizeof milliseconds];
        }
        NSUInteger timeCount = lineTimes.length / sizeof(int64_t);

        if (timeCount == 0) {
            // An ID tag's key is 1 to 10 ASCII letters, digits, or #. So a
            // plain line such as [Verse 1: Name] stays text.
            NSUInteger colon = start + 1;
            while (colon < end && colon <= start + 10 && IsTagKeyCharacter(c[colon])) {
                colon++;
            }
            BOOL isTag = end - start >= 3 && c[start] == '[' && c[end - 1] == ']' && colon > start + 1
                && colon < end - 1 && c[colon] == ':';
            if (!isTag) {
                NSRange range = NSMakeRange(start, end - start);
                [plainRanges appendBytes:&range length:sizeof range];
                continue;
            }
            NSString *key = StringOf(c, start + 1, colon).lowercaseString;
            NSUInteger valueStart = colon + 1, valueEnd = end - 1;
            while (valueStart < valueEnd && IsSpace(c[valueStart])) {
                valueStart++;
            }
            while (valueEnd > valueStart && IsSpace(c[valueEnd - 1])) {
                valueEnd--;
            }
            NSString *value = valueEnd > valueStart ? StringOf(c, valueStart, valueEnd) : nil;
            if ([key isEqualToString:@"ti"]) {
                title = value;
            } else if ([key isEqualToString:@"ar"]) {
                artist = value;
            } else if ([key isEqualToString:@"al"]) {
                album = value;
            } else if ([key isEqualToString:@"length"]) {
                NSUInteger p = valueStart;
                songLength = ReadTime(c, &p, valueEnd, &milliseconds) && p == valueEnd ? milliseconds / 1000.0 : NAN;
            } else if ([key isEqualToString:@"offset"]) {
                NSUInteger p = valueStart + (valueStart < valueEnd && (c[valueStart] == '+' || c[valueStart] == '-'));
                int64_t number = 0;
                NSUInteger digits = 0;
                if (ReadNumber(c, &p, valueEnd, 9, &number, &digits) && p == valueEnd) {
                    offset = c[valueStart] == '-' ? -number : number;
                }
            }
            continue;
        }

        // The text without its word times, and where each word starts in it.
        lineText.length = (end - pos) * sizeof(unichar);
        unichar *t = lineText.mutableBytes;
        NSUInteger textLength = 0;
        wordTimes.length = 0;
        while (pos < end) {
            LyricsWordTime word = {0, textLength};
            if (ReadBracketedTime(c, &pos, end, '<', '>', &word.milliseconds)) {
                [wordTimes appendBytes:&word length:sizeof word];
            } else {
                t[textLength++] = c[pos++];
            }
        }
        NSUInteger written = wordTimes.length / sizeof(LyricsWordTime);
        wordTimeCount += written * timeCount;
        if (wordTimeCount > VibeLyricsMaxWordTimes) {
            return nil;
        }

        NSUInteger leading = 0, trailing = textLength;
        while (leading < textLength && IsSpace(t[leading])) {
            leading++;
        }
        while (trailing > leading && IsSpace(t[trailing - 1])) {
            trailing--;
        }
        if (trailing - leading > VibeLyricsMaxLineLength) {
            return nil;
        }

        int64_t anchor = ((const int64_t *)lineTimes.bytes)[0];
        VibeLyricsWords *words = nil;
        if (written > 0 && trailing > leading) {
            const LyricsWordTime *w = wordTimes.bytes;
            NSUInteger count = written;
            // Times with only space after them close the last word. The last
            // of them is the closing time.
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
            words = [[VibeLyricsWords alloc] initWithOffsets:wordOffset ranges:wordRange count:total
                                               closingOffset:closing];
        }

        NSUInteger source = texts.count;
        [texts addObject:[NSString stringWithCharacters:t + leading length:trailing - leading]];
        [sourceWords addObject:words ?: NSNull.null];
        const int64_t *times = lineTimes.bytes;
        for (NSUInteger index = 0; index < timeCount; index++) {
            LyricsOccurrence occurrence = {times[index], source};
            [occurrences appendBytes:&occurrence length:sizeof occurrence];
        }
    }

    NSMutableArray<VibeLyricsLine *> *lines = [NSMutableArray array];
    NSUInteger occurrenceCount = occurrences.length / sizeof(LyricsOccurrence);
    if (occurrenceCount > 0) {
        // mergesort is stable, so equal times keep the file's order.
        mergesort(occurrences.mutableBytes, occurrenceCount, sizeof(LyricsOccurrence), CompareOccurrences);
        const LyricsOccurrence *occurrence = occurrences.bytes;
        for (NSUInteger index = 0; index < occurrenceCount; index++) {
            id words = sourceWords[occurrence[index].source];
            [lines addObject:[[VibeLyricsLine alloc] initWithText:texts[occurrence[index].source]
                                                             time:(occurrence[index].milliseconds - offset) / 1000.0
                                                            words:words == NSNull.null ? nil : words]];
        }
    } else {
        const NSRange *range = plainRanges.bytes;
        NSUInteger first = 0, last = plainRanges.length / sizeof(NSRange);
        while (first < last && range[first].length == 0) {
            first++;
        }
        while (last > first && range[last - 1].length == 0) {
            last--;
        }
        if (last - first > VibeLyricsMaxLines) {
            return nil;
        }
        for (NSUInteger index = first; index < last; index++) {
            if (range[index].length > VibeLyricsMaxLineLength) {
                return nil;
            }
            [lines addObject:[[VibeLyricsLine alloc] initWithText:StringOf(c, range[index].location, NSMaxRange(range[index]))
                                                             time:NAN
                                                            words:nil]];
        }
    }
    if (lines.count == 0) {
        return nil;
    }
    return [[VibeLyrics alloc] initWithLines:lines title:title artist:artist album:album length:songLength];
}

@end
