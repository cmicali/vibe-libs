//
//  VibeLyricsScan.h
//  vibe-libs
//
//  How the readers of each format scan characters. Private to the piece.
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

static inline BOOL VibeLyricsIsSpace(unichar c) {
    return c == ' ' || c == '\t' || c == '\v' || c == '\f' || c == 0x00A0 || c == 0x3000 || c == 0xFEFF;
}

static inline BOOL VibeLyricsIsDigit(unichar c) {
    return c >= '0' && c <= '9';
}

// start to end, less the space at each side.
static inline NSRange VibeLyricsTrimmedRange(const unichar *c, NSUInteger start, NSUInteger end) {
    while (start < end && VibeLyricsIsSpace(c[start])) {
        start++;
    }
    while (end > start && VibeLyricsIsSpace(c[end - 1])) {
        end--;
    }
    return NSMakeRange(start, end - start);
}

// The line at *next, trimmed. *next moves past its ending.
static inline NSRange VibeLyricsNextLine(const unichar *c, NSUInteger *next, NSUInteger length) {
    NSUInteger start = *next, end = start;
    while (end < length && c[end] != '\n' && c[end] != '\r') {
        end++;
    }
    *next = MIN(length, end + ((end + 1 < length && c[end] == '\r' && c[end + 1] == '\n') ? 2 : 1));
    return VibeLyricsTrimmedRange(c, start, end);
}

static inline BOOL VibeLyricsHasPrefix(const unichar *c, NSUInteger pos, NSUInteger end, const char *prefix) {
    for (; *prefix; prefix++, pos++) {
        if (pos >= end || c[pos] != (unichar)*prefix) {
            return NO;
        }
    }
    return YES;
}

// One to maxDigits digits at *pos. *pos moves past them.
static inline BOOL VibeLyricsReadNumber(const unichar *c, NSUInteger *pos, NSUInteger end, NSUInteger maxDigits,
                                        int64_t *value) {
    NSUInteger p = *pos;
    int64_t number = 0;
    while (p < end && p - *pos < maxDigits && VibeLyricsIsDigit(c[p])) {
        number = number * 10 + (c[p] - '0');
        p++;
    }
    if (p == *pos) {
        return NO;
    }
    *pos = p;
    *value = number;
    return YES;
}

// The digits of a fraction of a second at *pos, read to the millisecond.
// *pos moves past them all.
static inline int64_t VibeLyricsReadFraction(const unichar *c, NSUInteger *pos, NSUInteger end) {
    int64_t fraction = 0;
    NSUInteger from = *pos;
    VibeLyricsReadNumber(c, pos, end, 3, &fraction);
    for (NSUInteger digits = *pos - from; digits < 3; digits++) {
        fraction *= 10;
    }
    while (*pos < end && VibeLyricsIsDigit(c[*pos])) {
        (*pos)++;
    }
    return fraction;
}

// ss, mm:ss, or hh:mm:ss at *pos, then a fraction after a dot or a comma, as
// SRT, WebVTT, and TTML write a time. *parts is how many numbers it had.
static inline BOOL VibeLyricsReadClock(const unichar *c, NSUInteger *pos, NSUInteger end, int64_t *milliseconds,
                                       NSUInteger *parts) {
    NSUInteger p = *pos;
    int64_t total = 0, value = 0;
    if (!VibeLyricsReadNumber(c, &p, end, 9, &total)) {
        return NO;
    }
    *parts = 1;
    while (*parts < 3 && p + 1 < end && c[p] == ':' && VibeLyricsIsDigit(c[p + 1])) {
        p++;
        VibeLyricsReadNumber(c, &p, end, 2, &value);
        total = total * 60 + value;
        (*parts)++;
    }
    total *= 1000;
    if (p + 1 < end && (c[p] == '.' || c[p] == ',') && VibeLyricsIsDigit(c[p + 1])) {
        p++;
        total += VibeLyricsReadFraction(c, &p, end);
    }
    *pos = p;
    *milliseconds = total;
    return YES;
}

NS_ASSUME_NONNULL_END
