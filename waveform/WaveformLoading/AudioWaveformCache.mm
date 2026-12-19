//
//  AudioWaveformCache.mm
//  vibe-libs
//

#import "AudioWaveformCacheInternal.h"
#import "FilePaths.h"
#import "AudioWaveform.h"
#import "VibeWaveformStore.h"
#import "AudioWaveformLoader.h"
#import "AudioWorkScheduler.h"
#import "AudioFileMaterializationCoordinator.h"
#import "PlaceholderFiles.h"
#import "HelperMacros.h"
#import "VibeMacros.h"

#include <atomic>

#pragma mark - Waveform Cache

@interface VibeWaveformLoadClaim : NSObject
// The standardized path, plus the window for a cue row: one decode per window.
@property (nonatomic, copy) NSString *key;
@property (nonatomic, strong) AudioWaveformLoader *loader;
@property (atomic, strong) id<VibePlayableItem> deliveryTrack;
@property (nonatomic, strong, nullable) id<VibePlayableItem> retryTrack;
// Bumped every time a request parks on this claim, so the wait timeout armed
// for one parked request cannot fire against the next. Main-confined.
@property (nonatomic) NSUInteger retryGeneration;
@property (atomic, strong, nullable) AudioWorkToken *workToken;
// Whether the decode wrote its entry. Set by the worker before it settles.
@property (atomic) BOOL filed;
// Whether a complete decode, not a hit, gave the delivery, so it carried
// its observers' unfiled results. Set before it settles.
@property (atomic) BOOL decoded;
// loadWaveformForTrack:filed:'s waiters and a joined scan's, run with the
// claim that settles. A version-change retry moves them to its own claim,
// so a waiter reads the claim it is given, never the one it joined.
// Main-confined.
@property (nonatomic, strong) NSMutableArray<void (^)(VibeWaveformLoadClaim *)> *filedWaiters;
@end

static void (^VibeFiledWaiter(void (^filed)(BOOL)))(VibeWaveformLoadClaim *) {
    return ^(VibeWaveformLoadClaim *settled) {
        filed(settled.filed);
    };
}

@implementation VibeWaveformLoadClaim
@end

// A claim's key. The standardized path joins a provider's other spelling of
// the file, and the window keeps the windows of one file apart.
static NSString *VibeWaveformClaimKey(id<VibePlayableItem> track) {
    return VibeKeyByAppendingCueWindow(VibeStandardizedAudioOpenPath(track.url), track.cueStart, track.cueEnd);
}

@interface AudioWaveformCache () <AudioWaveformLoaderDelegate, AudioFileMaterializationCoordinatorObserver>
- (void)finishFailedLoader:(AudioWaveformLoader *)loader
                      claim:(VibeWaveformLoadClaim *)claim;
- (void)settleClaim:(VibeWaveformLoadClaim *)claim;
- (void)deliverResults:(CodableAudioWaveform *)waveform forTrack:(id<VibePlayableItem>)track;
- (void)cancelScan:(VibeWaveformScanToken *)scan;
- (void)hurryScan:(VibeWaveformScanToken *)scan;
@end

@implementation VibeWaveformScanToken

- (instancetype)initPrivate {
    return [super init];
}

- (void)cancel {
    self.cancelled = YES;
    [self.cache cancelScan:self];
}

- (void)waitedOn {
    [self.cache hurryScan:self];
}

@end

// How many superseded decodes may keep running in the background at once: a
// detached decode completes, persists, and turns the next request for that
// file into a disk hit. Beyond the cap the oldest is cancelled — with the
// active load this bounds concurrent decodes at three.
static const NSUInteger kMaxDetachedWaveformLoads = 2;
static const NSUInteger kMaxPendingWaveformWork = 4;
static const NSTimeInterval kWaveformAdmissionGraceSeconds = 10.0;

// The cache-key stat plus the disk lookup. Small and separate from the
// decodes on purpose: a lookup holds its slot through its disk read, and a
// decode is submitted from INSIDE one, so sharing a
// scheduler lets a burst of lookups fill the pending list and reject or expire
// the decode they themselves asked for — reported to the delegate as the file
// failing to load, when nothing about it failed.
static const NSUInteger kMaxRunningWaveformLookups = 2;

// Urgent scans run this many at once. A scan's decode keeps about two cores
// busy, its reads and its processing, so the width leaves the rest of the
// machine to playback and the UI.
static NSUInteger VibeUrgentScanWidth(void) {
    const NSUInteger cores = NSProcessInfo.processInfo.activeProcessorCount;
    return MIN((NSUInteger)4, MAX((NSUInteger)1, cores / 3));
}

// How long a request may sit parked on another request's path claim before the
// UI is told it is not coming. The claim itself is not bounded — its worker may
// be blocked in an uncancellable stat or open for the process's lifetime — but
// the waveform view must not sit in its loading state forever waiting on it.
// Long enough that a slow provider still lands, short enough to be an answer.
static const NSTimeInterval kWaveformClaimWaitSeconds = 20.0;

// An entry's bytes: the keyed archive PINDiskCache wrote, so the import
// lists the old files as they are.
static NSData *_Nullable VibeWaveformArchive(CodableAudioWaveform *waveform) {
    NSError *error = nil;
    NSData *data = [NSKeyedArchiver archivedDataWithRootObject:waveform requiringSecureCoding:NO error:&error];
    if (!data) {
        LogError(@"Waveform entry would not archive: %@", error);
    }
    return data;
}

static id _Nullable VibeWaveformUnarchive(NSData *data) {
    NSKeyedUnarchiver *unarchiver = [[NSKeyedUnarchiver alloc] initForReadingFromData:data error:NULL];
    unarchiver.requiresSecureCoding = NO;
    unarchiver.decodingFailurePolicy = NSDecodingFailurePolicySetErrorAndReturn;
    id object = [unarchiver decodeObjectForKey:NSKeyedArchiveRootObjectKey];
    [unarchiver finishDecoding];
    return object;
}

