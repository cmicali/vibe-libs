//
//  AudioWaveformObserver.h
//  vibe-libs
//
//  What rides a waveform decode beside the summary. The app attaches
//  observers to its requests (VibeWaveformAnalysis.observers), and the loader
//  knows nothing of what they compute.
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

// One decode's share of an observer. It takes the decode's mono blocks in
// stream order, then gives its result once.
@protocol AudioWaveformSink <NSObject>

// Mono float32, from AudioWaveformMonoMix. Any frame count per call.
- (void)appendMonoSamples:(const float *)samples frameCount:(NSUInteger)frameCount;

@optional
// The decode's channels, interleaved L0 R0 L1 R1 and so on, for a sink that
// mixes them its own way. A sink that has it gets every block this way, and
// never as mono.
- (void)appendInterleavedSamples:(const float *)samples
                      frameCount:(NSUInteger)frameCount
                    channelCount:(NSUInteger)channelCount;
@required

// Asked once, after the last block, and only of a complete decode. The cache
// files it beside the summary under the observer's identifier. A filed
// result must be a property-list object: an NSNumber, NSString, NSDate or
// NSData, or an NSArray or NSDictionary (string keys) of those. Anything
// else is a programming error, which asserts in Debug and is dropped in
// Release. An unfiled result (filesResult NO) may be any object.
- (id)waveformResult;

@end

typedef id<AudioWaveformSink> _Nonnull (^AudioWaveformSinkFactory)(double sampleRate, NSRange window);

@interface AudioWaveformObserver : NSObject

// The identifier names the result in the archive. An app versions an
// observer by changing its identifier, so a changed algorithm leaves old
// results uncovered and nothing else needs a bump. The block makes one sink
// per decode, given the file's rate and the window's frames.
- (instancetype)initWithIdentifier:(NSString *)identifier
                       sinkFactory:(AudioWaveformSinkFactory)sinkFactory;

// filesResult NO makes an observer whose result is delivered but never
// filed: for a result too large to keep, or one the app keeps elsewhere. No
// entry holds it, so it never makes a lookup miss, never cancels a decode a
// request would join, and never adds a decode of its own to a load or a
// waveform scan. It rides the decodes those run anyway. A scan for results
// alone (scanResultsForTrack:) is how an app asks for it on a file whose
// entry is filed: that decode runs it and nothing the entry already holds.
// TRAP: no entry ever holds its result. So a scan for results alone that
// lists it always decodes, and every load or scan that decodes runs it. An
// app lists it only on the requests that want it.
- (instancetype)initWithIdentifier:(NSString *)identifier
                       filesResult:(BOOL)filesResult
                       sinkFactory:(AudioWaveformSinkFactory)sinkFactory NS_DESIGNATED_INITIALIZER;
- (instancetype)init NS_UNAVAILABLE;

@property (nonatomic, readonly, copy) NSString *identifier;
@property (nonatomic, readonly) BOOL filesResult;

- (id<AudioWaveformSink>)sinkForSampleRate:(double)sampleRate window:(NSRange)window;

@end

NS_ASSUME_NONNULL_END
