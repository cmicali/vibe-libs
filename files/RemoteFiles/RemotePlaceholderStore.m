//
//  RemotePlaceholderStore.m
//  vibe-libs
//

#import "RemotePlaceholderStoreInternal.h"

#include <fcntl.h>
#include <math.h>
#include <sys/stat.h>
#include <sys/time.h>
#include <sys/xattr.h>
#include <unistd.h>

#import "TailWindowMath.h"
#import "CloudFileMaterializer.h"
#import "HTTPTransferClientInternal.h"
#import "FilePaths.h"
#import "PlaceholderFiles.h"
#import "VibeMacros.h"

// A ranged read slower than this is given up, so a stalled request cannot
// hold a parse worker; the parse fails and a later scan retries it.
static const NSTimeInterval kRangedReadTimeout = 30;
// A fetch reports its file readable once this much of its head is on disk.
// An anti-stutter knob, not a correctness requirement: a reader past the
// bytes written waits for them regardless.
static const uint64_t kStreamReadableBytes = 256 * 1024;
// A live transcode can be paced at playback speed. At 128 kbps, waiting
// for the usual head would take 16 seconds.
static const uint64_t kTranscodeReadableBytes = 32 * 1024;
// A tag read of a file streaming now waits this long for a range its stream
// is about to hold, its first MB or its tail window, before asking the
// server. An app often parses the file it opens beside its download, so the
// bytes arrive about one first byte later either way (1–1.7 s measured on
// Dropbox).
static const NSTimeInterval kStreamedTagWaitSeconds = 3;
static const uint64_t kStreamedTagHeadBytes = 1024 * 1024;
static const char *const kCacheEntryTime = "com.commonwealthrecordings.Vibe.cacheEntryTime";

static NSError *VibePOSIXError(void) {
    return [NSError errorWithDomain:NSPOSIXErrorDomain code:errno userInfo:nil];
}

enum { kMP3StartBytes = 3 };

// An ID3v2 tag, or a frame's sync bits with a layer. AAC's ADTS header has
// the same sync bits and no layer.
static BOOL VibePartStartsAsMP3(NSURL *part) {
    uint8_t head[kMP3StartBytes] = {0};
    int fd = open(part.fileSystemRepresentation, O_RDONLY | O_CLOEXEC);
    if (fd < 0) return NO;
    BOOL read = pread(fd, head, sizeof head, 0) == (ssize_t)sizeof head;
    close(fd);
    return read && (memcmp(head, "ID3", 3) == 0 || (head[0] == 0xFF && (head[1] & 0xE0) == 0xE0 && (head[1] & 0x06)));
}

// All fields are protected by the store's stream condition.
@interface VibeRemoteFetch : NSObject
@property (nonatomic) NSUInteger readers;
@property (nonatomic) BOOL readable;
// Each reader's onReadable until it is called, and the readers whose block
// runs now. A reader's fetch never returns while its block runs.
@property (nonatomic) NSMutableDictionary<NSUUID *, dispatch_block_t> *callbacks;
@property (nonatomic) NSMutableSet<NSUUID *> *calling;
@property (nonatomic) BOOL finished;
@property (nonatomic) NSError *failure;
@property (nonatomic, copy) dispatch_block_t cancel;
// What the part file holds, from the first response on. Nil for a response
// that names no size, unless it is an MP3 that can play as it arrives.
@property (nonatomic) CloudFileAvailability *stream;
@end

@implementation VibeRemoteFetch
@end

@implementation RemotePlaceholderStore {
    NSString *_indexAttribute;
    // The disk queue's: the root exists and is kept out of backups.
    BOOL _rootPrepared;
    // Written on main, read on the disk queue.
    long long _downloadBudget;
    // Parsed directory indexes by path, NSNull for "none"; a ranged read asks
    // for one per block. Every write replaces its entry.
    NSCache<NSString *, id> *_indexes;
    // Each fetch by the file's comparable path, from its start to its end.
    // Under the condition, broadcast at the start, at the first response, and
    // at the end, which a tag read waits on.
    NSCondition *_streamsCondition;
    NSMutableDictionary<NSString *, VibeRemoteFetch *> *_fetching;
}