@implementation AudioWaveformCache {
    __weak AudioWaveformLoader*     _currentLoader;
    // The track _currentLoader is decoding for, so the progressive deliveries
    // can carry it. Main-thread confined, like _currentLoader itself.
    id<VibePlayableItem>            _currentLoadTrack;
    // Superseded loaders still decoding, oldest first. Main-confined, like
    // _currentLoader: the public load/cancel API runs on the main thread.
    NSMutableArray<AudioWaveformLoader *> *_detachedLoaders;
    // Main-confined single-flight ownership. A loader evicted from the UI's
    // detached pool remains here while its uncancellable worker is executing;
    // same-path requests wait for that claim rather than enqueueing duplicates.
    NSMutableDictionary<NSString *, VibeWaveformLoadClaim *> *_claimsByKey;
    // Bumped by invalidateWithCompletion:. A decode captures it when it
    // starts, skips its disk write if it has moved, and re-checks after the
    // write lands, removing the entry it just wrote if an invalidate raced it.
    // Decodes run on the fixed-slot scheduler, so without this an in-flight one
    // could land its write after removeAllObjects and repopulate the emptied cache.
    std::atomic<uint64_t>           _cacheGeneration;
    AudioFileMaterializationCoordinator *_materializationCoordinator;
    // The moves, in the order asked, apart from _loaderQueue, so the
    // store's hop there stays short.
    dispatch_queue_t                _moveQueue;
}

+ (NSString *)cacheName {
    return VibeWaveformStore.name;
}

- (id)init {
    return [self initWithRootPath:nil];
}

- (instancetype)initWithRootPath:(NSString *)rootPath {
    self = [super init];
    if (self) {
        // Utility, not user-initiated. The loader blocks on the store's
        // utility-QoS queue, through a synchronous write, and a
        // higher class here merely trips the Thread Performance Checker's
        // priority-inversion warning while stealing P-core time from the start
        // of playback.
        dispatch_queue_attr_t queueAttributes = dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_UTILITY, 0);
        _loaderQueue = dispatch_queue_create("vibe-libs.waveformloading.loader", queueAttributes);
        _lookupScheduler = [[AudioWorkScheduler alloc]
                initWithLabel:@"vibe-libs.waveformloading.lookup"
                qualityOfService:QOS_CLASS_UTILITY
                maximumRunningCount:kMaxRunningWaveformLookups
                maximumPendingCount:kMaxPendingWaveformWork
                pendingGrace:kWaveformAdmissionGraceSeconds];
        // A neighbor's wedged stat must never hold the playing lookup's slots.
        _previewScheduler = [[AudioWorkScheduler alloc]
                initWithLabel:@"vibe-libs.waveformloading.preview"
                qualityOfService:QOS_CLASS_UTILITY
                maximumRunningCount:1
                maximumPendingCount:2
                pendingGrace:kWaveformAdmissionGraceSeconds];
        _detailScheduler = [[AudioWorkScheduler alloc]
                initWithLabel:@"vibe-libs.waveformloading.detail"
                qualityOfService:QOS_CLASS_UTILITY
                maximumRunningCount:1
                maximumPendingCount:1
                pendingGrace:kWaveformAdmissionGraceSeconds];
        _decodeScheduler = [[AudioWorkScheduler alloc]
                initWithLabel:@"vibe-libs.waveformloading.decode"
                qualityOfService:QOS_CLASS_UTILITY
                maximumRunningCount:kMaxDetachedWaveformLoads + 1
                maximumPendingCount:kMaxPendingWaveformWork
                pendingGrace:kWaveformAdmissionGraceSeconds];
        _moveQueue = dispatch_queue_create("vibe-libs.waveformloading.move",
                dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_UTILITY, 0));
        _scanQueue = dispatch_queue_create("vibe-libs.waveformloading.scan",
                dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_UTILITY, 0));
        _scanScheduler = [[AudioWorkScheduler alloc]
                initWithLabel:@"vibe-libs.waveformloading.scan"
                qualityOfService:QOS_CLASS_UTILITY
                maximumRunningCount:1
                maximumPendingCount:1
                pendingGrace:kWaveformAdmissionGraceSeconds];
        _urgentScanWidth = VibeUrgentScanWidth();
        _urgentScanScheduler = [[AudioWorkScheduler alloc]
                initWithLabel:@"vibe-libs.waveformloading.urgent-scan"
                qualityOfService:QOS_CLASS_USER_INITIATED
                maximumRunningCount:_urgentScanWidth
                maximumPendingCount:_urgentScanWidth
                pendingGrace:kWaveformAdmissionGraceSeconds];
        _urgentScans = [NSMutableArray array];
        _runningUrgentScans = [NSMutableSet set];
        _waitingScans = [NSMutableArray array];
        _scanPausesAsked = 0;
        _scanPauses = 0;
        _cacheGeneration = 0;
        _currentLoader = nil;
        _detachedLoaders = [NSMutableArray array];
        _claimsByKey = [NSMutableDictionary dictionary];
        // Opened on the loader queue, off main: the open takes a few ms. The
        // ivar is read only on this serial queue, so it exists before first
        // use; decode-side writes go through a pointer snapshotted here.
        // Views retain their live waveforms, so nothing is kept in memory.
        dispatch_async(_loaderQueue, ^{
            self->_waveformCache = [VibeWaveformStore storeUnderRoot:rootPath];
        });
    }
    return self;
}

- (void)invalidateWithCompletion:(dispatch_block_t)completion {
    dispatch_async(_loaderQueue, ^{
        self->_cacheGeneration.fetch_add(1, std::memory_order_relaxed);
        [self->_waveformCache removeAll];
        if (completion) {
            completion();
        }
    });
}

- (void)moveEntriesToNewKeys:(NSDictionary<NSString *, NSString *> *)newKeysByOldKey
                  completion:(dispatch_block_t)completion {
    NSDictionary<NSString *, NSString *> *moves = [newKeysByOldKey copy];
    dispatch_async(_moveQueue, ^{
        VibeWaveformStore *cache = [self store];
        [moves enumerateKeysAndObjectsUsingBlock:^(NSString *oldKey, NSString *newKey, BOOL *stop) {
            if ([oldKey isEqualToString:newKey]) {
                return;
            }
            uint64_t generation = self->_cacheGeneration.load(std::memory_order_relaxed);
            BOOL moved = [self fileUnderKey:newKey inStore:cache generation:generation write:^BOOL {
                return [cache moveEntryFromKey:oldKey toKey:newKey];
            }];
            // Refused: the new key already holds an entry, or there is none.
            if (!moved) {
                [cache removeEntryForKey:oldKey];
            }
        }];
        if (completion) {
            completion();
        }
    });
}

