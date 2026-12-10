//
//  AudioWaveformColumnObserverTests.mm
//  vibe-libs
//
//  Columns bound to a decode as an observer whose result is never filed,
//  through the real cache and loader, in the three ways an app uses them:
//  off, on from a file's first decode, and turned on for files whose entry
//  is filed. A recording observer stands in for the filed analyses, such as
//  tempo and key. The binding is the test's, as it is an app's.
//

#import <XCTest/XCTest.h>
#import <objc/runtime.h>

#import "AudioFileFixtures.h"
#import "AudioWaveform.h"
#import "AudioWaveformCache.h"
#import "AudioWaveformLoader+Debug.h"
#import "AudioWaveformObserver.h"
#import "NSURL+Hash.h"
#import "VibeTestNegativeWindow.h"
#import "VibeTestTrack.h"
#import "VibeWaveformColumns.h"
#import "WaveformLoadingTestSupport.h"

#include <atomic>
#include <cmath>
#include <vector>

static NSString *const kColumnsIdentifier = @"test.columns";
static std::atomic<NSUInteger> sColumnSinks{0};

@interface ColumnsTestSink : NSObject <AudioWaveformSink>
@property (nonatomic) VibeWaveformColumnBuilder *builder;
@end

@implementation ColumnsTestSink

- (void)appendMonoSamples:(const float *)samples frameCount:(NSUInteger)frameCount {
    [_builder appendMonoSamples:samples frameCount:frameCount];
}

- (id)waveformResult {
    return [_builder finish];
}

@end

// A sink that takes the decode's channels and mixes them by its builder's rule.
@interface ColumnsChannelsTestSink : ColumnsTestSink
@end

@implementation ColumnsChannelsTestSink

- (void)appendMonoSamples:(const float *)samples frameCount:(NSUInteger)frameCount {
    NSAssert(NO, @"a sink that takes the channels never gets the mix");
}

- (void)appendInterleavedSamples:(const float *)samples
                      frameCount:(NSUInteger)frameCount
                    channelCount:(NSUInteger)channelCount {
    [self.builder appendInterleavedSamples:samples frameCount:frameCount channelCount:channelCount];
}

@end

// 150 columns a second, a 150 Hz low-pass, and three bands.
static AudioWaveformObserver *ColumnsObserver(void) {
    return [[AudioWaveformObserver alloc] initWithIdentifier:kColumnsIdentifier filesResult:NO
                                                 sinkFactory:^id<AudioWaveformSink>(double sampleRate, NSRange window) {
        sColumnSinks++;
        ColumnsTestSink *sink = [ColumnsTestSink new];
        sink.builder = [[VibeWaveformColumnBuilder alloc]
            initWithSampleRate:sampleRate columnsPerSecond:150 lowPassHz:150
                      bandSets:@[@[[VibeWaveformColumnBand bandFrom:0 to:300],
                                   [VibeWaveformColumnBand bandFrom:250 to:1200],
                                   [VibeWaveformColumnBand bandFrom:3000 to:9000]]]];
        return sink;
    }];
}

@interface AudioWaveformColumnObserverTests : XCTestCase
@end

@implementation AudioWaveformColumnObserverTests {
    NSURL *_directory;
    WaveformForeground *_foreground;
    WaveformRecordingObserver *_filed;
    AudioWaveformObserver *_columns;
    ObserverCacheRecorder *_recorder;
    AudioWaveformCache *_cache;
    VibeWaveformAnalysis _analysis;
}

- (void)setUp {
    [super setUp];
    _directory = [NSURL fileURLWithPath:[NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString]];
    [NSFileManager.defaultManager createDirectoryAtURL:_directory withIntermediateDirectories:YES attributes:nil error:nil];
    _foreground = [WaveformForeground new];
    _filed = [[WaveformRecordingObserver alloc] initWithIdentifier:@"test.filed"];
    _columns = ColumnsObserver();
    sColumnSinks = 0;
    _cache = [self cacheNamed:@"cache"];
    _recorder = (ObserverCacheRecorder *)_cache.delegate;
    _analysis = (VibeWaveformAnalysis){.observers = @[_filed.observer]};
}