- (instancetype)initWithClient:(HTTPTransferClient *)client
                       rootURL:(NSURL *)rootURL
                indexAttribute:(NSString *)indexAttribute
                downloadBudget:(long long)downloadBudget {
    self = [super init];
    if (self) {
        _client = client;
        _rootURL = [rootURL copy];
        _indexAttribute = [indexAttribute copy];
        _downloadBudget = downloadBudget;
        _indexes = [[NSCache alloc] init];
        _streamsCondition = [[NSCondition alloc] init];
        _fetching = [NSMutableDictionary dictionary];
        _streamedTagWait = kStreamedTagWaitSeconds;
        NSString *label = [NSString stringWithFormat:@"vibe-libs.remotefiles.%@-store",
                           self.logName.lowercaseString];
        _diskQueue = dispatch_queue_create(label.UTF8String,
                dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_UTILITY, 0));
    }
    return self;
}

- (void)installAsRemoteBackend {
    // TRAP: a nil root removes every backend, another store's too, once
    // Release compiles setRemoteRoot:'s assert out. Application Support can
    // fail to resolve.
    if (!_rootURL) {
        LogError(@"%@: no root, so no backend is installed", self.logName);
        return;
    }
    [CloudFileMaterializer setRemoteRoot:_rootURL
                                   fetch:^BOOL(NSURL *url, dispatch_block_t onReadable,
                                               void (^onCancel)(dispatch_block_t), NSError **error) {
        return [self fetchPlaceholderAtURL:url onReadable:onReadable onCancel:onCancel error:error];
    } read:^NSData *(NSURL *url, uint64_t offset, uint64_t length, NSError **error) {
        return [self readPlaceholderAtURL:url offset:offset length:length error:error];
    } availability:^CloudFileAvailability *(NSURL *url) {
        return [self availabilityForURL:url];
    }];
}

- (BOOL)containsURL:(NSURL *)url {
    if (!url.isFileURL) {
        return NO;
    }
    NSString *root = VibeComparablePath(_rootURL.path);
    NSString *path = VibeComparablePath(url.path);
    // The separator on both sides: "/Links" never covers "/Links Old".
    root = [root hasSuffix:@"/"] ? root : [root stringByAppendingString:@"/"];
    path = [path hasSuffix:@"/"] ? path : [path stringByAppendingString:@"/"];
    return [path hasPrefix:root];
}

#pragma mark - The placeholder

+ (BOOL)writePlaceholderAtURL:(NSURL *)url size:(long long)size modified:(time_t)modified {
    NSURL *directory = url.URLByDeletingLastPathComponent;
    NSURL *temp = [directory URLByAppendingPathComponent:
            [NSString stringWithFormat:@".%@.vibe-placeholder", url.lastPathComponent]];
    unlink(temp.fileSystemRepresentation);
    int fd = open(temp.fileSystemRepresentation, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC, 0600);
    if (fd < 0) {
        return NO;
    }
    struct timeval times[2] = {{modified, 0}, {modified, 0}};
    BOOL made = ftruncate(fd, size) == 0 && futimes(fd, times) == 0 && fchmod(fd, 0) == 0;
    close(fd);
    struct stat st;
    if (made && lstat(url.fileSystemRepresentation, &st) == 0 && S_ISDIR(st.st_mode)) {
        [NSFileManager.defaultManager removeItemAtURL:url error:NULL];
    }
    if (!made || rename(temp.fileSystemRepresentation, url.fileSystemRepresentation) != 0) {
        unlink(temp.fileSystemRepresentation);
        return NO;
    }
    return YES;
}

+ (BOOL)installPart:(NSURL *)part atURL:(NSURL *)url modified:(time_t)modified error:(NSError **)error {
    if (chmod(part.fileSystemRepresentation, 0644) != 0) {
        if (error) *error = VibePOSIXError();
        unlink(part.fileSystemRepresentation);
        return NO;
    }
    if (modified >= 0) {
        struct timeval times[2] = {{modified, 0}, {modified, 0}};
        utimes(part.fileSystemRepresentation, times);
    }
    // APFS can move the creation date back to the remote modification date.
    // Stamp the part so the rename publishes the bytes and their age together.
    [self stampDownloadAtURL:part usedAt:NSDate.date.timeIntervalSince1970];
    if (rename(part.fileSystemRepresentation, url.fileSystemRepresentation) != 0) {
        if (error) *error = VibePOSIXError();
        unlink(part.fileSystemRepresentation);
        return NO;
    }
    return YES;
}