// Runs write, which files an entry under key, unless an invalidation came
// after generation was taken. The generation is checked again once the write
// lands, and a raced write is removed. An invalidation runs on the loader
// queue, apart from the writes, so it can slip between the first check and
// the write. The
// compensating remove is what makes the header's cannot-repopulate guarantee
// hold. YES when the entry is filed.
- (BOOL)fileUnderKey:(NSString *)key
             inStore:(VibeWaveformStore *)cache
          generation:(uint64_t)generation
               write:(NS_NOESCAPE BOOL (^)(void))write {
    if (generation != _cacheGeneration.load(std::memory_order_relaxed) || !write()) {
        return NO;
    }
    if (generation != _cacheGeneration.load(std::memory_order_relaxed)) {
        [cache removeEntryForKey:key];
        return NO;
    }
    return YES;
}

- (void)setByteLimit:(NSUInteger)byteLimit ageLimit:(NSTimeInterval)ageLimit {
    dispatch_async(_loaderQueue, ^{
        [self->_waveformCache setByteLimit:byteLimit ageLimit:ageLimit];
    });
}

- (void)diskUsageWithCompletion:(void (^)(NSUInteger fileCount, unsigned long long totalBytes))completion {
    // The serial queue guarantees the store exists. The store keeps the sum,
    // so this reads one row.
    dispatch_async(_loaderQueue, ^{
        VibeCacheUsage usage = [self->_waveformCache usage];
        run_on_main_thread({
            completion(usage.entries, usage.bytes);
        });
    });
}

- (void)loadWaveformForTrack:(id<VibePlayableItem>)track {
    [self loadWaveformForTrack:track filed:nil];
}

- (void)loadWaveformForTrack:(id<VibePlayableItem>)track filed:(void (^)(BOOL))filed {
    NSString *key = VibeWaveformClaimKey(track);
    // On main, so a provider reading main-confined settings (an app's theme)
    // is never called off it.
    VibeWaveformAnalysis analysis = self.analysisProvider ? self.analysisProvider() : (VibeWaveformAnalysis){};
    [self detachCurrentLoader];
    VibeWaveformLoadClaim *existing = _claimsByKey[key];
    if (existing) {
        if (filed) {
            [existing.filedWaiters addObject:VibeFiledWaiter(filed)];
        }
        existing.deliveryTrack = track;
        _currentLoadTrack = track;
        // A decode without the bands or an observer this request asks for,
        // as when 3-Band is chosen or detection turned on mid-load, is stopped
        // rather than reattached or waited out: it would persist an entry this
        // very request misses on.
        VibeWaveformAnalysis running = existing.loader.analysis;
        BOOL answers = VibeWaveformAnalysisCovers(running.bands, VibeWaveformObserverIdentifiers(running), analysis);
        if (!answers) {
            [existing.loader cancel];
        }
        if (!existing.loader.isCancelled && !existing.loader.isComplete) {
            // A detached decode of this same file resumes delivering instead
            // of racing a second decode: progress picks up at its live point.
            [_detachedLoaders removeObjectIdenticalTo:existing.loader];
            [existing.loader reattach];
            _currentLoader = existing.loader;
        }
        else {
            // Cancellation is permanent on a loader. Park the latest request
            // on its still-running path claim; settleClaim: starts one fresh
            // attempt only after the uncancellable worker really returns.
            existing.retryTrack = track;
            _currentLoader = nil;
            [self armWaitTimeoutForClaim:existing];
            if (!answers && [existing.workToken cancelIfPending]) {
                [self settleClaim:existing];
            }
        }
        return;
    }
    AudioWaveformLoader *loader = [[AudioWaveformLoader alloc] initWithDelegate:self];
    loader.analysis = analysis;
    loader.claimKey = key;
    VibeWaveformLoadClaim *claim = [[VibeWaveformLoadClaim alloc] init];
    claim.key = key;
    claim.loader = loader;
    claim.deliveryTrack = track;
    claim.filedWaiters = filed ? [NSMutableArray arrayWithObject:VibeFiledWaiter(filed)] : [NSMutableArray array];
    _claimsByKey[key] = claim;
    _currentLoader = loader;
    // A scan decoding this window turns back, and its retry waits on this.
    [self turnBackScanForKey:key];
    // Captured now rather than read back at delivery. Every delivery carries
    // the track this waveform was loaded for, so one landing after a track
    // change cannot be stamped on whatever track is current by then.
    _currentLoadTrack = track;
    // Out-of-order arrival is safe because each standardized path keeps its
    // claim until the worker settles, while the loader's detached/current
    // state fences UI delivery.
    claim.workToken = [self lookUpOrDecode:track loader:loader claim:claim
                                   lookups:_lookupScheduler decodes:_decodeScheduler
                                completion:^(CodableAudioWaveform *waveform, BOOL wasCached) {
        if (waveform) {
            claim.decoded = !wasCached;
            [self deliverCompleteWaveform:waveform loader:loader claim:claim];
        }
        else if (!loader.isCancelled) {
            // A failed or partial active load is terminal. Cancellation
            // means this attempt has already lost ownership and must
            // not report the superseding request as failed.
            [self finishFailedLoader:loader claim:claim];
            return;
        }
        // Finished or cancelled: drop the loader from the detached
        // pool if a later request parked it there.
        run_on_main_thread({
            [self->_detachedLoaders removeObjectIdenticalTo:loader];
        });
    } settled:^(BOOL filed) {
        claim.filed = filed;
        [self settleClaim:claim];
    } failed:^{
        // Settled, so a same-file request cannot reattach a loader with no
        // work.
        [self finishFailedLoader:loader claim:claim];
        [self settleClaim:claim];
    }];
}

// The store, once the loader queue has made it. The hop is short, so no
// caller's disk read waits behind another's on that serial queue.
- (VibeWaveformStore *)store {
    __block VibeWaveformStore *store;
    dispatch_sync(_loaderQueue, ^{
        store = self->_waveformCache;
    });
    return store;
}

