//
//  AudioBPMAnalyzer.h
//  vibe-libs
//
//  A streaming tempo estimator fed by the waveform loader's decode pass, so
//  that BPM detection never costs a second full-file read. Feed it mono
//  float32 buffers in file order — the loader downmixes each decode buffer
//  once and shares it with the waveform chunker — then call finish once at end
//  of file.
//
//  The method: a spectral-flux onset-strength envelope, built with a vDSP FFT
//  over 1024-sample frames at a 512 hop, accumulates during streaming. finish()
//  then detrends the envelope, autocorrelates it over the 60-200 BPM lag
//  range, scores each candidate with a harmonic comb at the lag and twice and
//  three times it, which suppresses half- and double-tempo errors, rescores
//  the candidate family with a time-domain phase comb, and sharpens the
//  winner's fractional period with a tolerance-free interpolated fine pass,
//  landing within about ±0.01 BPM on a steady tempo. It returns 0 when the
//  track is too short, or when the tempo peak is not prominent enough to
//  trust, as with ambient music, rubato or speech.
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface AudioBPMAnalyzer : NSObject

- (instancetype)initWithSampleRate:(double)sampleRate;

// Mono float32, such as a waveform loader's mono mix. Any frame count per call.
- (void)appendMonoSamples:(const float *)samples frameCount:(NSUInteger)frameCount;

// The estimated tempo in BPM, or 0 if undetectable. Call it once, after every
// sample has been fed in.
- (float)finish;

// The tempos the analyzer weighed, in BPM, likeliest first, so an app can
// offer the others when the first is wrong. The first is what finish answers.
// Each is at least 4% from every likelier one, and there are at most five.
// Empty where finish answers 0. Call it instead of finish, never as well.
- (NSArray<NSNumber *> *)finishRanked;

// Every candidate the picker weighed in finish, in the order weighed: its
// coarse tempo in BPM, then each picker feature, in kPickerWeights' order. An
// app reports these with a tempo it trusts, so the picker can be refitted
// without the audio. Empty before finish.
@property (nonatomic, readonly, copy) NSArray<NSArray<NSNumber *> *> *weighedCandidates;

// An analyzed tempo moved an octave when a genre tag says it slipped: hip-hop
// and R&B above 150 BPM are halved, drum and bass below 120 and house, techno
// and trance below 95 are doubled. Any other genre, a nil one, or a tempo of 0
// is returned as it is. Never apply it to a tagged tempo.
+ (float)tempo:(float)tempo atOctaveForGenre:(nullable NSString *)genre;

@end

NS_ASSUME_NONNULL_END
