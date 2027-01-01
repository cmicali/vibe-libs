//
//  AudioKeyAnalyzer.h
//  vibe-libs
//
//  A streaming musical-key estimator fed by the waveform loader's decode
//  pass, exactly like AudioBPMAnalyzer, so key detection never costs a second
//  full-file read. Feed it mono float32 buffers in file order, then call
//  finish once at end of file.
//
//  The method: a vDSP FFT over ~0.75-second Hann frames at a half-frame hop.
//  The magnitudes are summed over the track, each frame normalized to one
//  vote. finish() measures the track's tuning and folds the sum onto 72 notes
//  from A1 at that tuning. Each of the 24 keys scores the correlation of the
//  12-bin chroma with its key profile (Sha'ath's EDM-tuned revision of the
//  Krumhansl-Schmuckler profiles), plus a fitted weight for each note by its
//  octave. It returns VibeMusicalKeyNone when no key's profile correlates.
//

#import <Foundation/Foundation.h>
#import "MusicalKey.h"

NS_ASSUME_NONNULL_BEGIN

@interface AudioKeyAnalyzer : NSObject

- (instancetype)initWithSampleRate:(double)sampleRate;

// Mono float32, such as a waveform loader's mono mix. Any frame count per call.
- (void)appendMonoSamples:(const float *)samples frameCount:(NSUInteger)frameCount;

// The estimated key, or VibeMusicalKeyNone if undetectable. Call it once,
// after every sample has been fed in.
- (VibeMusicalKey)finish;

// Valid after finish: how far the track sits from equal temperament at A 440,
// in cents, from -50 to 50. It is 0 when the track's pitches don't agree on a
// tuning. finish corrects for it.
@property (readonly) double tuningCents;

// Valid after finish, for fitting the weights: each note's summed energy, six
// octaves from A1, each from its C to its B by pitch class.
@property (readonly) NSArray<NSNumber *> *noteEnergies;

@end

NS_ASSUME_NONNULL_END