- (AudioWorkToken *)lookUpOrDecode:(id<VibePlayableItem>)track
                            loader:(AudioWaveformLoader *)loader
                             claim:(VibeWaveformLoadClaim *)claim
                           lookups:(AudioWorkScheduler *)lookups
                           decodes:(AudioWorkScheduler *)decodes
                        completion:(void (^)(CodableAudioWaveform *, BOOL))completion
                           settled:(void (^)(BOOL))settled
                            failed:(dispatch_block_t)failed {
    NSURL *url = track.url;
    // The key is a file stat, on a lane's fixed slot: a hung network mount
    // can block it for minutes, as it can AudioFileHandle's open in load:.
    return [lookups submitWork:^{
        // Per window: a cue row's waveform, tempo and key are its own.
        NSString *cacheKey = VibeWaveformEntryKey(track);
        if (!cacheKey) {
            // The file cannot be statted; see NSURL+Hash.
            LogWarnFor(url.path, @"No cache key, so no waveform");
            failed();
            return;
        }
        [self load:track cacheKey:cacheKey withLoader:loader claim:claim scheduler:decodes
                completion:completion settled:settled];
    } failureQueue:dispatch_get_main_queue()
      admissionFailure:^(VibeAudioWorkAdmissionFailure failure) {
        LogWarnFor(url.path, @"Waveform work admission exhausted (%ld)", (long)failure);
        failed();
    }];
}

// On a lane's worker, for both cache readers. The store is thread-safe. A
// miss looks once under url's previous key while one may be filed (CH33).
- (CodableAudioWaveform *)waveformInStore:(VibeWaveformStore *)store
                                   forKey:(NSString *)cacheKey
                                      url:(nullable NSURL *)url
                                 analysis:(VibeWaveformAnalysis)analysis {
    NSData *data = [store dataForKey:cacheKey url:url];
    CodableAudioWaveform *cachedWaveform = data ? VibeWaveformUnarchive(data) : nil;
    // The archive is read without secure coding, as PINCache wrote it, so a
    // corrupt or tampered entry with a different root class decodes cleanly
    // and would crash with an unrecognized selector at first use — on every
    // play of this track, since nothing would ever evict it. The metadata
    // cache uses the same guard.
    if (cachedWaveform && ![cachedWaveform isKindOfClass:[CodableAudioWaveform class]]) {
        [store removeEntryForKey:cacheKey];
        cachedWaveform = nil;
    }
    cachedWaveform.entryKey = cacheKey;
    // An entry decoded without the bands, or without a filed result for an
    // observer this request lists, is a miss for it, and that decode replaces
    // it with one that has them. Every other request takes it, so no entry is
    // ever invalidated for what it lacks. An unfiled result never makes a
    // miss. A scan for results alone asks with no analysis, and tops up what
    // the entry lacks.
    if (cachedWaveform && !VibeWaveformAnalysisCovers(cachedWaveform.waveform->hasBands(),
                                                      cachedWaveform.results.allKeys, analysis)) {
        cachedWaveform = nil;
    }
    return cachedWaveform;
}

- (AudioWorkToken *)cachedWaveformForTrack:(id<VibePlayableItem>)track
                   completion:(void (^)(CodableAudioWaveform *))completion {
    VibeWaveformAnalysis analysis = self.analysisProvider ? self.analysisProvider() : (VibeWaveformAnalysis){};
    uint64_t generation = _cacheGeneration.load(std::memory_order_relaxed);
    return [_previewScheduler submitWork:^{
        NSString *cacheKey = VibeWaveformEntryKey(track);
        CodableAudioWaveform *waveform = cacheKey
                ? [self waveformInStore:[self store] forKey:cacheKey url:track.url analysis:analysis] : nil;
        dispatch_async(dispatch_get_main_queue(), ^{
            BOOL current = generation == self->_cacheGeneration.load(std::memory_order_relaxed);
            completion(current ? waveform : nil);
            if (current && waveform) {
                [self deliverResults:waveform forTrack:track];
            }
        });
    } failureQueue:dispatch_get_main_queue()
      admissionFailure:^(VibeAudioWorkAdmissionFailure failure) {
        completion(nil);
    }];
}

- (AudioWorkToken *)loadDetailBlocks:(NSIndexSet *)blocks
                            forTrack:(id<VibePlayableItem>)track
                            waveform:(CodableAudioWaveform *)waveform
                          completion:(dispatch_block_t)completion {
    NSURL *url = track.url;
    NSUInteger cueStart = track.cueStart, cueEnd = track.cueEnd;
    blocks = [blocks copy];
    return [_detailScheduler submitWork:^{
        // A stat, on this lane: it can wait on a provider. A remote
        // placeholder answers dataless too.
        if (url && ![PlaceholderFiles isDatalessFile:url]) {
            AudioWaveformLoader *loader = [[AudioWaveformLoader alloc] initWithDelegate:self];
            loader.cueStart = cueStart;
            loader.cueEnd = cueEnd;
            [loader loadDetailBlocks:blocks ofFile:url.path intoWaveform:waveform];
        }
        dispatch_async(dispatch_get_main_queue(), completion);
    } failureQueue:dispatch_get_main_queue()
      admissionFailure:^(VibeAudioWorkAdmissionFailure failure) {
        completion();
    }];
}

- (void)cancelLoad {
    [self detachCurrentLoader];
}

// Supersedes the active load without aborting it; see cancelLoad.
- (void)detachCurrentLoader {
    AudioWaveformLoader *loader = _currentLoader;
    _currentLoader = nil;
    _currentLoadTrack = nil;
    if (!loader || loader.isCancelled) {
        return;
    }
    // TRAP: detach even a completed loader. isComplete is set on the decode
    // thread BEFORE its final delivery reaches main, where
    // deliverCompleteWaveform checks the detach flag; skipped, that delivery
    // lands live on whatever track superseded it.
    [loader detach];
    if (loader.isComplete) {
        return; // nothing to pool — the decode is done and persists on its own
    }
    [_detachedLoaders addObject:loader];
    while (_detachedLoaders.count > kMaxDetachedWaveformLoads) {
        AudioWaveformLoader *oldest = _detachedLoaders.firstObject;
        [oldest cancel];
        [_detachedLoaders removeObjectAtIndex:0];
        // Its claim is the one filed under its own claimKey — the key both
        // were created from. Identity is still checked, because a later
        // request for that key may have settled this claim and filed a new
        // one under it.
        VibeWaveformLoadClaim *claim = _claimsByKey[oldest.claimKey];
        if (claim.loader != oldest) {
            claim = nil;
        }
        if ([claim.workToken cancelIfPending]) {
            // It never entered stat/open/decode, and its block was removed
            // from the scheduler's pending set without being dispatched.
            [self settleClaim:claim];
        }
    }
}