- (void)tearDown {
    _cache = nil;
    [NSFileManager.defaultManager removeItemAtURL:_directory error:nil];
    [super tearDown];
}

- (AudioWaveformCache *)cacheNamed:(NSString *)name {
    AudioWaveformCache *cache = [[AudioWaveformCache alloc] initWithRootPath:[_directory URLByAppendingPathComponent:name].path];
    ObserverCacheRecorder *recorder = [ObserverCacheRecorder new];
    objc_setAssociatedObject(cache, @selector(cacheNamed:), recorder, OBJC_ASSOCIATION_RETAIN);
    cache.delegate = recorder;
    cache.materializationCoordinator = _foreground.coordinator;
    __weak AudioWaveformColumnObserverTests *weakSelf = self;
    cache.analysisProvider = ^VibeWaveformAnalysis {
        AudioWaveformColumnObserverTests *strongSelf = weakSelf;
        return strongSelf ? strongSelf->_analysis : (VibeWaveformAnalysis){};
    };
    return cache;
}

- (VibeTestTrack *)trackNamed:(NSString *)name seconds:(double)seconds {
    NSURL *url = VibeWriteNoiseWAV([_directory URLByAppendingPathComponent:name], seconds, 5);
    XCTAssertNotNil(url);
    return [VibeTestTrack withURL:url];
}

- (void)want:(NSArray<AudioWaveformObserver *> *)observers {
    _analysis = (VibeWaveformAnalysis){.observers = observers};
}

- (BOOL)scan:(VibeTestTrack *)track resultsOnly:(BOOL)resultsOnly in:(AudioWaveformCache *)cache {
    __block NSNumber *answer = nil;
    void (^done)(BOOL) = ^(BOOL ok) { answer = @(ok); };
    if (resultsOnly) {
        [cache scanResultsForTrack:track completion:done];
    }
    else {
        [cache scanWaveformForTrack:track completion:done];
    }
    XCTAssertTrue(WaveformSpinUntil(^BOOL { return answer != nil; }));
    return answer.boolValue;
}

// The filed entry, as the cache reads it, archived as the store keeps it.
- (NSData *)entryOf:(VibeTestTrack *)track in:(AudioWaveformCache *)cache {
    CodableAudioWaveform *found = WaveformFiledEntry(cache, track);
    XCTAssertNil(found.unfiledResults, @"an entry read from disk holds no unfiled result");
    return found ? [NSKeyedArchiver archivedDataWithRootObject:found requiringSecureCoding:NO error:nil] : nil;
}

- (VibeWaveformColumns *)columnsIn:(NSDictionary *)results {
    return results[kColumnsIdentifier];
}

// How many deliveries carried the columns.
- (NSUInteger)columnDeliveries {
    NSUInteger count = 0;
    for (NSDictionary *results in _recorder.results) {
        count += results[kColumnsIdentifier] != nil;
    }
    return count;
}

static BOOL SameColumns(VibeWaveformColumns *a, VibeWaveformColumns *b) {
    const size_t n = a.count;
    if (n != b.count || a.firstColumn != b.firstColumn || (a.lowPass == NULL) != (b.lowPass == NULL)
            || memcmp(a.frames, b.frames, n * sizeof(uint32_t)) || memcmp(a.mixHigh, b.mixHigh, n * sizeof(float))
            || memcmp(a.mixLow, b.mixLow, n * sizeof(float))
            || (a.lowPass && memcmp(a.lowPass, b.lowPass, n * sizeof(float)))) {
        return NO;
    }
    for (NSUInteger band = 0; band < [a bandCountInSet:0]; band++) {
        if (memcmp([a peakOfBand:band inSet:0], [b peakOfBand:band inSet:0], n * sizeof(float))
                || memcmp([a leadOfBand:band inSet:0], [b leadOfBand:band inSet:0], n * sizeof(float))) {
            return NO;
        }
    }
    return YES;
}

#pragma mark - Off

