//
//  AudioBeatGridAnalyzer.h
//  vibe-libs
//
//  A streaming beat grid finder, fed like AudioBPMAnalyzer and beside it:
//  make one at the file's sample rate, feed it mono float32 blocks of any size
//  in file order, and call finish once at the end of the file.
//
//  It feeds an AudioBPMAnalyzer of its own, so its tempo is exactly the one
//  the tempo analyzer answers for the same samples. Beside it, it keeps two
//  envelopes one millisecond apart: the attack of the energy from 2 to 8 kHz,
//  and below 150 Hz. At finish it fits one line through the high band's
//  attacks at the tempo's beats, across the whole track, and drops the beats
//  that miss. Then it checks the low band, where a kick is, against the same
//  grid moved half a beat, and moves the grid when the other side wins
//  clearly. Last it finds the bar's first beat, from where the music comes in,
//  the kick's and the snare's pattern across the bar, and where both bands
//  change, and says how sure it is in barConfidence. A bar below 0.5 is a
//  guess. Each grid has four beats a bar.
//

#import <Foundation/Foundation.h>
#import "AudioBeatGrid.h"

NS_ASSUME_NONNULL_BEGIN

@interface AudioBeatGridAnalyzer : NSObject

- (instancetype)initWithSampleRate:(double)sampleRate;
- (instancetype)init NS_UNAVAILABLE;

// Mono float32, such as a waveform loader's mono mix. Any frame count per call.
- (void)appendMonoSamples:(const float *)samples frameCount:(NSUInteger)frameCount;

// Three grids: at the tempo the tempo analyzer answers, at half of it, and at
// double it, in that order. An app shows the one whose tempo matches the
// tempo it shows. Empty where the tempo analyzer answers 0. Call it once,
// after every sample has been fed in.
- (NSArray<AudioBeatGrid *> *)finish;

// What the tempo analyzer answered, valid after finish: the same value an
// AudioBPMAnalyzer fed the same samples answers.
@property (nonatomic, readonly) float tempo;

@end

NS_ASSUME_NONNULL_END