// A parked request waits on a claim whose worker may be blocked in an
// uncancellable stat or open, which nothing in this process can end. The claim
// stays — that is the whole point, so the path keeps its single owner — but the
// waveform view must not hold its loading state on it indefinitely. After
// kWaveformClaimWaitSeconds the wait, not the claim, is given up: the delegate
// gets its terminal failure and the view leaves the loading state, while the
// worker keeps its slot until it returns and settleClaim: cleans up as usual.
//
// Main thread. The generation is what keeps one parked request's timeout from
// firing against the request that replaced it.
- (void)armWaitTimeoutForClaim:(VibeWaveformLoadClaim *)claim {
    NSUInteger generation = ++claim.retryGeneration;
    id<VibePlayableItem> waitingTrack = claim.deliveryTrack;
    __weak AudioWaveformCache *weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
            (int64_t)(kWaveformClaimWaitSeconds * NSEC_PER_SEC)),
            dispatch_get_main_queue(), ^{
        AudioWaveformCache *strongSelf = weakSelf;
        if (!strongSelf || strongSelf->_claimsByKey[claim.key] != claim
                || claim.retryGeneration != generation || !claim.retryTrack) {
            return; // settled, restarted, or superseded by a newer request
        }
        // Only while this parked request is still the one on screen. A track
        // change moved on and took the loading state with it.
        id<VibePlayableItem> current = strongSelf->_currentLoadTrack;
        if (!current || ![VibeWaveformClaimKey(current) isEqualToString:claim.key]) {
            return;
        }
        LogWarnFor(claim.key.lastPathComponent, @"Waveform: gave up waiting %.0fs for the in-flight load",
                   kWaveformClaimWaitSeconds);
        // Dropped rather than left parked: the claim outlives this wait, and a
        // retry it started later would deliver a waveform for a track the user
        // has been told has none.
        claim.retryTrack = nil;
        strongSelf->_currentLoadTrack = nil;
        if ([strongSelf.delegate respondsToSelector:
                @selector(audioWaveformCache:didFailToLoadForTrack:)]) {
            [strongSelf.delegate audioWaveformCache:strongSelf didFailToLoadForTrack:waitingTrack];
        }
    });
}

// Ends path ownership only when the current worker has settled, or when
// app-owned pending work was removed before dispatch. A same-path request
// which arrived after permanent loader cancellation is restarted exactly once.
- (void)settleClaim:(VibeWaveformLoadClaim *)claim {
    if (!claim) {
        return;
    }
    run_on_main_thread({
        if (self->_claimsByKey[claim.key] != claim) {
            return;
        }
        [self->_claimsByKey removeObjectForKey:claim.key];
        [self->_detachedLoaders removeObjectIdenticalTo:claim.loader];
        claim.workToken = nil;

        id<VibePlayableItem> retryTrack = claim.retryTrack;
        id<VibePlayableItem> current = self->_currentLoadTrack;
        BOOL retryIsCurrent = retryTrack && current
                && [VibeWaveformClaimKey(current) isEqualToString:claim.key];
        if (retryIsCurrent) {
            // The retry files the window's entry, so the waiters move to its
            // claim, which this call files under the same key.
            [self loadWaveformForTrack:retryTrack];
            [self->_claimsByKey[claim.key].filedWaiters addObjectsFromArray:claim.filedWaiters];
            return;
        }
        for (void (^waiter)(VibeWaveformLoadClaim *) in claim.filedWaiters) {
            waiter(claim);
        }
    });
}

// Makes failure terminal before returning to the main thread. A same-file
// request can race this cleanup; cancellation keeps it from reattaching the
// dead loader, and the identity check keeps a superseding load untouched.
- (void)finishFailedLoader:(AudioWaveformLoader *)loader
                      claim:(VibeWaveformLoadClaim *)claim {
    [loader cancel];
    run_on_main_thread({
        BOOL wasCurrent = self->_currentLoader == loader;
        [self->_detachedLoaders removeObjectIdenticalTo:loader];
        if (!wasCurrent) {
            return;
        }
        self->_currentLoader = nil;
        self->_currentLoadTrack = nil;
        if ([self.delegate respondsToSelector:
                @selector(audioWaveformCache:didFailToLoadForTrack:)]) {
            [self.delegate audioWaveformCache:self didFailToLoadForTrack:claim.deliveryTrack];
        }
    });
}