+ (void)stampDownloadAtURL:(NSURL *)url usedAt:(NSTimeInterval)time {
    setxattr(url.fileSystemRepresentation, kCacheEntryTime, &time, sizeof(time), 0, XATTR_NOFOLLOW);
}

#pragma mark - Hooks

- (id)remoteTargetForURL:(NSURL *)url error:(NSError **)error {
    if (error) *error = [NSError errorWithDomain:NSPOSIXErrorDomain code:ENOENT userInfo:nil];
    return nil;
}

- (dispatch_block_t)readTarget:(id)target
                        offset:(uint64_t)offset
                        length:(uint64_t)length
                    completion:(void (^)(NSData *, NSDictionary *, NSError *))completion {
    return [_client readTarget:target offset:offset length:length completion:completion];
}

- (time_t)modificationTimeOfMetadata:(NSDictionary *)metadata forURL:(NSURL *)url {
    struct stat st;
    return lstat(url.fileSystemRepresentation, &st) == 0 ? st.st_mtimespec.tv_sec : -1;
}

- (BOOL)readsByRangeAtURL:(NSURL *)url {
    return YES;
}

- (BOOL)streamsUnsizedMP3AtURL:(NSURL *)url {
    return NO;
}

- (NSURL *)budgetRootURL {
    return _rootURL;
}

- (void)downloadsDidChangeWithTotal:(long long)total {
}

- (NSString *)logName {
    return @"Remote";
}

// The client says whether a log line may name a file or quote a version.
- (NSString *)loggedNameOfURL:(NSURL *)url {
    return _client.logsNames ? url.lastPathComponent : @"remote file";
}

- (NSString *)loggedVersion:(NSString *)version {
    return _client.logsNames ? version : @"withheld";
}

#pragma mark - The index

// Keyed by the comparable spelling: a write through /var and a read through
// /private/var are one directory.
- (NSDictionary *)indexOfDirectory:(NSURL *)directory {
    return [self indexOfDirectory:directory key:VibeComparablePath(directory.path)];
}

- (NSDictionary *)indexOfDirectory:(NSURL *)directory key:(NSString *)key {
    id cached = [_indexes objectForKey:key];
    if (cached) {
        return cached == NSNull.null ? nil : cached;
    }
    NSDictionary *index = nil;
    const char *path = directory.fileSystemRepresentation;
    const char *name = _indexAttribute.UTF8String;
    ssize_t size = getxattr(path, name, NULL, 0, 0, XATTR_NOFOLLOW);
    if (size > 0) {
        NSMutableData *data = [NSMutableData dataWithLength:(NSUInteger)size];
        if (getxattr(path, name, data.mutableBytes, (size_t)size, 0, XATTR_NOFOLLOW) == size) {
            id parsed = [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];
            index = [parsed isKindOfClass:NSDictionary.class] ? parsed : nil;
        }
    }
    [_indexes setObject:index ?: NSNull.null forKey:key];
    return index;
}

// Unchanged indexes are not rewritten: every visit relists its folder.
- (void)writeIndex:(NSDictionary *)index ofDirectory:(NSURL *)directory {
    NSString *key = VibeComparablePath(directory.path);
    if ([[self indexOfDirectory:directory key:key] isEqualToDictionary:index]) {
        return;
    }
    NSData *data = [NSJSONSerialization dataWithJSONObject:index options:0 error:NULL];
    if (setxattr(directory.fileSystemRepresentation, _indexAttribute.UTF8String, data.bytes, data.length, 0,
                 XATTR_NOFOLLOW) != 0) {
        LogWarn(@"%@: could not index %@: %s", self.logName, [self loggedNameOfURL:directory], strerror(errno));
        [_indexes removeObjectForKey:key];
        return;
    }
    [_indexes setObject:index forKey:key];
}