// A request that doesn't list the columns makes no sink, so no filter runs
// and nothing is allocated for them. Listing them changes nothing filed: the
// entry is the same bytes as one decoded without them.
- (void)testOffRunsNothingAndListingThemFilesTheSameEntry {
    VibeTestTrack *track = [self trackNamed:@"off.wav" seconds:3];
    XCTAssertTrue([self scan:track resultsOnly:NO in:_cache]);
    XCTAssertEqual(sColumnSinks.load(), 0u, @"off makes no column sink");
    XCTAssertNil(_recorder.results.lastObject[kColumnsIdentifier]);
    NSData *plain = [self entryOf:track in:_cache];
    XCTAssertNotNil(plain);

    [self want:@[_filed.observer, _columns]];
    AudioWaveformCache *other = [self cacheNamed:@"other"];
    XCTAssertTrue([self scan:track resultsOnly:NO in:other]);
    XCTAssertEqual(sColumnSinks.load(), 1u);
    XCTAssertEqualObjects([self entryOf:track in:other], plain, @"the columns are never filed");
}

#pragma mark - On from the start

// A file's first decode gives the summary, the filed results, and the
// columns, in one pass. Only the summary and the filed results are filed.
- (void)testOnFromTheStartOneDecodeGivesEverything {
    [self want:@[_filed.observer, _columns]];
    VibeTestTrack *track = [self trackNamed:@"first.wav" seconds:3];
    [AudioLoadTiming reset];
    XCTAssertTrue([self scan:track resultsOnly:NO in:_cache]);
    XCTAssertEqual(_filed.sinks.count, 1u);
    XCTAssertEqual(sColumnSinks.load(), 1u, @"one decode ran both");
    NSDictionary *timed = [AudioLoadTiming newestJSONForPath:track.url.path][@"observers"];
    XCTAssertEqualObjects([NSSet setWithArray:timed.allKeys], ([NSSet setWithObjects:@"test.filed", kColumnsIdentifier, nil]));

    NSDictionary *results = _recorder.results.lastObject;
    XCTAssertEqualObjects(results[@"test.filed"], @(44100 * 3));
    VibeWaveformColumns *columns = [self columnsIn:results];
    XCTAssertEqual(columns.count, 450u, @"150 a second");
    XCTAssertTrue(columns.lowPass != NULL);
    float loudest = 0;
    for (NSUInteger k = 0; k < columns.count; k++) {
        loudest = MAX(loudest, MAX(columns.mixHigh[k], -columns.mixLow[k]));
    }
    XCTAssertGreaterThan(loudest, 0.1f, @"the noise's columns");

    NSKeyedUnarchiver *reader = [[NSKeyedUnarchiver alloc] initForReadingFromData:[self entryOf:track in:_cache] error:nil];
    reader.requiresSecureCoding = NO;
    CodableAudioWaveform *entry = [reader decodeObjectForKey:NSKeyedArchiveRootObjectKey];
    XCTAssertEqualObjects(entry.results.allKeys, @[@"test.filed"], @"the columns stay out of the entry");

    // A load of the filed entry hits. The columns never make it decode.
    [_cache loadWaveformForTrack:track];
    XCTAssertTrue(WaveformSpinUntil(^BOOL { return self->_recorder.completedTracks.count == 1; }));
    XCTAssertEqual(sColumnSinks.load(), 1u, @"a load never decodes for the columns alone");
    XCTAssertEqual(_filed.sinks.count, 1u);
}

#pragma mark - Turned on later

