//
//  AudioWaveformCache.h
//  vibe-libs
//

#import <Foundation/Foundation.h>
// VibeWaveformAnalysis, stamped onto every loader this cache creates.
#import "AudioWaveformLoader.h"
#import "VibePlayableItem.h"

NS_ASSUME_NONNULL_BEGIN

#pragma mark - Waveform Cache

// Kept as a forward declaration, because its header defines C++ classes.
// Importing AudioWaveform.h here would force every transitive importer, which
// means most of the UI layer, to compile as ObjC++.
@class CodableAudioWaveform;
@class AudioWorkToken;
@class AudioFileMaterializationCoordinator;
@class VibeWaveformScanToken;
@protocol AudioWaveformCacheDelegate;

typedef VibeWaveformAnalysis (^VibeWaveformAnalysisProvider)(void);

@interface AudioWaveformCache : NSObject

@property (nullable, weak) id <AudioWaveformCacheDelegate> delegate;

// What a decode should compute beyond the waveform: the bands and the
// observers. A provider rather than a value because it is asked once per
// request, on the main thread, so a settings change lands on the next request
// with nobody republishing it; and that answer is the request's loader's, so
// the lookup and the decode agree. Unset is none of it. A cached entry
// without the bands or an observer's result misses for a request asking for
// it, so an owner that comes to want more asks for its track again
// (this piece's AGENTS.md).
@property (nullable, copy) VibeWaveformAnalysisProvider analysisProvider;

// Whose foreground a scan yields to: its isForegroundTransferActive and the
// edges it publishes. Unset is the shared coordinator. Set it before the
// first scan, on main.
@property (null_resettable, nonatomic, strong) AudioFileMaterializationCoordinator *materializationCoordinator;

// The store's directory name under the root. The entry's format is on each
// row, so the name stays the same across formats. It is the single source
// for init and for anything that reports the name, such as a debug report.
+ (NSString *)cacheName;

// The store under rootPath rather than the user's caches: the tests' own.
- (instancetype)initWithRootPath:(nullable NSString *)rootPath NS_DESIGNATED_INITIALIZER;
- (instancetype)init;

// The completion fires on the cache's serial loader queue once the disk cache
// has been emptied. Decodes already in flight run through the cache's
// fixed-slot utility scheduler rather than the loader queue, and they cannot
// repopulate it: a cache-generation check drops their disk writes, though
// their UI delivery still happens.
- (void)invalidateWithCompletion:(nullable dispatch_block_t)completion;

// After a rewrite of files' tags that kept their audio, as a tag edit's safe
// write does: each entry filed under an old key moves to its new key, as one
// rename of its file, so nothing decodes it again. A key is an entry's: the
// file's cacheKey (NSURL+Hash) from before the write and from after it, with
// a cue row's window appended through VibeKeyByAppendingCueWindow. A cue
// window left out stays under its old key, and decodes again on its next
// play. An entry the new key already holds is kept, and the old one goes.
// An absent entry is no work. Calls run in the order made, on a queue of the
// cache's, and completion runs there after the call's last move.
// TRAP: this retires no memoized key. The app calls NSURL
// invalidateMemoizedCacheKeys once per batch, from completion, after every
// cache's moves. Until the moves land, a load that stats the file misses
// under its new key and decodes it. Until the retirement, a row that
// memoized its old key misses under it and decodes. Safe while loads run.
// Any thread.
- (void)moveEntriesToNewKeys:(NSDictionary<NSString *, NSString *> *)newKeysByOldKey
                  completion:(nullable dispatch_block_t)completion;

// The store's limits, over files/DiskCache's defaults, which it keeps until
// its app sets others. Calls
// run in the order made, on the cache's loader queue, once the store is
// built. The store then trims to them in the background. Any thread.
- (void)setByteLimit:(NSUInteger)byteLimit ageLimit:(NSTimeInterval)ageLimit;

// The backing store's entry count and total bytes on disk, a sum the store
// keeps, read off the calling thread; the completion runs on the main thread.
// During the import of the store before it, the entries not yet brought over
// are not counted.
- (void)diskUsageWithCompletion:(void (^)(NSUInteger fileCount, unsigned long long totalBytes))completion;

// Both main thread only, like the delegate deliveries they gate.
- (void)loadWaveformForTrack:(id<VibePlayableItem>)track;

// filed is a waiter. It runs once, on main, after the load's final delivery,
// when the decode it rides has written its entry or given up. YES means the
// entry is on disk, so a cache-only lookup from then on hits. NO means this
// load filed nothing. A request that joins a decode in flight waits on that
// decode, and on its retry if one starts. A worker wedged in a stat or an
// open holds the waiter until the worker returns.
- (void)loadWaveformForTrack:(id<VibePlayableItem>)track filed:(nullable void (^)(BOOL filed))filed;

// Main-thread request and completion. Reads only the disk cache, without
// opening audio or retargeting the active load. A miss answers nil; cancelling
// pending work drops its completion. Preview stats cannot occupy active slots.
- (AudioWorkToken *)cachedWaveformForTrack:(id<VibePlayableItem>)track
                   completion:(void (^)(CodableAudioWaveform * _Nullable waveform))completion;