- (void)forgetCachedIndexes {
    [_indexes removeAllObjects];
}

- (void)prepareRoot {
    if (_rootPrepared) {
        return;
    }
    [NSFileManager.defaultManager createDirectoryAtURL:_rootURL withIntermediateDirectories:YES attributes:nil
                                                 error:NULL];
    [_rootURL setResourceValue:@YES forKey:NSURLIsExcludedFromBackupKey error:NULL];
    _rootPrepared = YES;
}

#pragma mark - Downloads (the disk queue)

- (dispatch_block_t)downloadTarget:(id)target
                   installingAtURL:(NSURL *)url
                          progress:(void (^)(uint64_t, int64_t, NSString *))progress
                        completion:(void (^)(NSError *))completion {
    NSURL *part = [PlaceholderFiles remotePlaceholderPartURL:url];
    return [_client downloadTarget:target toURL:part progress:progress completion:^(NSDictionary *metadata,
                                                                                    NSError *error) {
        // A subclass can synchronously consult its disk queue for the date.
        time_t modified = error ? -1 : [self modificationTimeOfMetadata:metadata forURL:url];
        dispatch_async(self->_diskQueue, ^{
            NSError *failure = error;
            if (!failure) {
                [RemotePlaceholderStore installPart:part atURL:url modified:modified error:&failure];
            }
            completion(failure);
        });
    }];
}

- (NSArray<NSDictionary *> *)downloadsUnder:(NSURL *)root {
    NSMutableArray<NSDictionary *> *downloads = [NSMutableArray array];
    NSDirectoryEnumerator<NSURL *> *walk = [NSFileManager.defaultManager
            enumeratorAtURL:root
 includingPropertiesForKeys:nil
                    options:NSDirectoryEnumerationSkipsHiddenFiles
               errorHandler:nil];
    for (NSURL *url in walk) {
        struct stat st;
        if (lstat(url.fileSystemRepresentation, &st) != 0 || !S_ISREG(st.st_mode)
                || VibeFileModeIsRemotePlaceholder(st.st_mode)) {
            continue;
        }
        NSTimeInterval installed = 0;
        if (getxattr(url.fileSystemRepresentation, kCacheEntryTime, &installed, sizeof(installed), 0,
                     XATTR_NOFOLLOW) != sizeof(installed) || !isfinite(installed) || installed <= 0) {
            // Older downloads have no stamp. Installing the file changed its inode locally.
            installed = st.st_ctimespec.tv_sec + st.st_ctimespec.tv_nsec / 1e9;
        }
        [downloads addObject:@{@"url": url, @"size": @(st.st_size), @"modified": @(st.st_mtimespec.tv_sec),
                               @"downloaded": @(installed)}];
    }
    [downloads sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        return [a[@"downloaded"] compare:b[@"downloaded"]];
    }];
    return downloads;
}

// Size and mtime are kept, so the cache key, and with it the cached tags and
// waveform, still match when the file is downloaded again.
- (BOOL)evictDownload:(NSDictionary *)download {
    return [RemotePlaceholderStore writePlaceholderAtURL:download[@"url"] size:[download[@"size"] longLongValue]
                                                modified:(time_t)[download[@"modified"] longLongValue]];
}

// Oldest first, never the one just fetched: it is about to be opened.
- (long long)enforceDownloadBudgetKeeping:(NSURL *)keep {
    NSURL *root = self.budgetRootURL;
    if (!root) {
        return 0;
    }
    NSArray<NSDictionary *> *downloads = [self downloadsUnder:root];
    long long total = 0;
    for (NSDictionary *download in downloads) {
        total += [download[@"size"] longLongValue];
    }
    NSString *kept = VibeComparablePath(keep.path);
    for (NSDictionary *download in downloads) {
        if (total <= self.downloadBudget) {
            break;
        }
        if ([VibeComparablePath([download[@"url"] path]) isEqualToString:kept]) {
            continue;
        }
        if ([self evictDownload:download]) {
            total -= [download[@"size"] longLongValue];
            LogInfo(@"%@: over budget, %@ back to a placeholder", self.logName,
                    [self loggedNameOfURL:download[@"url"]]);
        }
    }
    return total;
}

