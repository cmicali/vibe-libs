//
//  AudioWaveformCache+Debug.mm
//  vibe-libs
//

#import "AudioWaveformCache+Debug.h"

#if DEBUG

#import "AudioWaveformCacheInternal.h"
#import "AudioWaveform.h"
#import "VibeWaveformStore.h"
#import "AudioWaveformLoader.h"
#import "AudioWorkScheduler.h"
#import "HelperMacros.h"
#import "VibeMacros.h"

#include <atomic>

@implementation AudioWaveformCache (Debug)

#pragma mark - Debug: decode pace

static std::atomic<double> sDebugDecodeSeconds{0};

+ (NSTimeInterval)debugDecodeSeconds {
    return sDebugDecodeSeconds;
}

+ (void)setDebugDecodeSeconds:(NSTimeInterval)seconds {
    sDebugDecodeSeconds = MAX(0.0, seconds);
}

#pragma mark - Debug: scans

- (NSUInteger)debugScanPausesAsked {
    return _scanPausesAsked.load(std::memory_order_relaxed);
}

- (NSUInteger)debugScanPauses {
    return _scanPauses.load(std::memory_order_relaxed);
}

- (NSUInteger)debugUrgentScanWidth {
    return _urgentScanWidth;
}

- (NSUInteger)debugWaitingScans {
    __block NSUInteger waiting = 0;
    dispatch_sync(_scanQueue, ^{
        for (VibeWaveformScanToken *scan in self->_waitingScans) {
            waiting += scan != self->_runningScan && !scan.cancelled;
        }
    });
    return waiting;
}

#pragma mark - Debug: per-file cache control

// The lookup-or-decode path for one track, apart from the UI's load. The
// completion runs on main with nil on failure.
- (void)waveformForTrack:(id<VibePlayableItem>)track completion:(void (^)(CodableAudioWaveform *, BOOL wasCached))completion {
    // A private loader, never assigned to _currentLoader. The UI's in-flight
    // load is not cancelled, and no delegate progress or delivery fires; this
    // path reports through the completion instead, so it has no delegate.
    AudioWaveformLoader *loader = [[AudioWaveformLoader alloc] init];
    loader.analysis = self.analysisProvider ? self.analysisProvider() : (VibeWaveformAnalysis){};
    // Answered once the write is attempted, so a fresh decode is on disk.
    // Both blocks run in turn on one thread.
    __block CodableAudioWaveform *loaded = nil;
    __block BOOL hit = NO;
    [self lookUpOrDecode:track loader:loader claim:nil lookups:_lookupScheduler decodes:_decodeScheduler
              completion:^(CodableAudioWaveform *waveform, BOOL wasCached) {
        loaded = waveform;
        hit = wasCached;
    } settled:^(BOOL filed) {
        run_on_main_thread({ completion(loaded, hit); });
    } failed:^{
        run_on_main_thread({ completion(nil, NO); });
    }];
}

- (void)cacheWaveformForTrack:(id<VibePlayableItem>)track
                   completion:(void (^)(BOOL, BOOL, NSDictionary<NSString *, id> *))completion {
    [self waveformForTrack:track completion:^(CodableAudioWaveform *waveform, BOOL wasCached) {
        if (completion) completion(waveform != nil, wasCached, waveform.results ?: @{});
    }];
}

- (void)dumpWaveformForTrack:(id<VibePlayableItem>)track columns:(NSUInteger)columns
                  completion:(void (^)(NSDictionary *))completion {
    NSURL *url = track.url;
    [self waveformForTrack:track completion:^(CodableAudioWaveform *codable, BOOL wasCached) {
        AudioWaveform *waveform = codable.waveform;
        if (!waveform) {
            completion(nil);
            return;
        }
        // Omitted, 8,192 columns across the whole window.
        NSUInteger count = columns ? columns : 8192;
        double framesPerColumn = (double)waveform->totalFrames() / (double)count;
        NSMutableArray *mins = [NSMutableArray arrayWithCapacity:count];
        NSMutableArray *maxes = [NSMutableArray arrayWithCapacity:count];
        NSMutableArray *loudest = [NSMutableArray arrayWithCapacity:count];
        NSMutableArray *bandLoudest[wavecore::kBandCount];
        for (NSUInteger b = 0; b < wavecore::kBandCount; b++) {
            bandLoudest[b] = [NSMutableArray arrayWithCapacity:count];
        }
        std::vector<wavecore::Column> grid(count);
        waveform->columns(framesPerColumn, 0, count, grid.data());
        for (const wavecore::Column &column : grid) {
            [mins addObject:@(column.lo)];
            [maxes addObject:@(column.hi)];
            [loudest addObject:@(column.loudest)];
            for (NSUInteger b = 0; b < wavecore::kBandCount; b++) {
                [bandLoudest[b] addObject:@(column.bandLoudest[b])];
            }
        }
        completion(@{
            @"path": url.path, @"wasCached": @(wasCached), @"complete": @(waveform->isComplete()),
            @"bins": @(waveform->binCount()), @"binFrames": @(waveform->binFrames()),
            @"frames": @(waveform->totalFrames()), @"sampleRate": @(waveform->sampleRate()),
            @"columns": @(count), @"hasBands": @(waveform->hasBands()),
            @"results": codable.results,
            @"min": mins, @"max": maxes, @"loudest": loudest,
            @"bandLoudest": @{@"low": bandLoudest[0], @"mid": bandLoudest[1], @"high": bandLoudest[2]},
        });
    }];
}

- (void)clearCachedWaveformForTrack:(id<VibePlayableItem>)track completion:(void (^)(BOOL))completion {
    NSURL *url = track.url;
    // The key is computed off the loader queue; see loadWaveformForTrack:.
    [_lookupScheduler submitWork:^{
        NSString *cacheKey = VibeWaveformEntryKey(track);
        if (!cacheKey) {
            // The file cannot be statted, so its entry cannot be resolved
            // anyway: the key derives from the current size and mtime.
            LogWarnFor(url.path, @"No cache key, so the waveform entry can't be cleared");
            run_on_main_thread({ if (completion) completion(NO); });
            return;
        }
        dispatch_sync(self->_loaderQueue, ^{
            BOOL present = [self->_waveformCache hasEntryForKey:cacheKey];
            [self->_waveformCache removeEntryForKey:cacheKey];
            run_on_main_thread({ if (completion) completion(present); });
        });
    } failureQueue:dispatch_get_main_queue()
      admissionFailure:^(VibeAudioWorkAdmissionFailure failure) {
        LogWarnFor(url.path, @"Waveform clear admission exhausted (%ld)", (long)failure);
        if (completion) completion(NO);
    }];
}

@end

#endif
