//
//  VibeLyricsCues.m
//  vibe-libs
//

#import "VibeLyricsCues.h"

#import "VibeLyricsBuilder.h"
#import "VibeLyricsScan.h"

// The next line at *next, trimmed. *next moves past its ending.
static NSRange NextLine(const unichar *c, NSUInteger *next, NSUInteger length) {
    NSUInteger start = *next, end = start;
    while (end < length && c[end] != '\n' && c[end] != '\r') {
        end++;
    }
    *next = MIN(length, end + ((end + 1 < length && c[end] == '\r' && c[end + 1] == '\n') ? 2 : 1));
    while (start < end && VibeLyricsIsSpace(c[start])) {
        start++;
    }
    while (end > start && VibeLyricsIsSpace(c[end - 1])) {
        end--;
    }
    return NSMakeRange(start, end - start);
}

// A cue's time line, hh:mm:ss,fff --> hh:mm:ss,fff. What follows is WebVTT's
// settings, or SRT's place on screen.
static BOOL ReadCueTimes(const unichar *c, NSRange line, int64_t *start, int64_t *stop) {
    NSUInteger p = line.location, end = NSMaxRange(line), parts = 0;
    if (!VibeLyricsReadClock(c, &p, end, start, &parts) || parts < 2) {
        return NO;
    }
    while (p < end && VibeLyricsIsSpace(c[p])) {
        p++;
    }
    if (end - p < 3 || c[p] != '-' || c[p + 1] != '-' || c[p + 2] != '>') {
        return NO;
    }
    p += 3;
    while (p < end && VibeLyricsIsSpace(c[p])) {
        p++;
    }
    return VibeLyricsReadClock(c, &p, end, stop, &parts) && parts >= 2;
}

static BOOL HasPrefix(const unichar *c, NSUInteger pos, NSUInteger end, const char *prefix) {
    for (; *prefix; prefix++, pos++) {
        if (pos >= end || c[pos] != (unichar)*prefix) {
            return NO;
        }
    }
    return YES;
}

BOOL VibeLyricsTextIsCues(const unichar *c, NSUInteger length) {
    NSUInteger next = 0;
    NSRange line = NSMakeRange(0, 0);
    while (next < length && line.length == 0) {
        line = NextLine(c, &next, length);
    }
    int64_t start = 0, stop = 0;
    if (HasPrefix(c, line.location, NSMaxRange(line), "WEBVTT") || ReadCueTimes(c, line, &start, &stop)) {
        return YES;
    }
    for (NSUInteger p = line.location; p < NSMaxRange(line); p++) {
        if (!VibeLyricsIsDigit(c[p])) {
            return NO;
        }
    }
    return next < length && ReadCueTimes(c, NextLine(c, &next, length), &start, &stop);
}

// Appends a line of a cue's text, without its tags.
static void AppendCueText(const unichar *c, NSRange line, NSMutableData *text, NSMutableData *words) {
    static const struct {
        const char *name;
        unichar character;
    } entities[] = {{"&amp;", '&'}, {"&lt;", '<'}, {"&gt;", '>'}, {"&nbsp;", ' '}, {"&lrm;", 0}, {"&rlm;", 0}};
    NSUInteger p = line.location, end = NSMaxRange(line);
    // TRAP: once no > or } is ahead, none is looked for again. A line of a
    // million unclosed tags took minutes.
    BOOL angleCloses = YES, braceCloses = YES;
    while (p < end) {
        unichar character = c[p];
        if (character == '<') {
            NSUInteger inside = p + 1, parts = 0;
            VibeLyricsWordTime word = {0, text.length / sizeof(unichar)};
            if (VibeLyricsReadClock(c, &inside, end, &word.milliseconds, &parts) && parts >= 2 && inside < end
                && c[inside] == '>') {
                [words appendBytes:&word length:sizeof word];
                p = inside + 1;
                continue;
            }
        }
        // <i>, </i>, <v Name>, and SRT's {\an8}. Any other < or { is text.
        unichar after = p + 1 < end ? c[p + 1] : 0;
        BOOL tag = character == '<' && (after == '/' || (after >= 'a' && after <= 'z') || (after >= 'A' && after <= 'Z'));
        BOOL *closes = tag ? &angleCloses : &braceCloses;
        if (*closes && (tag || (character == '{' && after == '\\'))) {
            NSUInteger close = p;
            while (close < end && c[close] != (tag ? '>' : '}')) {
                close++;
            }
            if (close < end) {
                p = close + 1;
                continue;
            }
            *closes = NO;
        }
        NSUInteger width = 1;
        for (size_t index = 0; character == '&' && index < sizeof entities / sizeof *entities; index++) {
            if (HasPrefix(c, p, end, entities[index].name)) {
                character = entities[index].character;
                width = strlen(entities[index].name);
            }
        }
        if (character) {
            [text appendBytes:&character length:sizeof character];
        }
        p += width;
    }
}

BOOL VibeLyricsReadCues(const unichar *c, NSUInteger length, VibeLyricsBuilder *builder) {
    NSMutableData *text = [NSMutableData data];
    NSMutableData *words = [NSMutableData data];
    NSUInteger next = 0;
    while (next < length) {
        int64_t start = 0, stop = 0;
        if (!ReadCueTimes(c, NextLine(c, &next, length), &start, &stop)) {
            continue;
        }
        text.length = 0;
        words.length = 0;
        while (next < length) {
            NSUInteger after = next;
            NSRange line = NextLine(c, &after, length);
            int64_t ignored = 0;
            // A blank line ends a cue. So does the next cue's time, in a file
            // that left the blank line out.
            if (line.length == 0 || ReadCueTimes(c, line, &ignored, &ignored)) {
                break;
            }
            next = after;
            if (text.length > 0) {
                unichar space = ' ';
                [text appendBytes:&space length:sizeof space];
            }
            AppendCueText(c, line, text, words);
        }
        // The cue's end closes its last word.
        if (words.length > 0) {
            VibeLyricsWordTime closing = {stop, text.length / sizeof(unichar)};
            [words appendBytes:&closing length:sizeof closing];
        }
        // A cue with no text shows nothing, as no cue does.
        if (text.length > 0
            && ![builder addText:text.bytes length:text.length / sizeof(unichar) words:words.bytes
                       wordCount:words.length / sizeof(VibeLyricsWordTime) starts:&start startCount:1 end:stop]) {
            return NO;
        }
    }
    return YES;
}