// Main-thread request and completion. Reads blocks of a complete waveform's
// window at full resolution into its detail, for deep zoom, on a lane of its
// own: one read running and one waiting. A file not on disk is skipped, since
// a zoom must never start a download. The completion runs once the blocks
// are in or could not be read. Cancelling pending work drops it.
- (AudioWorkToken *)loadDetailBlocks:(NSIndexSet *)blocks
                            forTrack:(id<VibePlayableItem>)track
                            waveform:(CodableAudioWaveform *)waveform
                          completion:(dispatch_block_t)completion;

// Decodes and files one file of a library in the background. Main-thread
// request and completion. Scans run one at a time, in the order asked. They
// pause while an open the user waits on is active. filed says whether the
// entry is on disk. This piece's AGENTS.md has the rest.
- (VibeWaveformScanToken *)scanWaveformForTrack:(id<VibePlayableItem>)track
                                     completion:(void (^)(BOOL filed))completion;

// A scan for its observers' results alone, in the same line as the scans
// above. A decode files no entry, builds no summary, and splits no bands. A
// file whose entry holds every result asked for answers from it, with no
// decode. Otherwise a decode runs only the observers it lacks, and an unfiled
// observer is always lacked (AudioWaveformObserver.h). The results reach the
// delegate as a scan's do. analyzed says whether they came.
- (VibeWaveformScanToken *)scanResultsForTrack:(id<VibePlayableItem>)track
                                    completion:(void (^)(BOOL analyzed))completion;

// The same, and when urgent, for a caller that waits on it. An urgent scan
// goes ahead of every scan in the scans' line, runs at user-initiated
// priority, and doesn't wait for an open the user waits on. The line's
// running scan pauses while it runs, then reads on from where it stopped, so
// its results are still the whole file's. Urgent scans run a few at once, the
// oldest first (AGENTS.md).
- (VibeWaveformScanToken *)scanResultsForTrack:(id<VibePlayableItem>)track
                                        urgent:(BOOL)urgent
                                    completion:(void (^)(BOOL analyzed))completion;

// An urgent scan for a caller that asks ahead of its need. It waits in the
// urgent line behind every scan that someone already waits on. When the
// caller starts to wait on it, the token's waitedOn moves it ahead of them.
- (VibeWaveformScanToken *)scanResultsAheadForTrack:(id<VibePlayableItem>)track
                                         completion:(void (^)(BOOL analyzed))completion;

// Supersedes the in-flight load: no further waveform deliveries until the
// next loadWaveformForTrack:. The decode is NOT aborted: it detaches, runs to
// completion and persists, so the next request for that file is a disk hit;
// a file still streaming decodes only while the play's stream lasts, and
// ends unpersisted when the play lets it go.
// Up to two detached decodes run at once; beyond that the oldest is
// cancelled, and its uncancellable stat/open worker keeps the path's claim
// until it returns, so a same-file request waits and restarts once rather
// than adding a stranded worker. A live detached decode is reattached in
// place. A detached decode's results are still delivered, with the track they
// were loaded for. The receiver matches it against its playlist.
- (void)cancelLoad;

@end

@interface VibeWaveformScanToken : NSObject

- (instancetype)init NS_UNAVAILABLE;
+ (instancetype)new NS_UNAVAILABLE;

// Main thread. Drops the completion. A running decode is cancelled outright.
- (void)cancel;

// Main thread. A scan asked ahead that still waits moves ahead of every scan
// asked ahead, as a scan someone waits on. A running scan is left as it is.
- (void)waitedOn;

@end

@protocol AudioWaveformCacheDelegate <NSObject>

// Passes the ARC-managed wrapper so that receivers can retain it. The wrapper
// owns the raw AudioWaveform*, which dies with it. track is the one it was
// loaded for — the latest request's, when a same-window request reattached
// the decode: a load is cancelled when the *next* one starts, so a track
// change that pauses on a slow open leaves the outgoing decode streaming
// snapshots meanwhile, and the receiver matches rather than assumes, like
// every other delivery here. Match by sourceKey: a cue row's data is its
// window's, never its file's.
- (void)audioWaveform:(CodableAudioWaveform *)waveform
          didLoadData:(float)percentLoaded
             forTrack:(id<VibePlayableItem>)track;

@optional

// A load that cannot produce a complete waveform has ended. It fires on the
// main thread only while that load is still current; track lets a receiver
// drop a failure that raced a track change just like a data delivery. A later
// loadWaveformForTrack: starts a fresh attempt for the same window.
- (void)audioWaveformCache:(AudioWaveformCache *)cache didFailToLoadForTrack:(id<VibePlayableItem>)track;

// Delivers an entry's results, by observer identifier, on main after a
// completed load or cache hit, whenever it holds any. They may include
// observers this request did not list. Active loads deliver them after final
// didLoadData:. Detached loads and cache previews can deliver them without a
// waveform callback. Match the track's sourceKey against each playlist row
// before installing a result.
- (void)audioWaveformCache:(AudioWaveformCache *)cache
            didLoadResults:(NSDictionary<NSString *, id> *)results
                  forTrack:(id<VibePlayableItem>)track;

// The same delivery, with the entry key the results were read or decoded
// under (VibeWaveformEntryKey: the file's cacheKey, then the window). It
// names the version of the file the results hold, which a decode checked at
// its end. A receiver that keeps results beside the file's own version
// compares the two. A delegate that implements it gets it instead of the
// one above.
- (void)audioWaveformCache:(AudioWaveformCache *)cache
            didLoadResults:(NSDictionary<NSString *, id> *)results
                  forTrack:(id<VibePlayableItem>)track
                  entryKey:(NSString *)entryKey;

@end

NS_ASSUME_NONNULL_END
