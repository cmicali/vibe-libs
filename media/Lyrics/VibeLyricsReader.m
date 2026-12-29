//
//  VibeLyricsReader.m
//  vibe-libs
//

#import "VibeLyricsReader.h"

#import "VibeLyrics.h"
#import "VibeLyricsBuilder.h"
#import "VibeLyricsCues.h"
#import "VibeLyricsEncoding.h"
#import "VibeLyricsScan.h"
#import "VibeLyricsTTML.h"

#include <compression.h>

const NSUInteger VibeLyricsMaxFileBytes = 1 << 20;
const NSUInteger VibeLyricsMaxLineLength = 4096;
const NSUInteger VibeLyricsMaxLines = 10000;
const NSUInteger VibeLyricsMaxWordTimes = 100000;

// How a line writes its times. All but LRC's are in milliseconds, and YRC, QRC,
// and KRC open the line with [start,duration].
typedef NS_ENUM(NSInteger, LyricsLineKind) {
    // [mm:ss.xx]<mm:ss.xx>word, or [mm:ss.xx]word[mm:ss.xx]word.
    LyricsLineKindLRC,
    // (start,duration,0)word.
    LyricsLineKindYRC,
    // word(start,duration).
    LyricsLineKindQRC,
    // <start,duration,0>word, where start counts from the line's.
    LyricsLineKindKRC,
    // Lyricify Syllable: [property]word(start,duration).
    LyricsLineKindLYS,
    // Lyricify Lines: [start,end]text, in a file with its type tag.
    LyricsLineKindLYL,
};

static NSString *StringOf(const unichar *c, NSUInteger start, NSUInteger end) {
    return [NSString stringWithCharacters:c + start length:end - start];
}