// The lookup-or-decode core, which lookUpOrDecode: runs on a lookup lane's
// worker once it has the key. The disk read runs there too. A hit or
// early-out completes on that worker; a decode completes on its own; a
// decode's admission failure runs on main. A caller that removes pending work owns its settlement. nil means
// failed, cancelled, or decoded from another version than cacheKey names, and
// wasCached marks a disk hit. A decode completes before its cache write, so a
// delivery never queues behind the store. settled follows on the same
// thread, after the write attempt, and says whether the entry is on disk.
// Invalidation can suppress the write.
- (void)load:(id<VibePlayableItem>)track
    cacheKey:(NSString *)cacheKey
  withLoader:(AudioWaveformLoader *)loader
       claim:(VibeWaveformLoadClaim *)claim
   scheduler:(AudioWorkScheduler *)scheduler
  completion:(void (^)(CodableAudioWaveform *waveform, BOOL wasCached))completion
     settled:(void (^)(BOOL filed))settled {
    VibeWaveformStore *cache = [self store];
    // A scan for results alone takes any entry, and decodes only for the
    // results it lacks.
    CodableAudioWaveform *cachedWaveform = [self waveformInStore:cache forKey:cacheKey url:track.url
                                                        analysis:loader.resultsOnly ? (VibeWaveformAnalysis){}
                                                                                    : loader.analysis];
    CodableAudioWaveform *topUp = nil;
    if (cachedWaveform && loader.resultsOnly) {
        NSArray<AudioWaveformObserver *> *lacking = [self observersOf:loader.analysis lackedBy:cachedWaveform];
        if (lacking.count) {
            // TRAP: set before the decode below starts, and never on a
            // loader a load's claim holds, whose analysis a join reads.
            topUp = cachedWaveform;
            cachedWaveform = nil;
            loader.analysis = (VibeWaveformAnalysis){.bands = NO, .observers = lacking};
        }
    }
    if (cachedWaveform) {
        // A hit finishes this loader as surely as a decode does; without the
        // mark, a detach pools it and a same-file re-request reattaches a
        // loader that will never deliver again.
        loader.isComplete = YES;
        completion(cachedWaveform, YES);
        settled(YES);
        return;
    }
    if (loader.isCancelled) {
        completion(nil, NO); // superseded while the cache lookup ran — don't start a decode
        settled(NO);
        return;
    }
    // Decode off this serial queue. AudioFileHandle's open and the cache-key stat
    // have no cancellation point on a wedged mount, so both use the work
    // scheduler's fixed slots. A blocked file keeps its slot and its same-path
    // loader claim; detached-loader reattachment above therefore never
    // multiplies it.
    uint64_t generation = _cacheGeneration.load(std::memory_order_relaxed);
    AudioWorkToken *decodeToken = [scheduler submitWork:^{
        // The window is set here, beside the key, so every caller decodes
        // what its entry is filed under.
        loader.cueStart = track.cueStart;
        loader.cueEnd = track.cueEnd;
        CodableAudioWaveform *waveform = [loader load:track.url.path];
        // TRAP: the version is checked here, at completion, never at the
        // decode's start. The key was taken before the open, and a download
        // can install another version while this decode reads it. The re-key
        // has retired the item's memo by now, so its key names the version
        // the file holds. A stale result is neither filed nor delivered,
        // since its bytes may be either version's. A current load decodes
        // once more under the new key, through the claim's retry.
        BOOL stale = waveform && loader.isComplete
                && ![VibeWaveformEntryKey(track) isEqualToString:cacheKey];
        if (stale && !loader.isCancelled) {
            LogInfoFor(track.url.lastPathComponent,
                       @"Waveform finished on another version than its key's; decoding again");
            [loader cancel];
            if (claim) {
                run_on_main_thread({ claim.retryTrack = claim.deliveryTrack; });
            }
        }
        if (!waveform || !loader.isComplete || stale) {
            completion(nil, NO); // cancelled, failed, partial, or stale
            settled(NO);
            return;
        }
        if (topUp) {
            // The entry's results, with what this decode added. Nothing is
            // filed: the entry on disk stays as it was.
            NSMutableDictionary<NSString *, id> *results = [topUp.results mutableCopy];
            [results addEntriesFromDictionary:waveform.results];
            topUp.results = results;
            topUp.unfiledResults = waveform.unfiledResults;
            waveform = topUp;
        }
        waveform.entryKey = cacheKey;
        // Delivered before persisting, so UI delivery never queues behind
        // the store. The waveform is valid whatever the persist below
        // decides.
        completion(waveform, NO);
        if (loader.resultsOnly) {
            settled(NO);
            return;
        }
        // Cache even when cancelled: a completed decode is worth keeping for
        // the next play of this track. It is skipped when an invalidate
        // arrived after this decode started, since the write would repopulate
        // the just-emptied cache.
        NSData *archive = VibeWaveformArchive(waveform);
        BOOL filed = archive && [self fileUnderKey:cacheKey inStore:cache generation:generation write:^BOOL {
            [cache setData:archive forKey:cacheKey];
            return YES;
        }];
        settled(filed);
    } failureQueue:dispatch_get_main_queue()
      admissionFailure:^(VibeAudioWorkAdmissionFailure failure) {
        LogWarnFor(track.url.path, @"Waveform decode admission exhausted (%ld)", (long)failure);
        completion(nil, NO);
        settled(NO);
    }];
    claim.workToken = decodeToken;
    // A cancel landing between the check above and here leaves a pending decode
    // nothing wants. Removing it while the scheduler still holds it releases
    // the loader and the track it captured immediately. Once it is running, it
    // owns its own cancellation checks and settles normally.
    if (loader.isCancelled && [decodeToken cancelIfPending]) {
        completion(nil, NO);
        settled(NO);
    }
}

// The final, 100% delivery; progress ticks go straight from the loader to the
// delegate. The waveform is captured strongly so that the C++ buffer stays
// valid when the block runs, and cancellation is re-checked on the main
// thread, because a cancel from a newly selected track may land after the
// block is enqueued.
- (void)deliverCompleteWaveform:(CodableAudioWaveform *)waveform
                         loader:(AudioWaveformLoader *)loader
                          claim:(VibeWaveformLoadClaim *)claim {
    run_on_main_thread({
        id<VibePlayableItem> track = claim.deliveryTrack;
        // Detached is checked here, on delivery, not at enqueue: a reattach
        // that lands first correctly turns this back into a live delivery.
        if (!loader.isCancelled && !loader.isDetached) {
            [self.delegate audioWaveform:waveform didLoadData:1 forTrack:track];
        }
        // Completed results remain valid for their window after cancellation.
        // The receiver matches playlist rows by sourceKey before installing them.
        [self deliverResults:waveform forTrack:track];
        // Delivered once. A view keeps the waveform, and an unfiled result
        // can be megabytes.
        waveform.unfiledResults = nil;
    });
}

// On the main thread, from the loader's throttled progress callback. A new
// load detaches the old loader before taking _currentLoadTrack (cancel is cap
// eviction's, not the track change's), so the track here always belongs to
// the loader that is still delivering.
- (void)audioWaveformLoader:(AudioWaveformLoader*)loader waveform:(CodableAudioWaveform *)waveform didLoadData:(float)percentLoaded {
    if (!loader.isCancelled && !loader.isDetached && _currentLoadTrack) {
        [self.delegate audioWaveform:waveform didLoadData:percentLoaded forTrack:_currentLoadTrack];
    }
}

// The observers the analysis lists that the entry holds no result for. An
// observer whose result is never filed is always among them.
- (NSArray<AudioWaveformObserver *> *)observersOf:(VibeWaveformAnalysis)analysis
                                         lackedBy:(CodableAudioWaveform *)entry {
    NSMutableArray<AudioWaveformObserver *> *lacking = [NSMutableArray array];
    for (AudioWaveformObserver *observer in analysis.observers) {
        if (!observer.filesResult || !entry.results[observer.identifier]) {
            [lacking addObject:observer];
        }
    }
    return lacking;
}