- (long long)downloadBudget {
    return __atomic_load_n(&_downloadBudget, __ATOMIC_RELAXED);
}

// Applied on the disk queue as a fetch's landing applies it: a smaller
// budget sends the oldest back to placeholders at once, and the new total is
// reported. A reader of one keeps its open file.
- (void)setDownloadBudget:(long long)downloadBudget {
    __atomic_store_n(&_downloadBudget, downloadBudget, __ATOMIC_RELAXED);
    dispatch_async(_diskQueue, ^{
        [self downloadsDidChangeWithTotal:[self enforceDownloadBudgetKeeping:nil]];
    });
}

- (void)measureDownloadsWithCompletion:(void (^)(long long))completion {
    dispatch_async(_diskQueue, ^{
        NSURL *root = self.budgetRootURL;
        long long total = 0;
        for (NSDictionary *download in root ? [self downloadsUnder:root] : @[]) {
            total += [download[@"size"] longLongValue];
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            completion(total);
        });
    });
}

- (void)removeDownloadsWithCompletion:(dispatch_block_t)completion {
    dispatch_async(_diskQueue, ^{
        NSURL *root = self.budgetRootURL;
        NSUInteger removed = 0;
        long long kept = 0;
        for (NSDictionary *download in root ? [self downloadsUnder:root] : @[]) {
            if ([self evictDownload:download]) {
                removed++;
            }
            else {
                kept += [download[@"size"] longLongValue];
            }
        }
        LogInfo(@"%@: removed %lu downloads", self.logName, (unsigned long)removed);
        [self downloadsDidChangeWithTotal:kept];
        dispatch_async(dispatch_get_main_queue(), completion);
    });
}

#pragma mark - Ranged reads

// What a file streaming now holds of a range, from its part file or its tail
// window: the longest prefix held, nil for none. Waits a few seconds for a
// range its stream is about to hold.
- (nullable NSData *)streamedBytesOfURL:(NSURL *)url at:(uint64_t)offset length:(uint64_t)length {
    NSString *key = VibeComparablePath(url.path);
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:self.streamedTagWait];
    [_streamsCondition lock];
    CloudFileAvailability *stream = _fetching[key].stream;
    while (!stream && _fetching[key] && [_streamsCondition waitUntilDate:deadline]) {
        stream = _fetching[key].stream;
    }
    [_streamsCondition unlock];
    if (!stream) {
        return nil;
    }
    uint64_t window = VibeAudioFileTailWindowBytes(url.pathExtension, stream.size);
    if (offset + length <= kStreamedTagHeadBytes || (window > 0 && offset >= stream.size - window)) {
        [stream waitForBytesAt:offset length:length windowInto:NULL capacity:0 copied:NULL interrupted:nil
                      deadline:deadline error:NULL];
    }
    return [stream readyBytesAt:offset length:length];
}

- (NSData *)readPlaceholderAtURL:(NSURL *)url
                          offset:(uint64_t)offset
                          length:(uint64_t)length
                           error:(NSError **)error {
    id target = [self remoteTargetForURL:url error:error];
    if (!target) {
        return nil;
    }
    if (length == 0) {
        if (error) *error = [NSError errorWithDomain:NSPOSIXErrorDomain code:EINVAL userInfo:nil];
        return nil;
    }
    NSData *held = [self streamedBytesOfURL:url at:offset length:length];
    if (held.length == length) {
        return held;
    }
    if (![self readsByRangeAtURL:url]) {
        if (error) *error = [NSError errorWithDomain:NSPOSIXErrorDomain code:ENOTSUP userInfo:nil];
        return nil;
    }
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    __block NSData *bytes = nil;
    __block NSError *failure = nil;
    dispatch_block_t cancel = [self readTarget:target offset:offset + held.length length:length - held.length
                                    completion:^(NSData *data, NSDictionary *metadata, NSError *readError) {
        bytes = data;
        failure = readError;
        dispatch_semaphore_signal(done);
    }];
    if (dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW,
            (int64_t)(kRangedReadTimeout * NSEC_PER_SEC))) != 0) {
        cancel();
        // The cancel completes the read; its answer is the timeout's.
        dispatch_semaphore_wait(done, DISPATCH_TIME_FOREVER);
        if (error) *error = [NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorTimedOut userInfo:nil];
        return nil;
    }
    if (!bytes && error) {
        *error = failure;
    }
    if (bytes && held.length > 0) {
        NSMutableData *joined = [held mutableCopy];
        [joined appendData:bytes];
        bytes = joined;
    }
    return bytes;
}

