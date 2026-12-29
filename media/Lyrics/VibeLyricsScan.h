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

// One to maxDigits digits at *pos. *pos moves past them.
static inline BOOL VibeLyricsReadNumber(const unichar *c, NSUInteger *pos, NSUInteger end, NSUInteger maxDigits,
                                        int64_t *value, NSUInteger *digits) {
    NSUInteger p = *pos;
    int64_t number = 0;
    while (p < end && p - *pos < maxDigits && VibeLyricsIsDigit(c[p])) {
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

// The digits of a fraction of a second at *pos, read to the millisecond.
// *pos moves past them all.
static inline int64_t VibeLyricsReadFraction(const unichar *c, NSUInteger *pos, NSUInteger end) {
    int64_t fraction = 0;
    NSUInteger digits = 0;
    VibeLyricsReadNumber(c, pos, end, 3, &fraction, &digits);
    for (; digits < 3; digits++) {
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
    NSUInteger p = *pos, digits = 0;
    int64_t total = 0, value = 0;
    if (!VibeLyricsReadNumber(c, &p, end, 9, &total, &digits)) {
        return NO;
    }
    *parts = 1;
    while (*parts < 3 && p + 1 < end && c[p] == ':' && VibeLyricsIsDigit(c[p + 1])) {
        p++;
        VibeLyricsReadNumber(c, &p, end, 2, &value, &digits);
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