// For a file whose entry holds the filed results, a scan for results alone
// decodes for the columns and nothing else: no filed observer runs again,
// no summary is built, and the entry on disk stays the same bytes.
- (void)testTurnedOnLaterDecodesOnlyTheColumns {
    VibeTestTrack *track = [self trackNamed:@"later.wav" seconds:3];
    XCTAssertTrue([self scan:track resultsOnly:NO in:_cache]);
    NSData *before = [self entryOf:track in:_cache];
    XCTAssertEqual(_filed.sinks.count, 1u);

    [self want:@[_filed.observer, _columns]];
    [AudioLoadTiming reset];
    XCTAssertTrue([self scan:track resultsOnly:YES in:_cache]);
    XCTAssertEqual(_filed.sinks.count, 1u, @"the filed results are not redone");
    XCTAssertEqual(sColumnSinks.load(), 1u);
    NSDictionary *timed = [AudioLoadTiming newestJSONForPath:track.url.path];
    XCTAssertEqualObjects([timed[@"observers"] allKeys], @[kColumnsIdentifier], @"the decode ran the columns alone");
    XCTAssertLessThan([timed[@"chunkSeconds"] doubleValue], 0.05, @"and built no summary");

    NSDictionary *results = _recorder.results.lastObject;
    XCTAssertEqualObjects(results[@"test.filed"], @(44100 * 3), @"the entry's results come with them");
    XCTAssertEqual([self columnsIn:results].count, 450u);
    XCTAssertEqualObjects([self entryOf:track in:_cache], before, @"the entry is not refiled");

    // No entry holds them, so each scan for them decodes them again.
    XCTAssertTrue([self scan:track resultsOnly:YES in:_cache]);
    XCTAssertEqual(sColumnSinks.load(), 2u);
    XCTAssertEqual(_filed.sinks.count, 1u);

    // Their columns are the same as the first decode's.
    AudioWaveformCache *fresh = [self cacheNamed:@"fresh"];
    XCTAssertTrue([self scan:track resultsOnly:NO in:fresh]);
    ObserverCacheRecorder *freshRecorder = (ObserverCacheRecorder *)fresh.delegate;
    XCTAssertTrue(SameColumns([self columnsIn:freshRecorder.results.lastObject], [self columnsIn:results]));
}

#pragma mark - A scan beside a load

// A scan for the columns that finds a load decoding them waits on it. The
// load delivers them, so the scan ends there: one decode, one delivery.
- (void)testAScanBesideALoadThatRunsTheColumnsTakesItsDelivery {
    [self want:@[_filed.observer, _columns]];
    VibeTestTrack *track = [self trackNamed:@"beside.wav" seconds:3];
    [_filed holdNextDecode];
    __block BOOL loaded = NO;
    [_cache loadWaveformForTrack:track filed:^(BOOL done) { loaded = done; }];
    XCTAssertTrue([_filed awaitHeld]);
    __block NSNumber *answer = nil;
    [_cache scanResultsForTrack:[VibeTestTrack withURL:track.url] completion:^(BOOL ok) { answer = @(ok); }];
    // The scan finds the load's claim on main, so give it the turn.
    WaveformSpinFor(0.5);
    [_filed resume];
    XCTAssertTrue(WaveformSpinUntil(^BOOL { return answer != nil; }));
    XCTAssertTrue(answer.boolValue);
    XCTAssertTrue(loaded);
    XCTAssertEqual(sColumnSinks.load(), 1u, @"one decode");
    XCTAssertEqual([self columnDeliveries], 1u, @"one delivery");
}

// Replaces a track's file with another version, as a download would.
- (void)replace:(VibeTestTrack *)track seconds:(double)seconds {
    NSURL *next = VibeWriteNoiseWAV([_directory URLByAppendingPathComponent:@"next.wav"], seconds, 6);
    XCTAssertEqual(rename(next.fileSystemRepresentation, track.url.fileSystemRepresentation), 0);
    [NSURL invalidateMemoizedCacheKeys];
}