#pragma mark - Fetch

// One ranged read of a file's last `window` bytes, on the call session, so it
// never queues behind a download's writes; `landed` gets the bytes and the
// version they are of, or nil and nil on a failure. A failure is not the
// transfer's: the window stays absent, and reads there wait for the download.
- (dispatch_block_t)readTailOfTarget:(id)target
                                size:(uint64_t)size
                              window:(uint64_t)window
                                name:(NSString *)name
                              landed:(void (^)(NSData *_Nullable bytes, NSString *_Nullable version))landed {
    NSError *cancelled = [_client errorWithCode:VibeHTTPErrorCancelled description:@"cancelled"];
    return [self readTarget:target offset:size - window length:window
                 completion:^(NSData *data, NSDictionary *metadata, NSError *error) {
        if (data.length == window) {
            landed(data, [self.client versionOfMetadata:metadata]);
            return;
        }
        if (!([error.domain isEqualToString:cancelled.domain] && error.code == cancelled.code)) {
            LogWarn(@"%@: no tail window for %@ (%lu bytes): %@", self.logName, name, (unsigned long)data.length,
                    self.client.logsNames ? error.localizedDescription : @(error.code));
        }
        landed(nil, nil);
    }];
}

// The tail read's bytes, once the download's first response is in too, by
// the rule fetchPlaceholderAtURL: states. Nil bytes, a failure already
// logged, or no stream (a response naming no size) install nothing.
- (void)installTail:(NSData *)bytes
            version:(NSString *)version
               into:(CloudFileAvailability *)stream
      pinnedVersion:(NSString *)pinned
         listedSize:(uint64_t)listed
               name:(NSString *)name
              since:(CFAbsoluteTime)start {
    if (!bytes || !stream) {
        return;
    }
    if (version.length == 0 || ![version isEqualToString:pinned] || stream.size != listed) {
        LogWarn(@"%@: dropped the tail window for %@: version %@ of %llu bytes, the download's version %@ of %llu",
                self.logName, name, [self loggedVersion:version], listed, [self loggedVersion:pinned], stream.size);
        return;
    }
    [stream installWindow:bytes atOffset:listed - bytes.length];
    LogInfo(@"%@: tail window for %@ at %.2fs into the fetch, %llu of %llu bytes downloaded by then", self.logName,
            name, CFAbsoluteTimeGetCurrent() - start, stream.writtenBytes, stream.size);
}

- (CloudFileAvailability *)availabilityForURL:(NSURL *)url {
    NSString *key = VibeComparablePath(url.path);
    [_streamsCondition lock];
    CloudFileAvailability *availability = _fetching[key].stream;
    [_streamsCondition unlock];
    return availability;
}

- (BOOL)isFetchingURL:(NSURL *)url {
    NSString *key = VibeComparablePath(url.path);
    [_streamsCondition lock];
    BOOL fetching = _fetching[key] != nil;
    [_streamsCondition unlock];
    return fetching;
}