static BOOL IsTagKeyCharacter(unichar c) {
    return VibeLyricsIsDigit(c) || (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || c == '#';
}

// mm:ss, mm:ss.f, or mm:ss:f at *pos, where mm is up to nine digits and f
// is a fraction of a second, read to the millisecond. *pos moves past it.
static BOOL ReadTime(const unichar *c, NSUInteger *pos, NSUInteger end, int64_t *milliseconds) {
    NSUInteger p = *pos, digits = 0;
    int64_t minutes = 0, seconds = 0, fraction = 0;
    if (!VibeLyricsReadNumber(c, &p, end, 9, &minutes, &digits) || p >= end || c[p] != ':') {
        return NO;
    }
    p++;
    if (!VibeLyricsReadNumber(c, &p, end, 2, &seconds, &digits)) {
        return NO;
    }
    if (p + 1 < end && (c[p] == '.' || c[p] == ':') && VibeLyricsIsDigit(c[p + 1])) {
        p++;
        fraction = VibeLyricsReadFraction(c, &p, end);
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

// count whole numbers of up to nine digits, with a comma after each but the
// last, between open and close at *pos. *pos moves past close.
static BOOL ReadNumbers(const unichar *c, NSUInteger *pos, NSUInteger end, unichar open, unichar close,
                        int64_t *values, NSUInteger count) {
    NSUInteger p = *pos, digits = 0;
    if (p >= end || c[p] != open) {
        return NO;
    }
    p++;
    for (NSUInteger index = 0; index < count; index++) {
        if (!VibeLyricsReadNumber(c, &p, end, 9, &values[index], &digits) || p >= end
            || c[p] != (index + 1 < count ? ',' : close)) {
            return NO;
        }
        p++;
    }
    *pos = p;
    return YES;
}

// A [start,duration] at *pos, and the kind its first word time tells. NO when
// no word time follows, since [start,end] opens a line of another format.
static BOOL ReadMillisecondLine(const unichar *c, NSUInteger *pos, NSUInteger end, int64_t *start, int64_t *stop,
                                LyricsLineKind *kind) {
    NSUInteger p = *pos;
    int64_t line[2], word[3];
    if (!ReadNumbers(c, &p, end, '[', ']', line, 2)) {
        return NO;
    }
    NSUInteger first = p;
    if (ReadNumbers(c, &first, end, '(', ')', word, 3)) {
        *kind = LyricsLineKindYRC;
    } else if (ReadNumbers(c, &first, end, '<', '>', word, 3)) {
        *kind = LyricsLineKindKRC;
    } else {
        BOOL found = NO;
        while (first < end && !(found = ReadNumbers(c, &first, end, '(', ')', word, 2))) {
            first++;
        }
        if (!found) {
            return NO;
        }
        *kind = LyricsLineKindQRC;
    }
    *pos = p;
    *start = line[0];
    *stop = line[0] + line[1];
    return YES;
}

// A Lyricify Syllable line's [property], one digit up to 8, at *pos. NO when no
// word time follows. 6 to 8 are background vocals.
static BOOL ReadLYSLine(const unichar *c, NSUInteger *pos, NSUInteger end, int64_t *start, BOOL *background) {
    NSUInteger p = *pos;
    if (end - p < 3 || c[p] != '[' || c[p + 1] < '0' || c[p + 1] > '8' || c[p + 2] != ']') {
        return NO;
    }
    int64_t word[2];
    for (NSUInteger first = p + 3; first < end; first++) {
        if (ReadNumbers(c, &first, end, '(', ')', word, 2)) {
            *background = c[p + 1] >= '6';
            *start = word[0];
            *pos = p + 3;
            return YES;
        }
    }
    return NO;
}

// The tag that opens a Lyricify Lines file.
static BOOL IsLYLTag(const unichar *c, NSUInteger start, NSUInteger end) {
    NSString *tag = @"[type:LyricifyLines]";
    return end - start == tag.length && [StringOf(c, start, end) caseInsensitiveCompare:tag] == NSOrderedSame;
}

// YES for a YRC credit line, {"t":0,"c":[{"tx":"Composer: "}]}.
static BOOL IsYRCCredit(const unichar *c, NSUInteger start, NSUInteger end) {
    static const char opening[] = "{\"t\":";
    NSUInteger length = sizeof opening - 1;
    if (end - start <= length || c[end - 1] != '}') {
        return NO;
    }
    for (NSUInteger index = 0; index < length; index++) {
        if (c[start + index] != (unichar)opening[index]) {
            return NO;
        }
    }
    return YES;
}

// The text of a KRC file: "krc1", then zlib data under a repeating XOR. nil
// for damaged data, or more than the reader's limit.
static NSData *KRCText(NSData *data) {
    static const uint8_t key[] = {0x40, 0x47, 0x61, 0x77, 0x5E, 0x32, 0x74, 0x47,
                                  0x51, 0x36, 0x31, 0x2D, 0xCE, 0xD2, 0x6E, 0x69};
    static const NSUInteger magic = 4, zlibHeader = 2;
    if (data.length <= magic + zlibHeader) {
        return nil;
    }
    NSMutableData *packed = [[data subdataWithRange:NSMakeRange(magic, data.length - magic)] mutableCopy];
    uint8_t *bytes = packed.mutableBytes;
    for (NSUInteger index = 0; index < packed.length; index++) {
        bytes[index] ^= key[index % sizeof key];
    }
    // A full buffer means there was more. COMPRESSION_ZLIB takes the data
    // without its zlib header.
    NSMutableData *text = [NSMutableData dataWithLength:VibeLyricsMaxFileBytes + 1];
    size_t length = compression_decode_buffer(text.mutableBytes, text.length, bytes + zlibHeader,
                                              packed.length - zlibHeader, NULL, COMPRESSION_ZLIB);
    if (length == 0 || length > VibeLyricsMaxFileBytes) {
        return nil;
    }
    text.length = length;
    return text;
}

// The lyrics inside QRC's XML, or nil for text that is not that. TRAP: no XML
// parser can read it, since it would turn the attribute's line breaks into
// spaces, and real files leave quotes in it unescaped.
static NSString *QRCContent(NSString *text) {
    NSRange opening = [text rangeOfString:@"LyricContent=\""];
    if (opening.location == NSNotFound || ![text containsString:@"<QrcInfos"]) {
        return nil;
    }
    NSString *content = [text substringFromIndex:NSMaxRange(opening)];
    NSRange closing = [content rangeOfString:@"\"\\s*/>" options:NSRegularExpressionSearch];
    if (closing.location != NSNotFound) {
        content = [content substringToIndex:closing.location];
    }
    NSDictionary<NSString *, NSString *> *entities = @{@"&quot;": @"\"", @"&apos;": @"'", @"&lt;": @"<", @"&gt;": @">",
                                                       @"&#10;": @"\n", @"&#13;": @"\r"};
    for (NSString *entity in entities) {
        content = [content stringByReplacingOccurrencesOfString:entity withString:entities[entity]];
    }
    return [content stringByReplacingOccurrencesOfString:@"&amp;" withString:@"&"];
}

// An ID tag alone on its line, kept when it is one the lyrics hold. Its key is
// 1 to 10 ASCII letters, digits, or #, so a plain line such as
// [Verse 1: Name] is none.
static BOOL ReadTag(const unichar *c, NSUInteger start, NSUInteger end, VibeLyricsBuilder *builder) {
    NSUInteger colon = start + 1;
    while (colon < end && colon <= start + 10 && IsTagKeyCharacter(c[colon])) {
        colon++;
    }
    if (end - start < 3 || c[start] != '[' || c[end - 1] != ']' || colon == start + 1 || colon >= end - 1
        || c[colon] != ':') {
        return NO;
    }
    NSString *key = StringOf(c, start + 1, colon).lowercaseString;
    NSUInteger valueStart = colon + 1, valueEnd = end - 1;
    while (valueStart < valueEnd && VibeLyricsIsSpace(c[valueStart])) {
        valueStart++;
    }
    while (valueEnd > valueStart && VibeLyricsIsSpace(c[valueEnd - 1])) {
        valueEnd--;
    }
    NSString *value = valueEnd > valueStart ? StringOf(c, valueStart, valueEnd) : nil;
    int64_t milliseconds = 0;
    if ([key isEqualToString:@"ti"]) {
        builder.title = value;
    } else if ([key isEqualToString:@"ar"]) {
        builder.artist = value;
    } else if ([key isEqualToString:@"al"]) {
        builder.album = value;
    } else if ([key isEqualToString:@"length"]) {
        NSUInteger p = valueStart;
        builder.length = ReadTime(c, &p, valueEnd, &milliseconds) && p == valueEnd ? milliseconds / 1000.0 : NAN;
    } else if ([key isEqualToString:@"offset"]) {
        NSUInteger p = valueStart + (valueStart < valueEnd && (c[valueStart] == '+' || c[valueStart] == '-'));
        int64_t number = 0;
        NSUInteger digits = 0;
        if (VibeLyricsReadNumber(c, &p, valueEnd, 9, &number, &digits) && p == valueEnd) {
            builder.offset = c[valueStart] == '-' ? -number : number;
        }
    }
    return YES;
}

// Reads the formats written a line at a time. NO over
// a limit. *format is the last word format met.
static BOOL ReadLines(const unichar *c, NSUInteger length, VibeLyricsBuilder *builder, LyricsLineKind *format) {
    NSMutableData *lineTimes = [NSMutableData data];
    NSMutableData *wordTimes = [NSMutableData data];
    NSMutableData *lineText = [NSMutableData data];
    // YES once a line opened with [start,duration] and had word times.
    BOOL inMilliseconds = NO;

    NSUInteger next = 0;
    while (next < length) {
        NSUInteger start = next, end = next;
        while (end < length && c[end] != '\n' && c[end] != '\r') {
            end++;
        }
        next = end + ((end + 1 < length && c[end] == '\r' && c[end + 1] == '\n') ? 2 : 1);
        while (start < end && VibeLyricsIsSpace(c[start])) {
            start++;
        }
        while (end > start && VibeLyricsIsSpace(c[end - 1])) {
            end--;
        }

        lineTimes.length = 0;
        NSUInteger pos = start;
        int64_t milliseconds = 0, lineEnd = VibeLyricsNoEnd;
        LyricsLineKind kind = LyricsLineKindLRC;
        int64_t bare[2];
        BOOL background = NO;
        if (ReadMillisecondLine(c, &pos, end, &milliseconds, &lineEnd, &kind)) {
            inMilliseconds = YES;
            *format = kind;
            [lineTimes appendBytes:&milliseconds length:sizeof milliseconds];
        }
        if (kind == LyricsLineKindLRC && ReadLYSLine(c, &pos, end, &milliseconds, &background)) {
            kind = *format = LyricsLineKindLYS;
            if (background) {
                continue;
            }
            [lineTimes appendBytes:&milliseconds length:sizeof milliseconds];
        }
        // In such a file, a line whose word times are missing still has its own.
        // Every line of a Lyricify Lines file is one with an end.
        BOOL isLYL = *format == LyricsLineKindLYL;
        if ((inMilliseconds || isLYL) && kind == LyricsLineKindLRC && ReadNumbers(c, &pos, end, '[', ']', bare, 2)) {
            lineEnd = isLYL ? bare[1] : bare[0] + bare[1];
            [lineTimes appendBytes:&bare[0] length:sizeof bare[0]];
        }
        while (kind == LyricsLineKindLRC && ReadBracketedTime(c, &pos, end, '[', ']', &milliseconds)) {
            [lineTimes appendBytes:&milliseconds length:sizeof milliseconds];
        }
        NSUInteger timeCount = lineTimes.length / sizeof(int64_t);

        if (timeCount == 0) {
            if (IsLYLTag(c, start, end)) {
                *format = LyricsLineKindLYL;
            } else if (!IsYRCCredit(c, start, end) && !ReadTag(c, start, end, builder)) {
                [builder addPlainText:c + start length:end - start];
            }
            continue;
        }

        // The text without its word times, and where each word starts in it.
        lineText.length = (end - pos) * sizeof(unichar);
        unichar *t = lineText.mutableBytes;
        NSUInteger textLength = 0, wordStart = 0;
        wordTimes.length = 0;
        int64_t lineStart = ((const int64_t *)lineTimes.bytes)[0], wordEnd = 0, values[3];
        int64_t previousEnd = INT64_MAX;
        while (pos < end) {
            VibeLyricsWordTime word = {0, textLength};
            BOOL found = NO;
            switch (kind) {
                case LyricsLineKindLRC:
                case LyricsLineKindLYL:
                    found = ReadBracketedTime(c, &pos, end, '<', '>', &word.milliseconds)
                        || ReadBracketedTime(c, &pos, end, '[', ']', &word.milliseconds);
                    break;
                case LyricsLineKindYRC:
                    found = ReadNumbers(c, &pos, end, '(', ')', values, 3);
                    break;
                case LyricsLineKindQRC:
                case LyricsLineKindLYS:
                    found = ReadNumbers(c, &pos, end, '(', ')', values, 2);
                    word.at = wordStart;
                    break;
                case LyricsLineKindKRC:
                    found = ReadNumbers(c, &pos, end, '<', '>', values, 3);
                    break;
            }
            if (!found) {
                t[textLength++] = c[pos++];
                continue;
            }
            if (kind != LyricsLineKindLRC) {
                word.milliseconds = values[0] + (kind == LyricsLineKindKRC ? lineStart : 0);
                // A pause after a word is a word with no text, as LRC writes one.
                if (previousEnd < word.milliseconds) {
                    VibeLyricsWordTime pause = {previousEnd, word.at};
                    [wordTimes appendBytes:&pause length:sizeof pause];
                }
                previousEnd = word.milliseconds + values[1];
                wordEnd = MAX(wordEnd, previousEnd);
            }
            [wordTimes appendBytes:&word length:sizeof word];
            wordStart = textLength;
        }
        if (kind != LyricsLineKindLRC) {
            // The last word's end is the line's closing time.
            VibeLyricsWordTime closing = {wordEnd, textLength};
            [wordTimes appendBytes:&closing length:sizeof closing];
            lineEnd = kind == LyricsLineKindLYS ? wordEnd : lineEnd;
        }
        if (![builder addText:t length:textLength words:wordTimes.bytes
                    wordCount:wordTimes.length / sizeof(VibeLyricsWordTime) starts:lineTimes.bytes
                   startCount:timeCount end:lineEnd]) {
            return NO;
        }
    }
    return YES;
}

// YES for plain lines that are data and not words to read: control characters,
// a known markup, or one long run of hex digits, as an encrypted file is.
static BOOL LooksLikeData(VibeLyrics *lyrics) {
    static const char *const openings[] = {"<?xml", "<!doctype", "<html", "<tt", "<qrcinfos", "{\\rtf", "{\"", "[{\"",
                                           "%pdf-"};
    NSString *text = [[lyrics.lines valueForKey:@"text"] componentsJoinedByString:@"\n"];
    NSString *head = [text substringToIndex:MIN(text.length, 16u)].lowercaseString;
    for (size_t index = 0; index < sizeof openings / sizeof *openings; index++) {
        if ([head hasPrefix:@(openings[index])]) {
            return YES;
        }
    }
    NSUInteger control = 0, letters = 0, digits = 0;
    for (NSUInteger index = 0; index < text.length; index++) {
        unichar c = [text characterAtIndex:index];
        control += (c < 0x20 && c != '\t' && c != '\n' && c != '\r' && c != '\f') || (c >= 0x7F && c < 0xA0);
        BOOL digit = VibeLyricsIsDigit(c), letter = (c >= 'A' && c <= 'F') || (c >= 'a' && c <= 'f');
        digits = digit || letter ? digits + digit : 0;
        letters = digit || letter ? letters + letter : 0;
        if (digits >= 64 && letters >= 64) {
            return YES;
        }
    }
    return control > 0 && control >= text.length / 100;
}

NSString *VibeLyricsFormatName(VibeLyricsFormat format) {
    switch (format) {
        case VibeLyricsFormatNone:
            return @"none";
        case VibeLyricsFormatPlain:
            return @"plain";
        case VibeLyricsFormatLRC:
            return @"lrc";
        case VibeLyricsFormatYRC:
            return @"yrc";
        case VibeLyricsFormatQRC:
            return @"qrc";
        case VibeLyricsFormatKRC:
            return @"krc";
        case VibeLyricsFormatLYS:
            return @"lys";
        case VibeLyricsFormatLYL:
            return @"lyl";
        case VibeLyricsFormatCues:
            return @"cues";
        case VibeLyricsFormatTTML:
            return @"ttml";
    }
    return @"unknown";
}

@implementation VibeLyricsReader

+ (NSString *)textFromData:(NSData *)data {
    return VibeLyricsTextFromData(data);
}

+ (VibeLyrics *)lyricsFromData:(NSData *)data {
    return [self lyricsFromData:data format:NULL];
}

+ (VibeLyrics *)lyricsFromData:(NSData *)data format:(VibeLyricsFormat *)format {
    VibeLyricsFormat ignored;
    format = format ?: &ignored;
    *format = VibeLyricsFormatNone;
    if (data.length == 0 || data.length > VibeLyricsMaxFileBytes) {
        return nil;
    }
    if (data.length >= 4 && memcmp(data.bytes, "krc1", 4) == 0) {
        *format = VibeLyricsFormatKRC;
        data = KRCText(data);
        if (!data) {
            return nil;
        }
    }
    NSString *text = [self textFromData:data];
    VibeLyricsBuilder *builder = [[VibeLyricsBuilder alloc] init];
    if (VibeLyricsTextIsTTML(text)) {
        *format = VibeLyricsFormatTTML;
        return VibeLyricsReadTTML(text, builder) ? [builder lyrics] : nil;
    }
    text = QRCContent(text) ?: text;
    NSUInteger length = text.length;
    NSMutableData *characters = [NSMutableData dataWithLength:length * sizeof(unichar)];
    unichar *c = characters.mutableBytes;
    [text getCharacters:c range:NSMakeRange(0, length)];
    if (VibeLyricsTextIsCues(c, length)) {
        *format = VibeLyricsFormatCues;
        return VibeLyricsReadCues(c, length, builder) ? [builder lyrics] : nil;
    }
    LyricsLineKind kind = LyricsLineKindLRC;
    VibeLyrics *lyrics = ReadLines(c, length, builder, &kind) ? [builder lyrics] : nil;
    switch (kind) {
        case LyricsLineKindLRC:
            *format = lyrics.synced ? VibeLyricsFormatLRC : lyrics ? VibeLyricsFormatPlain : VibeLyricsFormatNone;
            break;
        case LyricsLineKindYRC:
            *format = VibeLyricsFormatYRC;
            break;
        case LyricsLineKindQRC:
            *format = VibeLyricsFormatQRC;
            break;
        case LyricsLineKindKRC:
            *format = VibeLyricsFormatKRC;
            break;
        case LyricsLineKindLYS:
            *format = VibeLyricsFormatLYS;
            break;
        case LyricsLineKindLYL:
            *format = VibeLyricsFormatLYL;
            break;
    }
    return lyrics.synced || !LooksLikeData(lyrics) ? lyrics : nil;
}

@end