- (void)deliverResults:(CodableAudioWaveform *)waveform forTrack:(id<VibePlayableItem>)track {
    NSDictionary<NSString *, id> *results = waveform.results;
    if (waveform.unfiledResults.count) {
        NSMutableDictionary<NSString *, id> *all = [results mutableCopy] ?: [NSMutableDictionary dictionary];
        [all addEntriesFromDictionary:waveform.unfiledResults];
        results = all;
    }
    if (!results.count) {
        return;
    }
    if (waveform.entryKey &&
        [self.delegate respondsToSelector:@selector(audioWaveformCache:didLoadResults:forTrack:entryKey:)]) {
        [self.delegate audioWaveformCache:self didLoadResults:results forTrack:track
                                 entryKey:(NSString *)waveform.entryKey];
    }
    else if ([self.delegate respondsToSelector:@selector(audioWaveformCache:didLoadResults:forTrack:)]) {
        [self.delegate audioWaveformCache:self didLoadResults:results forTrack:track];
    }
}

#pragma mark - Scans

- (AudioFileMaterializationCoordinator *)materializationCoordinator {
    return _materializationCoordinator ?: AudioFileMaterializationCoordinator.sharedCoordinator;
}

- (void)setMaterializationCoordinator:(AudioFileMaterializationCoordinator *)coordinator {
    _materializationCoordinator = coordinator;
}

- (VibeWaveformScanToken *)scanWaveformForTrack:(id<VibePlayableItem>)track
                                     completion:(void (^)(BOOL))completion {
    return [self scanTrack:track resultsOnly:NO urgent:NO ahead:NO completion:completion];
}

- (VibeWaveformScanToken *)scanResultsForTrack:(id<VibePlayableItem>)track
                                    completion:(void (^)(BOOL))completion {
    return [self scanTrack:track resultsOnly:YES urgent:NO ahead:NO completion:completion];
}

- (VibeWaveformScanToken *)scanResultsForTrack:(id<VibePlayableItem>)track
                                        urgent:(BOOL)urgent
                                    completion:(void (^)(BOOL))completion {
    return [self scanTrack:track resultsOnly:YES urgent:urgent ahead:NO completion:completion];
}

- (VibeWaveformScanToken *)scanResultsAheadForTrack:(id<VibePlayableItem>)track
                                         completion:(void (^)(BOOL))completion {
    return [self scanTrack:track resultsOnly:YES urgent:YES ahead:YES completion:completion];
}

- (VibeWaveformScanToken *)scanTrack:(id<VibePlayableItem>)track
                         resultsOnly:(BOOL)resultsOnly
                              urgent:(BOOL)urgent
                               ahead:(BOOL)ahead
                          completion:(void (^)(BOOL))completion {
    VibeWaveformScanToken *scan = [[VibeWaveformScanToken alloc] initPrivate];
    scan.cache = self;
    scan.track = track;
    scan.key = VibeWaveformClaimKey(track);
    // On main, as a load asks it. Results alone need no bands, which only a
    // waveform shows.
    VibeWaveformAnalysis analysis = self.analysisProvider ? self.analysisProvider() : (VibeWaveformAnalysis){};
    if (resultsOnly) {
        analysis.bands = NO;
    }
    scan.analysis = analysis;
    scan.resultsOnly = resultsOnly;
    scan.urgent = urgent;
    scan.ahead = ahead;
    scan.completion = completion;
    AudioFileMaterializationCoordinator *coordinator = self.materializationCoordinator;
    dispatch_async(_scanQueue, ^{
        if (!self->_scanObserving) {
            // Observed first, then read: an edge delivered after the read is
            // in order, and the last one wins.
            self->_scanObserving = YES;
            [coordinator addObserver:self];
            self->_scanForeground = coordinator.isForegroundTransferActive;
        }
        if (!urgent) {
            [self->_waitingScans addObject:scan];
        }
        else if (ahead) {
            [self->_urgentScans addObject:scan];
        }
        else {
            [self queueWaitedOnScan:scan];
        }
        [self admitScan];
    });
    return scan;
}

// On the scan queue. Where the urgent line's scans asked ahead start, behind
// every scan someone waits on.
- (NSUInteger)firstScanAhead {
    NSUInteger index = [_urgentScans indexOfObjectPassingTest:^BOOL(VibeWaveformScanToken *waiting, NSUInteger i, BOOL *stop) {
        return waiting.ahead;
    }];
    return index == NSNotFound ? _urgentScans.count : index;
}

// On the scan queue. A scan someone waits on goes behind the others someone
// waits on, and ahead of every scan asked ahead.
- (void)queueWaitedOnScan:(VibeWaveformScanToken *)scan {
    [_urgentScans insertObject:scan atIndex:[self firstScanAhead]];
}

// Any thread, through the token.
- (void)hurryScan:(VibeWaveformScanToken *)scan {
    dispatch_async(_scanQueue, ^{
        if (!scan.ahead) {
            return;
        }
        scan.ahead = NO;
        NSUInteger index = [self->_urgentScans indexOfObjectIdenticalTo:scan];
        if (index != NSNotFound) {
            [self->_urgentScans removeObjectAtIndex:index];
            [self queueWaitedOnScan:scan];
        }
    });
}

// A waiting scan is skipped when it reaches the head, so a cancel costs the
// same however long the line is.
- (void)cancelScan:(VibeWaveformScanToken *)scan {
    dispatch_async(_scanQueue, ^{
        if (self->_runningScan == scan || [self->_runningUrgentScans containsObject:scan]) {
            [scan.loader cancel];
        }
    });
}

// On the coordinator's observer queue. admitScan pauses the running decode on
// the rise, and on the fall resumes it or admits the next scan.
- (void)materializationCoordinator:(AudioFileMaterializationCoordinator *)coordinator
     foregroundTransferDidBecomeActive:(BOOL)active {
    dispatch_async(_scanQueue, ^{
        self->_scanForeground = active;
        [self admitScan];
    });
}

// On the scan queue. The line's running scan pauses while the foreground is
// up or an urgent scan runs, and reads on once neither is.
- (void)pauseOrResumeRunningScan {
    AudioWaveformLoader *loader = _runningScan.loader;
    const BOOL pause = _scanForeground || _runningUrgentScans.count > 0;
    if (!loader || pause == _runningScanPaused) {
        return;
    }
    _runningScanPaused = pause;
    if (pause) {
        [loader pause];
        _scanPausesAsked.fetch_add(1, std::memory_order_relaxed);
    }
    else {
        [loader resume];
    }
}