// A load whose file changes under it retries under the new version, and the
// scan beside it moves to the retry's claim. A retry that runs the columns
// delivers them, so the scan ends with it: the stale decode, then the
// retry's, and no third.
- (void)testAScanBesideALoadThatRetriesTakesTheRetrysDelivery {
    [self want:@[_filed.observer, _columns]];
    VibeTestTrack *track = [self trackNamed:@"retried.wav" seconds:3];
    [_filed holdNextDecode];
    [_cache loadWaveformForTrack:track];
    XCTAssertTrue([_filed awaitHeld]);
    __block NSNumber *answer = nil;
    [_cache scanResultsForTrack:[VibeTestTrack withURL:track.url] completion:^(BOOL ok) { answer = @(ok); }];
    WaveformSpinFor(0.5);
    [self replace:track seconds:4];
    [_filed resume];
    XCTAssertTrue(WaveformSpinUntil(^BOOL { return answer != nil; }));
    XCTAssertTrue(answer.boolValue);
    WaveformSpinFor(kVibeTestNegativeWindow);
    XCTAssertEqual(sColumnSinks.load(), 2u, @"the stale decode, then the retry's");
    XCTAssertEqual([self columnDeliveries], 1u, @"the retry's alone");
}

// A retry that no longer runs the columns can't deliver them, so the scan
// decodes them itself once the retry files.
- (void)testAScanBesideARetryWithoutTheColumnsDecodesThemAfter {
    [self want:@[_filed.observer, _columns]];
    VibeTestTrack *track = [self trackNamed:@"dropped.wav" seconds:3];
    [_filed holdNextDecode];
    [_cache loadWaveformForTrack:track];
    XCTAssertTrue([_filed awaitHeld]);
    __block NSNumber *answer = nil;
    [_cache scanResultsForTrack:[VibeTestTrack withURL:track.url] completion:^(BOOL ok) { answer = @(ok); }];
    WaveformSpinFor(0.5);
    [self want:@[_filed.observer]];
    [self replace:track seconds:4];
    [_filed resume];
    XCTAssertTrue(WaveformSpinUntil(^BOOL { return answer != nil; }));
    XCTAssertTrue(answer.boolValue);
    WaveformSpinFor(kVibeTestNegativeWindow);
    XCTAssertEqual(sColumnSinks.load(), 2u, @"the stale decode, then the scan's");
    XCTAssertEqual([self columnDeliveries], 1u, @"the scan's");
}

// A load that doesn't run the columns can't deliver them, so the scan
// decodes them once the load has filed.
- (void)testAScanBesideALoadWithoutTheColumnsDecodesThemAfter {
    VibeTestTrack *track = [self trackNamed:@"without.wav" seconds:3];
    [_filed holdNextDecode];
    __block BOOL loaded = NO;
    [_cache loadWaveformForTrack:track filed:^(BOOL done) { loaded = done; }];
    XCTAssertTrue([_filed awaitHeld]);
    [self want:@[_filed.observer, _columns]];
    __block NSNumber *answer = nil;
    [_cache scanResultsForTrack:[VibeTestTrack withURL:track.url] completion:^(BOOL ok) { answer = @(ok); }];
    WaveformSpinFor(0.5);
    [_filed resume];
    XCTAssertTrue(WaveformSpinUntil(^BOOL { return answer != nil; }));
    XCTAssertTrue(answer.boolValue);
    XCTAssertTrue(loaded);
    XCTAssertEqual(_filed.sinks.count, 1u, @"the filed result is the load's");
    XCTAssertEqual(sColumnSinks.load(), 1u);
    XCTAssertEqual([self columnDeliveries], 1u);
}

// A filed result the entry lacks is decoded alone the same way, and, as a
// scan for results alone always has, files nothing.
- (void)testAScanForResultsDecodesOnlyWhatTheEntryLacks {
    VibeTestTrack *track = [self trackNamed:@"lacks.wav" seconds:2];
    XCTAssertTrue([self scan:track resultsOnly:NO in:_cache]);
    NSData *before = [self entryOf:track in:_cache];

    WaveformRecordingObserver *added = [[WaveformRecordingObserver alloc] initWithIdentifier:@"test.added"];
    [self want:@[_filed.observer, added.observer]];
    XCTAssertTrue([self scan:track resultsOnly:YES in:_cache]);
    XCTAssertEqual(_filed.sinks.count, 1u);
    XCTAssertEqual(added.sinks.count, 1u);
    XCTAssertEqualObjects(_recorder.results.lastObject, (@{@"test.filed": @88200, @"test.added": @88200}));
    // Read as a request that doesn't list the one it lacks, which hits.
    [self want:@[_filed.observer]];
    XCTAssertEqualObjects([self entryOf:track in:_cache], before);

    // With nothing lacking, it answers from the entry.
    XCTAssertTrue([self scan:track resultsOnly:YES in:_cache]);
    XCTAssertEqual(_filed.sinks.count, 1u);
    XCTAssertEqual(added.sinks.count, 1u);
}