- (BOOL)fetchPlaceholderAtURL:(NSURL *)url
                   onReadable:(dispatch_block_t)onReadable
                     onCancel:(void (^)(dispatch_block_t))onCancel
                        error:(NSError **)error {
    id target = [self remoteTargetForURL:url error:error];
    if (!target) {
        return NO;
    }
    NSString *key = VibeComparablePath(url.path);
    NSUUID *reader = NSUUID.UUID;
    __block VibeRemoteFetch *fetch = nil;
    __block BOOL left = NO;
    onCancel(^{
        dispatch_block_t cancel = nil;
        [self->_streamsCondition lock];
        if (!left && !fetch.finished) {
            left = YES;
            [fetch.callbacks removeObjectForKey:reader];
            if (fetch && --fetch.readers == 0) cancel = fetch.cancel;
            [self->_streamsCondition broadcast];
        }
        [self->_streamsCondition unlock];
        if (cancel) cancel();
    });

    [_streamsCondition lock];
    // The last reader cancelled. Wait for the writer to release the part.
    while (!left && _fetching[key] && !_fetching[key].readers) [_streamsCondition wait];
    if (left) {
        [_streamsCondition unlock];
        if (error) *error = [_client errorWithCode:VibeHTTPErrorCancelled description:@"cancelled"];
        return NO;
    }
    fetch = _fetching[key];
    BOOL start = !fetch;
    if (start) {
        _fetching[key] = fetch = [VibeRemoteFetch new];
        fetch.callbacks = [NSMutableDictionary dictionary];
        fetch.calling = [NSMutableSet set];
    }
    fetch.readers++;
    if (onReadable) fetch.callbacks[reader] = [onReadable copy];
    BOOL ready = onReadable && fetch.readable;
    [_streamsCondition unlock];
    if (ready) [_client.downloadSession.delegateQueue addOperationWithBlock:^{ [self callReadersOfFetch:fetch]; }];
    if (start) {
        dispatch_block_t cancel = [self startFetch:fetch target:target url:url key:key];
        [_streamsCondition lock];
        if (!fetch.finished) fetch.cancel = cancel;
        BOOL abandoned = !fetch.readers && !fetch.finished;
        [_streamsCondition unlock];
        if (abandoned) cancel();
    }

    [_streamsCondition lock];
    while ((!fetch.finished && (!left || !fetch.readers)) || [fetch.calling containsObject:reader]) {
        [_streamsCondition wait];
    }
    NSError *failure = fetch.failure;
    [_streamsCondition unlock];
    if (left && !failure) failure = [_client errorWithCode:VibeHTTPErrorCancelled description:@"cancelled"];
    if (error && failure) *error = failure;
    return !failure;
}

// The client's delivery queue. Each block is taken as it is called, so one
// whose reader left first, or whose fetch finished, is never called.
- (void)callReadersOfFetch:(VibeRemoteFetch *)fetch {
    [_streamsCondition lock];
    for (NSUUID *reader; (reader = fetch.callbacks.keyEnumerator.nextObject);) {
        dispatch_block_t callback = fetch.callbacks[reader];
        [fetch.callbacks removeObjectForKey:reader];
        [fetch.calling addObject:reader];
        [_streamsCondition unlock];
        callback();
        [_streamsCondition lock];
        [fetch.calling removeObject:reader];
        [_streamsCondition broadcast];
    }
    [_streamsCondition unlock];
}

