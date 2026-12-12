//
//  VibeLyricsTimingRules.h
//  vibe-libs
//
//  When each line and word of synced lyrics lights, in song seconds. NAN means
//  an unknown time, and a duration of 0 or less means an unknown length.
//

#import <Foundation/Foundation.h>

#include <math.h>

NS_ASSUME_NONNULL_BEGIN

// The index of the last start at or before time. NSNotFound before the first
// start, for no starts, and for a NAN time. starts are sorted.
static inline NSUInteger VibeLyricsLineIndexAtTime(const double *_Nullable starts, NSUInteger count, double time) {
    if (count == 0 || !(time >= starts[0])) {
        return NSNotFound;
    }
    NSUInteger low = 0, high = count;
    while (high - low > 1) {
        NSUInteger middle = low + (high - low) / 2;
        if (starts[middle] <= time) {
            low = middle;
        } else {
            high = middle;
        }
    }
    return low;
}

// Where the line at index stops lighting: the next start strictly after its
// own, a timed blank line's included. With no later start, the duration when
// it is above 0 and after the line's start, else NAN.
static inline double VibeLyricsLineEnd(const double *starts, NSUInteger count, NSUInteger index, double duration) {
    // The first start above this one, by binary search, since thousands of
    // lines may share one time.
    NSUInteger low = index + 1, high = count;
    while (low < high) {
        NSUInteger middle = low + (high - low) / 2;
        if (starts[middle] > starts[index]) {
            high = middle;
        } else {
            low = middle + 1;
        }
    }
    if (low < count) {
        return starts[low];
    }
    return duration > 0 && duration > starts[index] ? duration : NAN;
}

// YES when an occurrence lights word by word. NO, so it lights as a whole
// line, when it has no words, or when a word's start goes backwards, falls
// before the line's start or at or after its end, or comes after the closing
// time. offsets and closingOffset count from lineStart. A NAN lineEnd or
// closingOffset is unknown, and limits nothing.
static inline BOOL VibeLyricsLightsWordByWord(double lineStart, double lineEnd, const double *_Nullable offsets,
                                              NSUInteger count, double closingOffset) {
    if (count == 0) {
        return NO;
    }
    for (NSUInteger index = 0; index < count; index++) {
        if (offsets[index] < 0 || lineStart + offsets[index] >= lineEnd || offsets[index] > closingOffset) {
            return NO;
        }
        if (index > 0 && offsets[index] < offsets[index - 1]) {
            return NO;
        }
    }
    return YES;
}

// Where word index stops lighting: the next word's start. The last word ends
// at the closing time, else at lineEnd, else at its own start, so it lights
// at once. No word ends after a known lineEnd.
static inline double VibeLyricsWordEnd(double lineStart, double lineEnd, const double *offsets, NSUInteger count,
                                       NSUInteger index, double closingOffset) {
    double end;
    if (index + 1 < count) {
        end = lineStart + offsets[index + 1];
    } else if (!isnan(closingOffset)) {
        end = lineStart + closingOffset;
    } else if (!isnan(lineEnd)) {
        end = lineEnd;
    } else {
        end = lineStart + offsets[index];
    }
    return end > lineEnd ? lineEnd : end;
}

NS_ASSUME_NONNULL_END