// On the scan queue. A load of a window a scan decodes turns the scan back,
// so its retry waits on the load and hits its entry.
- (void)turnBackScanForKey:(NSString *)key {
    dispatch_async(_scanQueue, ^{
        if ([self->_runningScan.key isEqualToString:key]) {
            [self->_runningScan.loader cancel];
        }
        for (VibeWaveformScanToken *urgent in self->_runningUrgentScans) {
            if ([urgent.key isEqualToString:key]) {
                [urgent.loader cancel];
            }
        }
    });
}

// On the scan queue. The urgent line's oldest waiting scans start first, up
// to its width. Then one scan of the line runs at a time, and none starts
// while an open the user waits on is active or an urgent scan runs.
- (void)admitScan {
    while (_urgentScans.count && _runningUrgentScans.count < _urgentScanWidth) {
        VibeWaveformScanToken *urgent = _urgentScans.firstObject;
        [_urgentScans removeObjectAtIndex:0];
        if (!urgent.cancelled) {
            [_runningUrgentScans addObject:urgent];
            [self startScan:urgent];
        }
    }
    [self pauseOrResumeRunningScan];
    if (_runningScan || _scanForeground || _runningUrgentScans.count) {
        return;
    }
    while (_waitingScans.firstObject.cancelled) {
        [_waitingScans removeObjectAtIndex:0];
    }
    VibeWaveformScanToken *scan = _waitingScans.firstObject;
    if (scan) {
        _runningScan = scan;
        _runningScanPaused = NO;
        [self startScan:scan];
    }
}

// On the scan queue. A load already decoding the window, for all the scan
// asks, is waited on instead: the scan then looks again, and hits. A scan
// holds no claim, so no load reattaches its loader, and its pause never
// touches the track on screen.
// Whether a decode with this analysis delivered everything a scan for
// results alone asks for that no entry holds: it asks for an unfiled
// result, and the decode ran every unfiled observer it asks for.
static BOOL VibeWaveformLoadDelivers(VibeWaveformAnalysis running, VibeWaveformScanToken *scan) {
    if (!scan.resultsOnly) {
        return NO;
    }
    NSArray<NSString *> *runs = VibeWaveformObserverIdentifiers(running);
    BOOL unfiled = NO;
    for (AudioWaveformObserver *observer in scan.analysis.observers) {
        if (!observer.filesResult) {
            unfiled = YES;
            if (![runs containsObject:observer.identifier]) {
                return NO;
            }
        }
    }
    return unfiled;
}

- (void)startScan:(VibeWaveformScanToken *)scan {
    AudioWaveformLoader *loader = [[AudioWaveformLoader alloc] init];
    loader.analysis = scan.analysis;
    loader.resultsOnly = scan.resultsOnly;
    AudioWorkScheduler *lane = _scanScheduler;
    if (scan.urgent) {
        loader.qualityOfService = QOS_CLASS_USER_INITIATED;
        lane = _urgentScanScheduler;
    }
    // Detached for its whole life, so it builds no progressive snapshots.
    [loader detach];
    __weak AudioWaveformCache *weakSelf = self;
    loader.parked = ^{
        AudioWaveformCache *strongSelf = weakSelf;
        if (strongSelf) {
            strongSelf->_scanPauses.fetch_add(1, std::memory_order_relaxed);
        }
    };
    scan.loader = loader;
    run_on_main_thread({
        VibeWaveformLoadClaim *claim = self->_claimsByKey[scan.key];
        VibeWaveformAnalysis running = claim.loader.analysis;
        NSArray<NSString *> *runs = VibeWaveformObserverIdentifiers(running);
        if (claim && !claim.loader.isCancelled && VibeWaveformAnalysisCovers(running.bands, runs, scan.analysis)) {
            // No entry holds an unfiled result, so a scan for results alone
            // that asks for one would decode again once the load files. A
            // load whose decode runs every one it asks for delivers them
            // itself, so the scan ends with its filing. A load that hit its
            // entry ran none, and the scan looks again. The claim that
            // settles may be a version-change retry's, with an analysis of
            // its own, so the scan judges that one.
            [claim.filedWaiters addObject:^(VibeWaveformLoadClaim *settled) {
                const BOOL done = settled.filed && settled.decoded
                        && VibeWaveformLoadDelivers(settled.loader.analysis, scan);
                [self finishScan:scan yielded:!done waveform:nil filed:done];
            }];
            return;
        }
        __block CodableAudioWaveform *loaded = nil;
        [self lookUpOrDecode:scan.track loader:loader claim:nil
                     lookups:lane decodes:lane
                  completion:^(CodableAudioWaveform *waveform, BOOL wasCached) {
            loaded = waveform;
        } settled:^(BOOL filed) {
            // Cancelled short of its end and not by its token: turned back
            // for a load of its window, or finished on another version.
            [self finishScan:scan yielded:!loaded && loader.isCancelled waveform:loaded filed:filed];
        } failed:^{
            [self finishScan:scan yielded:NO waveform:nil filed:NO];
        }];
    });
}

// Any thread, once the scan's work has returned. A scan turned back stays at,
// or goes back to, the head of its line, to start again from its start.
- (void)finishScan:(VibeWaveformScanToken *)scan
           yielded:(BOOL)yielded
          waveform:(CodableAudioWaveform *)waveform
             filed:(BOOL)filed {
    dispatch_async(_scanQueue, ^{
        const BOOL urgent = scan.urgent;
        if (urgent ? ![self->_runningUrgentScans containsObject:scan] : self->_runningScan != scan) {
            return;
        }
        scan.loader = nil;
        if (urgent) {
            [self->_runningUrgentScans removeObject:scan];
            if (yielded && !scan.cancelled) {
                [self->_urgentScans insertObject:scan atIndex:scan.ahead ? [self firstScanAhead] : 0];
            }
        }
        else {
            self->_runningScan = nil;
            if (scan.cancelled || !yielded) {
                NSCAssert(self->_waitingScans.firstObject == scan, @"the running scan is the head");
                [self->_waitingScans removeObjectAtIndex:0];
            }
        }
        if (!scan.cancelled && !yielded) {
            run_on_main_thread({
                void (^completion)(BOOL) = scan.completion;
                scan.completion = nil;
                if (scan.cancelled) {
                    return;
                }
                if (waveform) {
                    [self deliverResults:waveform forTrack:scan.track];
                }
                if (completion) {
                    // Results alone are done once they came, from an entry,
                    // a decode, or a load that delivered them and filed.
                    completion(scan.resultsOnly ? waveform != nil || filed : filed);
                }
            });
        }
        [self admitScan];
    });
}

@end