- (dispatch_block_t)startFetch:(VibeRemoteFetch *)fetch target:(id)target url:(NSURL *)url key:(NSString *)key {
    CFAbsoluteTime start = CFAbsoluteTimeGetCurrent();
    NSURL *part = [PlaceholderFiles remotePlaceholderPartURL:url];
    NSString *name = [self loggedNameOfURL:url]; // for the log alone
    // The client's delivery queue's, and the completion runs after its last
    // progress call. The size is the response's, not the placeholder's: a
    // file changed since its placeholder was written is downloaded as it is
    // now.
    __block CloudFileAvailability *stream = nil;
    __block BOOL readable = NO;
    // TRAP: the tail read starts beside the download, by the same target, so
    // it lands about when the head does instead of a round trip after it; but
    // a read of the target answers whatever version is current when it is
    // served. Its window is installed only by whichever of the two answers
    // lands second, only when both name the same version and the download's
    // size is the placeholder's its offset came from; a missing version on
    // either side drops it. Installed unchecked, another version's tail would
    // decode as this one's. Under _streamsCondition: what each side knew when
    // the other landed.
    struct stat listing;
    uint64_t listed = stat(url.fileSystemRepresentation, &listing) == 0 ? (uint64_t)listing.st_size : 0;
    uint64_t window = [self readsByRangeAtURL:url] ? VibeAudioFileTailWindowBytes(url.pathExtension, listed) : 0;
    __block BOOL headKnown = NO;
    __block NSString *headVersion = nil;
    __block NSData *tailBytes = nil;
    __block NSString *tailVersion = nil;
    dispatch_block_t cancelTail = window == 0 ? nil
            : [self readTailOfTarget:target size:listed window:window name:name
                              landed:^(NSData *bytes, NSString *version) {
        [self->_streamsCondition lock];
        BOOL settle = headKnown;
        if (!settle) {
            tailBytes = bytes;
            tailVersion = version;
        }
        CloudFileAvailability *into = stream;
        NSString *pinned = headVersion;
        [self->_streamsCondition unlock];
        if (settle) {
            [self installTail:bytes version:version into:into pinnedVersion:pinned listedSize:listed name:name
                        since:start];
        }
    }];
    return [self downloadTarget:target installingAtURL:url
                         progress:^(uint64_t written, int64_t size, NSString *version) {
        if (!headKnown) {
            // Only the MP3 decoder can walk frames without a known end. A WAV,
            // M4A, or AAC file named .mp3 opens only once it is whole.
            BOOL unknown = size < 0;
            BOOL unsizedMP3 = unknown && [url.pathExtension.lowercaseString isEqual:@"mp3"]
                    && [self streamsUnsizedMP3AtURL:url];
            if (unsizedMP3 && written < kMP3StartBytes) return;
            CloudFileAvailability *made = unknown && !(unsizedMP3 && VibePartStartsAsMP3(part)) ? nil
                    : [[CloudFileAvailability alloc] initWithPartURL:part size:unknown ? UINT64_MAX : (uint64_t)size];
            [self->_streamsCondition lock];
            fetch.stream = made;
            stream = made;
            headKnown = YES;
            headVersion = version;
            [self->_streamsCondition broadcast];
            NSData *bytes = tailBytes;
            NSString *landedVersion = tailVersion;
            tailBytes = nil;
            [self->_streamsCondition unlock];
            [self installTail:bytes version:landedVersion into:made pinnedVersion:version listedSize:listed
                         name:name since:start];
        }
        if (!stream) {
            return;
        }
        if (size >= 0) [stream noteSize:(uint64_t)size];
        [stream noteWrittenBytes:written];
        uint64_t threshold = size < 0 ? kTranscodeReadableBytes : kStreamReadableBytes;
        if (!readable && written >= threshold && written < stream.size) {
            readable = YES;
            LogInfo(@"%@: %@ readable at %llu of %llu bytes, %.2fs into the fetch", self.logName, name,
                    written, stream.size, CFAbsoluteTimeGetCurrent() - start);
            [self->_streamsCondition lock];
            fetch.readable = YES;
            [self->_streamsCondition unlock];
            // Before the next chunk or the install. A reader joining later
            // sees the flag and queues its own call.
            [self callReadersOfFetch:fetch];
        }
    } completion:^(NSError *downloadError) {
        if (cancelTail) {
            cancelTail();
        }
        // TRAP: finished after the install and before the lookup forgets it.
        // A reader whose part open missed the rename waits for the finish,
        // then opens url; one looking it up next opens url, the whole file.
        // A failure's part is deleted, or kept for the next fetch to continue
        // when the link ended the transfer (HTTPTransferClient); either way
        // that same wait turns into the failure, never a missing file or a
        // short read.
        if (!downloadError) [stream noteSize:stream.writtenBytes];
        [stream finishWithError:downloadError];
        [self->_streamsCondition lock];
        fetch.failure = downloadError;
        fetch.finished = YES;
        fetch.cancel = nil;
        fetch.callbacks = nil;
        [self->_fetching removeObjectForKey:key];
        [self->_streamsCondition broadcast];
        [self->_streamsCondition unlock];
        if (!downloadError) {
            LogInfo(@"%@: downloaded %@ in %.1fs", self.logName, name, CFAbsoluteTimeGetCurrent() - start);
        }
        // The reader can open the file now. Finish this budget pass before
        // the next install, so an older pass never protects the wrong song.
        if (!downloadError) {
            [self downloadsDidChangeWithTotal:[self enforceDownloadBudgetKeeping:url]];
        }
    }];
}

@end
