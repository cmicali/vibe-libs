//
//  CueWindowMath.h
//  vibe-libs
//

#import <Foundation/Foundation.h>

// CD frames, the unit of a cue window.
static const NSUInteger kVibeCDFramesPerSecond = 75;

// Where a window's cue end lands in a file's frames: rounded at the file's
// rate, unclamped, or 0 for a window running to the file's end. Never derived
// from the length, which may be an estimate (a streaming MP3's): an end past
// where the stream really ends stops there anyway.
static inline int64_t VibeCueEndFrame(NSUInteger cueEnd, double sampleRate) {
    return cueEnd > 0 ? llround((double)cueEnd * sampleRate / kVibeCDFramesPerSecond) : 0;
}

// A listed length longer than this, a week, is a listing's mistake.
static const NSTimeInterval kVibeLongestExpectedDuration = 7 * 24 * 60 * 60;

// A file's length while its own is only an estimate: the longer of that and
// the `expectedDuration` its app's listing gives, in seconds. An estimate
// counted from the bytes so far starts at a few seconds and grows, and it can
// also grow past a listing that is short. A duration that can't be a length
// changes nothing.
static inline int64_t VibeExpectedFileLength(int64_t estimatedLength, NSTimeInterval expectedDuration,
                                             double sampleRate) {
    BOOL usable = expectedDuration > 0 && expectedDuration <= kVibeLongestExpectedDuration;
    return usable ? MAX(estimatedLength, llround(expectedDuration * sampleRate)) : estimatedLength;
}

// A track's window in file frames, from its cue window in CD frames (1/75 s):
// rounded at the file's rate, the two rows meeting at a marker round the same
// point, so they stay contiguous at a rate 75 does not divide. A cue end of 0,
// or one past the file's, is the file's end; empty when nothing is left.
// TRAP: against a length that is only an estimate (audio/Decode's file handle
// may say so) nothing is refused or cut short: the cue end stands, and
// a window to the file's end reaches a frame past its start at least; both
// clamp once the length settles.
static inline NSRange VibeCueWindow(NSUInteger cueStart, NSUInteger cueEnd, double sampleRate, int64_t fileLength,
                                    BOOL lengthIsEstimated) {
    int64_t start = llround((double)cueStart * sampleRate / kVibeCDFramesPerSecond);
    int64_t cue = VibeCueEndFrame(cueEnd, sampleRate);
    if (lengthIsEstimated) {
        fileLength = MAX(fileLength, cueEnd > 0 ? cue : start + 1);
    }
    int64_t end = cueEnd > 0 ? MIN(cue, fileLength) : fileLength;
    return start < end ? NSMakeRange((NSUInteger)start, (NSUInteger)(end - start)) : NSMakeRange(0, 0);
}