#pragma mark - Channels

// A sink that takes the channels gets them, interleaved, in place of the
// mono mix, while a mono sink in the same decode still gets the mix. Here
// the right channel is the left inverted: the mix cancels to silence, and a
// builder that keeps the louder of two nearly equal channels keeps the right.
- (void)testASinkThatTakesChannelsGetsThemInPlaceOfTheMix {
    const uint32_t frames = 44100;
    NSMutableData *pcm = [NSMutableData dataWithLength:frames * 4];
    int16_t *out = (int16_t *)pcm.mutableBytes;
    for (uint32_t i = 0; i < frames; i++) {
        out[2 * i] = (int16_t)(sin((double)i * 0.05) * 12000.0);
        out[2 * i + 1] = (int16_t)-out[2 * i];
    }
    NSURL *url = VibeWriteWAV([_directory URLByAppendingPathComponent:@"inverted.wav"], pcm, 44100, 2, 16, frames * 4);
    VibeTestTrack *track = [VibeTestTrack withURL:url];
    NSArray *bands = @[@[[VibeWaveformColumnBand bandFrom:0 to:300], [VibeWaveformColumnBand bandFrom:300 to:0]]];
    VibeWaveformColumnBuilder *(^builder)(double) = ^(double sampleRate) {
        return [[VibeWaveformColumnBuilder alloc] initWithSampleRate:sampleRate columnsPerSecond:150 lowPassHz:0
                                                            bandSets:bands lead:VibeWaveformColumnLeadSignedValue
                                                 louderChannelWithin:0.001f];
    };
    AudioWaveformObserver *channels = [[AudioWaveformObserver alloc] initWithIdentifier:@"test.channels" filesResult:NO
                                                                            sinkFactory:^id<AudioWaveformSink>(double sampleRate, NSRange window) {
        ColumnsChannelsTestSink *sink = [ColumnsChannelsTestSink new];
        sink.builder = builder(sampleRate);
        return sink;
    }];
    AudioWaveformObserver *mono = [[AudioWaveformObserver alloc] initWithIdentifier:@"test.mono" filesResult:NO
                                                                        sinkFactory:^id<AudioWaveformSink>(double sampleRate, NSRange window) {
        ColumnsTestSink *sink = [ColumnsTestSink new];
        sink.builder = builder(sampleRate);
        return sink;
    }];
    [self want:@[channels, mono]];
    XCTAssertTrue([self scan:track resultsOnly:NO in:_cache]);
    NSDictionary *results = _recorder.results.lastObject;
    VibeWaveformColumns *fromChannels = results[@"test.channels"], *fromMono = results[@"test.mono"];
    XCTAssertEqual(fromChannels.count, 150u);
    XCTAssertEqual(fromMono.count, 150u);

    // The decoder reads 16-bit samples as s / 32768.
    std::vector<float> samples(frames * 2);
    for (size_t i = 0; i < samples.size(); i++) {
        samples[i] = (float)out[i] / 32768.0f;
    }
    VibeWaveformColumnBuilder *expected = builder(44100);
    [expected appendInterleavedSamples:samples.data() frameCount:frames channelCount:2];
    XCTAssertTrue(SameColumns(fromChannels, [expected finish]), @"the channels, mixed by the builder");
    float loudest = 0;
    for (NSUInteger k = 0; k < fromMono.count; k++) {
        XCTAssertEqual(fromMono.mixHigh[k], 0.0f, @"the mono mix cancels, column %lu", (unsigned long)k);
        loudest = MAX(loudest, fromChannels.mixHigh[k]);
    }
    XCTAssertGreaterThan(loudest, 0.3f, @"the right channel's level");
}

@end
