
#import <XCTest/XCTest.h>

#include <stdatomic.h>
#include <stdlib.h>
#include <sys/stat.h>
#include <sys/xattr.h>

#import "CloudFileMaterializer.h"
#import "HTTPStub.h"
#import "HTTPTransferClientInternal.h"
#import "NSURL+Hash.h"
#import "PlaceholderFiles.h"
#import "RemotePlaceholderStoreInternal.h"
#import "TailWindowMath.h"

static NSString *const kIndexAttribute = @"vibe-libs.remotefiles.tests.store";
static const char *const kVersionAttribute = "com.commonwealthrecordings.Vibe.rev";
static const time_t kStamp = 1577934245;
// RemotePlaceholderStore's kStreamReadableBytes.
static const uint64_t kReadableBytes = 256 * 1024;
// Where a streaming download is held: past readable, short of the end.
static const NSUInteger kStallBytes = 5 * 64 * 1024;

// What PlaceholderFiles reads as a placeholder under a registered root.
static BOOL IsPlaceholder(NSURL *url) {
    struct stat st = StatOf(url);
    return S_ISREG(st.st_mode) && VibeFileModeIsRemotePlaceholder(st.st_mode);
}

// A root that failed to resolve. The analyzer sees a root, since it would
// flag the nil the test passes on purpose.
static NSURL *NoRoot(void) {
#ifdef __clang_analyzer__
    return [NSURL fileURLWithPath:@"/"];
#else
    return nil;
#endif
}

@interface TestPlaceholderStore : RemotePlaceholderStore
// File name → the URL it stands for.
@property (atomic, copy) NSDictionary<NSString *, NSURL *> *targets;
@property (atomic) BOOL readsByRange;
@property (atomic) BOOL unknownSize;
@property (atomic) BOOL streamsUnsizedMP3;
// Every ranged read fails with it, sending nothing.
@property (atomic) NSError *rangedReadError;
@property (atomic, readonly) NSArray<NSNumber *> *reportedTotals;
@end

@implementation TestPlaceholderStore {
    NSMutableArray<NSNumber *> *_totals;
}

- (id)remoteTargetForURL:(NSURL *)url error:(NSError **)error {
    NSURL *target = self.targets[url.lastPathComponent];
    return target ?: [super remoteTargetForURL:url error:error];
}

- (dispatch_block_t)downloadTarget:(id)target installingAtURL:(NSURL *)url
                          progress:(void (^)(uint64_t, int64_t, NSString *))progress
                        completion:(void (^)(NSError *))completion {
    return [super downloadTarget:target installingAtURL:url progress:^(uint64_t written, int64_t size, NSString *version) {
        if (progress) progress(written, self.unknownSize ? -1 : size, version);
    } completion:completion];
}

- (dispatch_block_t)readTarget:(id)target offset:(uint64_t)offset length:(uint64_t)length
                    completion:(void (^)(NSData *, NSDictionary *, NSError *))completion {
    NSError *failure = self.rangedReadError;
    if (!failure) return [super readTarget:target offset:offset length:length completion:completion];
    completion(nil, nil, failure);
    return ^{};
}

- (BOOL)readsByRangeAtURL:(NSURL *)url {
    return self.readsByRange;
}

- (BOOL)streamsUnsizedMP3AtURL:(NSURL *)url {
    return self.streamsUnsizedMP3 || [super streamsUnsizedMP3AtURL:url];
}

// A CUE sheet is kept whole, as a subclass keeps the playlists it reads.
- (NSArray<NSDictionary *> *)downloadsUnder:(NSURL *)root {
    NSMutableArray<NSDictionary *> *downloads = [[super downloadsUnder:root] mutableCopy];
    [downloads filterUsingPredicate:[NSPredicate predicateWithBlock:^BOOL(NSDictionary *download, NSDictionary *bindings) {
        return ![[download[@"url"] pathExtension] isEqualToString:@"cue"];
    }]];
    return downloads;
}

- (void)downloadsDidChangeWithTotal:(long long)total {
    @synchronized (self) {
        if (!_totals) {
            _totals = [NSMutableArray array];
        }
        [_totals addObject:@(total)];
    }
}

- (NSArray<NSNumber *> *)reportedTotals {
    @synchronized (self) {
        return [_totals copy] ?: @[];
    }
}

@end

@interface PrivateTransferClient : HTTPTransferClient
@end

@implementation PrivateTransferClient

- (BOOL)logsNames {
    return NO;
}

@end

@interface RemotePlaceholderStoreTests : XCTestCase
@end

@implementation RemotePlaceholderStoreTests {
    HTTPStub *_stub;
    HTTPTransferClient *_client;
    TestPlaceholderStore *_store;
    NSURL *_root;
    NSURL *_album;
    NSMutableArray<dispatch_semaphore_t> *_gates;
}

- (void)setUp {
    [super setUp];
    _stub = [[HTTPStub alloc] init];
    _client = [[HTTPTransferClient alloc] initWithConfiguration:_stub.configuration];
    _client.retryDelayScale = 0.01;
    _gates = [NSMutableArray array];
    NSString *base = [NSTemporaryDirectory() stringByAppendingPathComponent:
            [NSString stringWithFormat:@"RemotePlaceholderStoreTests-%@", NSUUID.UUID.UUIDString]];
    [NSFileManager.defaultManager createDirectoryAtPath:base withIntermediateDirectories:YES attributes:nil error:NULL];
    char resolved[PATH_MAX];
    _root = [NSURL fileURLWithPath:@(realpath(base.fileSystemRepresentation, resolved)) isDirectory:YES];
    _album = [_root URLByAppendingPathComponent:@"Album" isDirectory:YES];
    [NSFileManager.defaultManager createDirectoryAtURL:_album withIntermediateDirectories:YES attributes:nil error:NULL];
    _store = [self storeWithBudget:1LL << 40];
}

- (void)tearDown {
    [CloudFileMaterializer setRemoteRoot:nil fetch:nil read:nil availability:nil];
    // A held stub delivery goes on to find its load stopped.
    for (dispatch_semaphore_t gate in _gates) {
        dispatch_semaphore_signal(gate);
        dispatch_semaphore_signal(gate);
    }
    [NSFileManager.defaultManager removeItemAtURL:_root error:NULL];
    [super tearDown];
}

- (TestPlaceholderStore *)storeWithBudget:(long long)budget {
    TestPlaceholderStore *store = [[TestPlaceholderStore alloc] initWithClient:_client rootURL:_root
                                                                 indexAttribute:kIndexAttribute
                                                                 downloadBudget:budget];
    store.readsByRange = YES;
    store.targets = _store.targets;
    return store;
}

- (dispatch_semaphore_t)gate {
    dispatch_semaphore_t gate = dispatch_semaphore_create(0);
    [_gates addObject:gate];
    return gate;
}

// A placeholder for `bytes` served at /<name> with a strong ETag.
- (NSURL *)placeholder:(NSString *)name bytes:(NSData *)bytes {
    [_stub serveData:bytes atPath:[@"/" stringByAppendingString:name] headers:@{@"ETag": @"\"v1\""}];
    NSMutableDictionary *targets = [_store.targets mutableCopy] ?: [NSMutableDictionary dictionary];
    targets[name] = [_stub URLForPath:name];
    _store.targets = targets;
    NSURL *url = [_album URLByAppendingPathComponent:name];
    XCTAssertTrue([RemotePlaceholderStore writePlaceholderAtURL:url size:(long long)bytes.length modified:kStamp]);
    return url;
}

// Both requests a fetch sends, the download and its tail read, arrive in
// either order, and steps go to requests by arrival: each takes a stall past
// the tail's whole length, so only the download is held.
- (dispatch_semaphore_t)stallStreamOf:(NSString *)name {
    dispatch_semaphore_t gate = [self gate];
    NSString *path = [@"/" stringByAppendingString:name];
    [_stub queueStep:[HTTPStubStep stallAfter:kStallBytes gate:gate] forPath:path];
    [_stub queueStep:[HTTPStubStep stallAfter:kStallBytes gate:gate] forPath:path];
    return gate;
}

typedef struct {
    XCTestExpectation *returned;
    XCTestExpectation *readable;
} FetchExpectations;

// The fetch on a worker, as the materializer runs it. `fetched` gets its
// answer; `cancel` the block it hands back.
- (FetchExpectations)startFetch:(NSURL *)url
                        fetched:(void (^)(BOOL fetched, NSError *error))fetched
                         cancel:(void (^)(dispatch_block_t cancel))cancel {
    XCTestExpectation *returned = [self expectationWithDescription:@"fetch returned"];
    XCTestExpectation *readable = [self expectationWithDescription:@"readable"];
    TestPlaceholderStore *store = _store;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        NSError *error = nil;
        BOOL answer = [store fetchPlaceholderAtURL:url onReadable:^{
            [readable fulfill];
        } onCancel:^(dispatch_block_t block) {
            if (cancel) {
                cancel(block);
            }
        } error:&error];
        fetched(answer, error);
        [returned fulfill];
    });
    return (FetchExpectations){returned, readable};
}

- (BOOL)fetch:(NSURL *)url {
    NSError *error = nil;
    BOOL fetched = [_store fetchPlaceholderAtURL:url onReadable:nil onCancel:^(dispatch_block_t cancel) {
    } error:&error];
    XCTAssertNil(error);
    return fetched;
}

- (long long)measuredDownloads {
    XCTestExpectation *measured = [self expectationWithDescription:@"measure"];
    __block long long bytes = -1;
    [_store measureDownloadsWithCompletion:^(long long total) {
        bytes = total;
        [measured fulfill];
    }];
    [self waitForExpectations:@[measured] timeout:VIBE_TEST_HANG_TIMEOUT];
    return bytes;
}

- (void)waitUntil:(BOOL (^)(void))condition {
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:VIBE_TEST_HANG_TIMEOUT];
    while (!condition() && deadline.timeIntervalSinceNow > 0) {
        usleep(1000);
    }
}

- (NSArray<NSURLRequest *> *)closedRangeRequestsTo:(NSString *)name {
    return [[_stub requestsToPath:[@"/" stringByAppendingString:name]] filteredArrayUsingPredicate:
            [NSPredicate predicateWithBlock:^BOOL(NSURLRequest *request, NSDictionary *bindings) {
        NSString *range = [request valueForHTTPHeaderField:@"Range"];
        return range && ![range hasSuffix:@"-"];
    }]];
}

#pragma mark Placeholder and install

- (void)testAPlaceholderIsSparseDatedUnreadableAndRenamedIn {
    NSURL *url = [_album URLByAppendingPathComponent:@"a.flac"];
    [[NSData dataWithBytes:"old" length:3] writeToURL:url atomically:NO];
    ino_t before = StatOf(url).st_ino;

    XCTAssertTrue([RemotePlaceholderStore writePlaceholderAtURL:url size:5000000 modified:kStamp]);
    struct stat st = StatOf(url);
    XCTAssertEqual(st.st_size, 5000000);
    XCTAssertEqual(st.st_mtimespec.tv_sec, kStamp);
    XCTAssertEqual(st.st_mode & 0777, 0);
    XCTAssertNotEqual(st.st_ino, before, @"renamed into place, not written over");
    XCTAssertTrue(IsPlaceholder(url));
    NSArray *names = [NSFileManager.defaultManager contentsOfDirectoryAtPath:_album.path error:NULL];
    XCTAssertEqualObjects(names, @[@"a.flac"], @"no temp file left");

    NSURL *folder = [_album URLByAppendingPathComponent:@"b.flac" isDirectory:YES];
    [NSFileManager.defaultManager createDirectoryAtURL:folder withIntermediateDirectories:NO attributes:nil error:NULL];
    XCTAssertTrue([RemotePlaceholderStore writePlaceholderAtURL:folder size:10 modified:kStamp]);
    XCTAssertTrue(S_ISREG(StatOf(folder).st_mode), @"a directory in the way is replaced");
}

- (void)testAnInstalledPartTakesItsMtimeAndReplacesThePlaceholder {
    NSURL *url = [_album URLByAppendingPathComponent:@"a.flac"];
    XCTAssertTrue([RemotePlaceholderStore writePlaceholderAtURL:url size:5 modified:kStamp]);
    NSURL *part = [PlaceholderFiles remotePlaceholderPartURL:url];
    [[NSData dataWithBytes:"BYTES" length:5] writeToURL:part atomically:NO];

    NSError *error = nil;
    XCTAssertTrue([RemotePlaceholderStore installPart:part atURL:url modified:kStamp + 60 error:&error]);
    XCTAssertNil(error);
    struct stat st = StatOf(url);
    XCTAssertEqual(st.st_mode & 0777, 0644);
    XCTAssertEqual(st.st_mtimespec.tv_sec, kStamp + 60);
    XCTAssertEqualObjects([NSData dataWithContentsOfURL:url], [NSData dataWithBytes:"BYTES" length:5]);
    XCTAssertFalse([NSFileManager.defaultManager fileExistsAtPath:part.path]);

    // No mtime keeps the part's own.
    [[NSData dataWithBytes:"AGAIN" length:5] writeToURL:part atomically:NO];
    time_t written = StatOf(part).st_mtimespec.tv_sec;
    XCTAssertTrue([RemotePlaceholderStore installPart:part atURL:url modified:-1 error:NULL]);
    XCTAssertEqual(StatOf(url).st_mtimespec.tv_sec, written);

    // A part that cannot be installed is gone, with the reason.
    XCTAssertFalse([RemotePlaceholderStore installPart:part atURL:url modified:kStamp error:&error]);
    XCTAssertEqualObjects(error.domain, NSPOSIXErrorDomain);
}

#pragma mark The index

- (void)testTheIndexRoundTripsThroughItsAttributeAndIsCached {
    NSDictionary *index = @{@"url": @"https://example.test/a.flac", @"size": @5};
    [_store writeIndex:index ofDirectory:_album];

    char raw[256] = {0};
    ssize_t length = getxattr(_album.fileSystemRepresentation, kIndexAttribute.UTF8String, raw, sizeof raw - 1, 0,
                              XATTR_NOFOLLOW);
    XCTAssertGreaterThan(length, 0);
    NSDictionary *stored = [NSJSONSerialization JSONObjectWithData:[NSData dataWithBytes:raw length:(NSUInteger)length]
                                                           options:0 error:NULL];
    XCTAssertEqualObjects(stored, index);
    XCTAssertEqualObjects([[self storeWithBudget:0] indexOfDirectory:_album], index, @"read back by a new store");

    // Written behind the store's back: the cache answers until forgotten.
    NSData *changed = [NSJSONSerialization dataWithJSONObject:@{@"url": @"https://example.test/b.flac"}
                                                      options:0 error:NULL];
    setxattr(_album.fileSystemRepresentation, kIndexAttribute.UTF8String, changed.bytes, changed.length, 0,
             XATTR_NOFOLLOW);
    XCTAssertEqualObjects([_store indexOfDirectory:_album], index);
    [_store forgetCachedIndexes];
    XCTAssertEqualObjects([_store indexOfDirectory:_album][@"url"], @"https://example.test/b.flac");

    // Through the other spelling of the temp directory, one entry.
    NSString *other = [_album.path hasPrefix:@"/private/"] ? [_album.path substringFromIndex:8] : _album.path;
    XCTAssertEqualObjects([_store indexOfDirectory:[NSURL fileURLWithPath:other isDirectory:YES]][@"url"],
                          @"https://example.test/b.flac");
    XCTAssertNil([_store indexOfDirectory:_root]);
}

#pragma mark The fetch

- (void)testASecondReaderJoinsAndCanCancelWithoutCancellingTheFirst {
    _store.readsByRange = NO;
    NSURL *url = [self placeholder:@"a.mp3" bytes:PatternBytes(1024 * 1024)];
    dispatch_semaphore_t gate = [self stallStreamOf:@"a.mp3"];
    FetchExpectations first = [self startFetch:url fetched:^(BOOL ok, NSError *error) {
        XCTAssertTrue(ok);
    } cancel:nil];
    [self waitForExpectations:@[first.readable] timeout:VIBE_TEST_HANG_TIMEOUT];
    CloudFileAvailability *head = [_store availabilityForURL:url];
    __block dispatch_block_t leave;
    XCTestExpectation *installed = [self expectationWithDescription:@"cancel installed"];
    FetchExpectations second = [self startFetch:url fetched:^(BOOL ok, NSError *error) {
        XCTAssertFalse(ok);
        XCTAssertNotNil(error);
    } cancel:^(dispatch_block_t block) {
        leave = block;
        [installed fulfill];
    }];
    [self waitForExpectations:@[installed, second.readable] timeout:VIBE_TEST_HANG_TIMEOUT];
    XCTAssertEqual([_stub requestsToPath:@"/a.mp3"].count, 1u);
    XCTAssertEqual([_store availabilityForURL:url], head);
    if (leave) leave();
    [self waitForExpectations:@[second.returned] timeout:VIBE_TEST_HANG_TIMEOUT];
    dispatch_semaphore_signal(gate);
    [self waitForExpectations:@[first.returned] timeout:VIBE_TEST_HANG_TIMEOUT];
}

// Waits until `count` readers of url have joined.
- (void)waitForReaders:(NSUInteger)count of:(NSURL *)url {
    NSCondition *condition = [_store valueForKey:@"_streamsCondition"];
    __block NSUInteger readers = 0;
    [self waitUntil:^BOOL {
        [condition lock];
        id fetch = [[self->_store valueForKey:@"_fetching"] allValues].firstObject;
        readers = [[fetch valueForKey:@"readers"] unsignedIntegerValue];
        [condition unlock];
        return readers == count;
    }];
    XCTAssertEqual(readers, count);
}

// A fetch whose onReadable is `readable`. Answers its return, and hands its
// cancel to `cancel` before it can wait.
- (XCTestExpectation *)startFetch:(NSURL *)url readable:(dispatch_block_t)readable
                           cancel:(void (^)(dispatch_block_t cancel))cancel
                          fetched:(void (^)(BOOL fetched, NSError *error))fetched {
    XCTestExpectation *returned = [self expectationWithDescription:@"fetch returned"];
    TestPlaceholderStore *store = _store;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        NSError *error = nil;
        BOOL answer = [store fetchPlaceholderAtURL:url onReadable:readable onCancel:cancel error:&error];
        fetched(answer, error);
        [returned fulfill];
    });
    return returned;
}

// A file whose download stops past readable until `gate`, and whose first
// bytes reach the store only at `join`: the delivery queue is held till then.
- (NSURL *)placeholderHeldForReaders:(dispatch_semaphore_t *)join gate:(dispatch_semaphore_t *)gate {
    _store.readsByRange = NO;
    NSURL *url = [self placeholder:@"a.flac" bytes:PatternBytes(1024 * 1024)];
    *gate = [self gate];
    [_stub queueStep:[HTTPStubStep stallAfter:kStallBytes gate:*gate] forPath:@"/a.flac"];
    dispatch_semaphore_t joined = *join = [self gate];
    [_client.downloadSession.delegateQueue addOperationWithBlock:^{
        dispatch_semaphore_wait(joined, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(VIBE_TEST_GATE_TIMEOUT * NSEC_PER_SEC)));
    }];
    return url;
}

- (void)testEveryReaderIsToldOnTheDeliveryQueue {
    dispatch_semaphore_t joined, gate;
    NSURL *url = [self placeholderHeldForReaders:&joined gate:&gate];
    NSOperationQueue *delivery = _client.downloadSession.delegateQueue;
    NSMutableArray<XCTestExpectation *> *told = [NSMutableArray array], *returned = [NSMutableArray array];
    void (^join)(void) = ^{
        XCTestExpectation *readable = [self expectationWithDescription:@"readable"];
        [told addObject:readable];
        [returned addObject:[self startFetch:url readable:^{
            XCTAssertEqual(NSOperationQueue.currentQueue, delivery);
            [readable fulfill];
        } cancel:^(dispatch_block_t cancel) {} fetched:^(BOOL ok, NSError *error) {
            XCTAssertTrue(ok, @"%@", error);
        }]];
    };
    join();
    join();
    [self waitForReaders:2 of:url];
    dispatch_semaphore_signal(joined);
    [self waitForExpectations:told timeout:VIBE_TEST_HANG_TIMEOUT];
    [told removeAllObjects];
    join(); // the file is readable already
    [self waitForExpectations:told timeout:VIBE_TEST_HANG_TIMEOUT];
    dispatch_semaphore_signal(gate);
    [self waitForExpectations:returned timeout:VIBE_TEST_HANG_TIMEOUT];
    XCTAssertEqual([_stub requestsToPath:@"/a.flac"].count, 1u);
}

// Two readers wait. The first one told holds the delivery queue while the
// other cancels and returns. The other's block must then never run.
- (void)testAReaderThatLeavesWhileAnotherIsToldIsNeverTold {
    dispatch_semaphore_t joined, gate;
    NSURL *url = [self placeholderHeldForReaders:&joined gate:&gate];
    dispatch_semaphore_t hold = [self gate];
    XCTestExpectation *entered = [self expectationWithDescription:@"a reader is told"];
    NSArray<NSMutableArray *> *cancels = @[[NSMutableArray array], [NSMutableArray array]];
    __block _Atomic int told = 0, first = -1;
    __block _Atomic int succeeded = 0;
    NSMutableArray<XCTestExpectation *> *returned = [NSMutableArray array];
    for (int i = 0; i < 2; i++) {
        [returned addObject:[self startFetch:url readable:^{
            if (atomic_fetch_add(&told, 1) > 0) return;
            atomic_store(&first, i);
            [entered fulfill];
            dispatch_semaphore_wait(hold, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(VIBE_TEST_GATE_TIMEOUT * NSEC_PER_SEC)));
        } cancel:^(dispatch_block_t cancel) {
            [cancels[(NSUInteger)i] addObject:cancel];
        } fetched:^(BOOL ok, NSError *error) {
            if (ok) atomic_fetch_add(&succeeded, 1);
            else XCTAssertEqual(error.code, VibeHTTPErrorCancelled);
        }]];
    }
    [self waitForReaders:2 of:url];
    dispatch_semaphore_signal(joined);
    [self waitForExpectations:@[entered] timeout:VIBE_TEST_HANG_TIMEOUT];
    NSUInteger other = atomic_load(&first) == 0 ? 1 : 0;
    ((dispatch_block_t)cancels[other].firstObject)();
    [self waitForExpectations:@[returned[other]] timeout:VIBE_TEST_HANG_TIMEOUT];
    dispatch_semaphore_signal(hold);
    dispatch_semaphore_signal(gate);
    [self waitForExpectations:@[returned[1 - other]] timeout:VIBE_TEST_HANG_TIMEOUT];
    XCTAssertEqual(atomic_load(&told), 1, @"told after it returned");
    XCTAssertEqual(atomic_load(&succeeded), 1);
}

// A reader that cancels while its own block runs returns only after it.
- (void)testAFetchNeverReturnsWhileItsReaderIsBeingTold {
    dispatch_semaphore_t joined, gate;
    NSURL *url = [self placeholderHeldForReaders:&joined gate:&gate];
    dispatch_semaphore_t hold = [self gate];
    XCTestExpectation *entered = [self expectationWithDescription:@"told"];
    __block dispatch_block_t leave = nil;
    __block _Atomic bool ended = false;
    XCTestExpectation *stays = [self startFetch:url readable:nil cancel:^(dispatch_block_t cancel) {}
                                       fetched:^(BOOL ok, NSError *error) { XCTAssertTrue(ok, @"%@", error); }];
    [self waitForReaders:1 of:url];
    XCTestExpectation *leaves = [self startFetch:url readable:^{
        [entered fulfill];
        dispatch_semaphore_wait(hold, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(VIBE_TEST_GATE_TIMEOUT * NSEC_PER_SEC)));
        atomic_store(&ended, true);
    } cancel:^(dispatch_block_t cancel) { leave = cancel; } fetched:^(BOOL ok, NSError *error) {
        XCTAssertFalse(ok);
        XCTAssertTrue(atomic_load(&ended), @"returned while its block ran");
    }];
    [self waitForReaders:2 of:url];
    dispatch_semaphore_signal(joined);
    [self waitForExpectations:@[entered] timeout:VIBE_TEST_HANG_TIMEOUT];
    leave();
    usleep(50000); // a fetch that does not wait returns well within this
    dispatch_semaphore_signal(hold);
    dispatch_semaphore_signal(gate);
    [self waitForExpectations:@[leaves, stays] timeout:VIBE_TEST_HANG_TIMEOUT];
}

// The last reader cancels before the file is readable. It is told nothing,
// returns once, and leaves the next reader a fetch of its own.
// A reader cancels from its own onReadable, on the delivery queue: as the only
// one, and beside one that stays.
- (void)testACancelOnTheDeliveryQueueReturnsAndEndsItsFetch {
    for (NSUInteger others = 0; others < 2; others++) {
        dispatch_semaphore_t joined, gate;
        NSURL *url = [self placeholderHeldForReaders:&joined gate:&gate];
        NSMutableArray<XCTestExpectation *> *stays = [NSMutableArray array];
        if (others) {
            [stays addObject:[self startFetch:url readable:nil cancel:^(dispatch_block_t cancel) {}
                                      fetched:^(BOOL ok, NSError *error) { XCTAssertTrue(ok, @"%@", error); }]];
            [self waitForReaders:1 of:url];
        }
        XCTestExpectation *cancelled = [self expectationWithDescription:@"the cancel returned"];
        __block dispatch_block_t leave = nil;
        XCTestExpectation *left = [self startFetch:url readable:^{
            leave();
            [cancelled fulfill];
        } cancel:^(dispatch_block_t cancel) { leave = cancel; } fetched:^(BOOL ok, NSError *error) {
            XCTAssertFalse(ok);
            XCTAssertEqual(error.code, VibeHTTPErrorCancelled);
        }];
        [self waitForReaders:others + 1 of:url];
        dispatch_semaphore_signal(joined);
        // The rest of the body is still held.
        [self waitForExpectations:@[cancelled, left] timeout:VIBE_TEST_HANG_TIMEOUT];
        dispatch_semaphore_signal(gate);
        [self waitForExpectations:stays timeout:VIBE_TEST_HANG_TIMEOUT];
        XCTAssertFalse([_store isFetchingURL:url]);
        [NSFileManager.defaultManager removeItemAtURL:[PlaceholderFiles remotePlaceholderPartURL:url] error:nil];
    }
}

- (void)testTheLastReaderLeavingIsToldNothingAndReturnsOnce {
    dispatch_semaphore_t joined, gate;
    NSURL *url = [self placeholderHeldForReaders:&joined gate:&gate];
    __block dispatch_block_t leave = nil;
    __block _Atomic int told = 0;
    XCTestExpectation *left = [self startFetch:url readable:^{ atomic_fetch_add(&told, 1); }
                                       cancel:^(dispatch_block_t cancel) { leave = cancel; }
                                      fetched:^(BOOL ok, NSError *error) {
        XCTAssertFalse(ok);
        XCTAssertEqual(error.code, VibeHTTPErrorCancelled);
    }];
    [self waitForReaders:1 of:url];
    leave();
    leave();
    dispatch_semaphore_signal(joined);
    [self waitForExpectations:@[left] timeout:VIBE_TEST_HANG_TIMEOUT];
    XCTAssertFalse([_store isFetchingURL:url]);
    XCTAssertTrue([self fetch:url]);
    XCTAssertEqual(atomic_load(&told), 0);
}

static NSData *BytesStarting(const char *head, NSUInteger length) {
    NSMutableData *bytes = [PatternBytes(1024 * 1024) mutableCopy];
    [bytes replaceBytesInRange:NSMakeRange(0, length) withBytes:head];
    return bytes;
}

- (void)testAnUnknownLengthMP3DownloadsWholeUnlessTheStoreStreamsIt {
    _store.unknownSize = YES;
    _store.readsByRange = NO;
    NSData *bytes = BytesStarting("ID3", 3);
    NSURL *url = [self placeholder:@"whole.mp3" bytes:bytes];
    dispatch_semaphore_t gate = [self stallStreamOf:@"whole.mp3"];
    FetchExpectations fetch = [self startFetch:url fetched:^(BOOL ok, NSError *error) {
        XCTAssertTrue(ok);
    } cancel:nil];
    fetch.readable.inverted = YES;
    NSURL *part = [PlaceholderFiles remotePlaceholderPartURL:url];
    [self waitUntil:^BOOL{
        return [part checkResourceIsReachableAndReturnError:NULL]
                && [NSData dataWithContentsOfURL:part].length >= kStallBytes;
    }];
    XCTAssertNil([_store availabilityForURL:url]);
    dispatch_semaphore_signal(gate);
    [self waitForExpectations:@[fetch.returned] timeout:VIBE_TEST_HANG_TIMEOUT];
    [self waitForExpectations:@[fetch.readable] timeout:0.01];
    XCTAssertEqualObjects([NSData dataWithContentsOfURL:url], bytes);
}

- (void)testAnUnknownLengthMP3PublishesItsHeadAndSettlesItsSize {
    _store.unknownSize = YES;
    _store.streamsUnsizedMP3 = YES;
    _store.readsByRange = NO;
    NSData *bytes = BytesStarting("ID3", 3);
    NSURL *url = [self placeholder:@"a.mp3" bytes:bytes];
    dispatch_semaphore_t gate = [self stallStreamOf:@"a.mp3"];
    FetchExpectations fetch = [self startFetch:url fetched:^(BOOL ok, NSError *error) {
        XCTAssertTrue(ok);
    } cancel:nil];
    [self waitForExpectations:@[fetch.readable] timeout:VIBE_TEST_HANG_TIMEOUT];
    CloudFileAvailability *stream = [_store availabilityForURL:url];
    XCTAssertEqual(stream.size, UINT64_MAX);
    dispatch_semaphore_signal(gate);
    [self waitForExpectations:@[fetch.returned] timeout:VIBE_TEST_HANG_TIMEOUT];
    XCTAssertEqual(stream.size, bytes.length);
}

// Only an MP3 decodes before its end is known. Published at its head, a file
// that is something else failed to open.
- (void)testOnlyARealMP3StreamsWithoutALength {
    _store.unknownSize = YES;
    _store.streamsUnsizedMP3 = YES;
    _store.readsByRange = NO;
    NSDictionary<NSString *, NSData *> *files = @{
        @"frame.mp3": BytesStarting("\xFF\xFB\x90", 3),
        @"wav.mp3": BytesStarting("RIFF", 4),
        @"m4a.mp3": BytesStarting("\0\0\0\x20" "ftyp", 8),
        @"adts.mp3": BytesStarting("\xFF\xF1\x50", 3),
    };
    for (NSString *name in files) {
        BOOL streams = [name isEqualToString:@"frame.mp3"];
        NSURL *url = [self placeholder:name bytes:files[name]];
        dispatch_semaphore_t gate = [self stallStreamOf:name];
        __block BOOL whole = NO;
        FetchExpectations fetch = [self startFetch:url fetched:^(BOOL ok, NSError *error) {
            whole = ok;
        } cancel:nil];
        fetch.readable.inverted = !streams;
        if (streams) {
            [self waitForExpectations:@[fetch.readable] timeout:VIBE_TEST_HANG_TIMEOUT];
        } else {
            NSURL *part = [PlaceholderFiles remotePlaceholderPartURL:url];
            [self waitUntil:^BOOL{
                return [part checkResourceIsReachableAndReturnError:NULL]
                        && [NSData dataWithContentsOfURL:part].length >= kStallBytes;
            }];
        }
        XCTAssertEqual([_store availabilityForURL:url] != nil, streams, @"%@", name);
        dispatch_semaphore_signal(gate);
        [self waitForExpectations:@[fetch.returned] timeout:VIBE_TEST_HANG_TIMEOUT];
        // Inverted: it was never readable before its end.
        if (!streams) [self waitForExpectations:@[fetch.readable] timeout:0.01];
        XCTAssertTrue(whole, @"%@", name);
        XCTAssertEqualObjects([NSData dataWithContentsOfURL:url], files[name]);
    }
}

- (void)testAFetchIsReadableAtItsHeadWithItsTailWindowAndKeepsTheCacheKey {
    NSData *bytes = PatternBytes(1024 * 1024);
    NSURL *url = [self placeholder:@"a.flac" bytes:bytes];
    NSString *key = url.cacheKey;
    XCTAssertNotNil(key);
    dispatch_semaphore_t gate = [self stallStreamOf:@"a.flac"];

    __block BOOL fetched = NO;
    __block NSError *failure = nil;
    FetchExpectations fetch = [self startFetch:url fetched:^(BOOL answer, NSError *error) {
        fetched = answer;
        failure = error;
    } cancel:nil];
    [self waitForExpectations:@[fetch.readable] timeout:VIBE_TEST_HANG_TIMEOUT];

    CloudFileAvailability *stream = [_store availabilityForURL:url];
    XCTAssertNotNil(stream);
    XCTAssertEqual(stream.size, bytes.length);
    XCTAssertGreaterThanOrEqual(stream.writtenBytes, kReadableBytes);
    XCTAssertLessThanOrEqual(stream.writtenBytes, kStallBytes);
    [self waitUntil:^BOOL {
        return stream.windowLength > 0;
    }];
    XCTAssertEqual(stream.windowLength, VibeAudioFileTailWindowBytes(url.pathExtension, bytes.length),
                   @"the tail read is installed past the download's edge");
    XCTAssertEqualObjects([stream readyBytesAt:bytes.length - 128 length:128],
                          [bytes subdataWithRange:NSMakeRange(bytes.length - 128, 128)]);
    XCTAssertEqual([self closedRangeRequestsTo:@"a.flac"].count, 1u);

    dispatch_semaphore_signal(gate);
    [self waitForExpectations:@[fetch.returned] timeout:VIBE_TEST_HANG_TIMEOUT];
    XCTAssertTrue(fetched);
    XCTAssertNil(failure);
    XCTAssertNil([_store availabilityForURL:url], @"forgotten once finished");
    XCTAssertEqualObjects([NSData dataWithContentsOfURL:url], bytes);
    XCTAssertEqual(StatOf(url).st_mode & 0777, 0644);
    XCTAssertEqualObjects(url.cacheKey, key, @"the install keeps the placeholder's size and mtime");
    XCTAssertFalse([NSFileManager.defaultManager fileExistsAtPath:[PlaceholderFiles remotePlaceholderPartURL:url].path]);
}

// The tail read asks for the window TailWindowMath.h gives the format, the
// one Decode's streaming tests open on: the small window, a chunked
// container's floor, and its share of a larger file.
- (void)testTheTailReadAsksForTheWindowDecodesOpensOn {
    const uint64_t KB = 1024, MB = 1024 * KB;
    NSDictionary<NSString *, NSNumber *> *sizes = @{@"a.flac": @(1 * MB), @"b.aiff": @(3 * MB / 2),
                                                    @"c.m4a": @(24 * MB)};
    for (NSString *name in sizes) {
        uint64_t size = sizes[name].unsignedLongLongValue;
        uint64_t window = VibeAudioFileTailWindowBytes(name.pathExtension, size);
        XCTAssertGreaterThan(window, 0u, @"%@", name);
        NSURL *url = [self placeholder:name bytes:PatternBytes((NSUInteger)size)];
        dispatch_semaphore_t gate = [self stallStreamOf:name];
        FetchExpectations fetch = [self startFetch:url fetched:^(BOOL answer, NSError *error) {
            XCTAssertTrue(answer, @"%@: %@", name, error);
        } cancel:nil];
        [self waitUntil:^BOOL {
            return [self closedRangeRequestsTo:name].count > 0;
        }];
        NSString *range = [[self closedRangeRequestsTo:name].firstObject valueForHTTPHeaderField:@"Range"];
        XCTAssertEqualObjects(range, ([NSString stringWithFormat:@"bytes=%llu-%llu", size - window, size - 1]),
                              @"%@", name);
        // TRAP: released before readable, the session may hand the rest of
        // the download over in one delivery, and a file that completes first
        // never calls onReadable.
        [self waitForExpectations:@[fetch.readable] timeout:VIBE_TEST_HANG_TIMEOUT];
        dispatch_semaphore_signal(gate);
        dispatch_semaphore_signal(gate);
        [self waitForExpectations:@[fetch.returned] timeout:VIBE_TEST_HANG_TIMEOUT];
    }
}

- (void)testAFetchTheLastReaderLeavesIsCancelledAndKeepsItsPart {
    NSData *bytes = PatternBytes(1024 * 1024);
    NSURL *url = [self placeholder:@"a.flac" bytes:bytes];
    [self stallStreamOf:@"a.flac"];
    __block dispatch_block_t cancel = nil;
    dispatch_semaphore_t handed = dispatch_semaphore_create(0);
    __block BOOL fetched = YES;
    __block NSError *failure = nil;
    FetchExpectations fetch = [self startFetch:url fetched:^(BOOL answer, NSError *error) {
        fetched = answer;
        failure = error;
    } cancel:^(dispatch_block_t block) {
        cancel = block;
        dispatch_semaphore_signal(handed);
    }];
    [self waitForExpectations:@[fetch.readable] timeout:VIBE_TEST_HANG_TIMEOUT];
    XCTAssertEqual(dispatch_semaphore_wait(handed, dispatch_time(DISPATCH_TIME_NOW,
            (int64_t)(VIBE_TEST_HANG_TIMEOUT * NSEC_PER_SEC))), 0);
    [self waitUntil:^BOOL {
        return [self->_store availabilityForURL:url].writtenBytes == kStallBytes;
    }];

    // What the coordinator does when a skip leaves the stream.
    CloudFileAvailability *stream = [_store availabilityForURL:url];
    stream.onLastReaderGone = cancel;
    [stream addReader];
    [stream removeReader];
    [self waitForExpectations:@[fetch.returned] timeout:VIBE_TEST_HANG_TIMEOUT];

    XCTAssertFalse(fetched);
    XCTAssertEqualObjects(failure.domain, VibeHTTPErrorDomain);
    XCTAssertEqual(failure.code, VibeHTTPErrorCancelled);
    XCTAssertNil([_store availabilityForURL:url]);
    XCTAssertTrue(IsPlaceholder(url), @"the placeholder stands");
    NSURL *part = [PlaceholderFiles remotePlaceholderPartURL:url];
    XCTAssertEqual(StatOf(part).st_size, (off_t)kStallBytes, @"kept for the next fetch to continue");
    char version[64] = {0};
    XCTAssertGreaterThan(getxattr(part.fileSystemRepresentation, kVersionAttribute, version, sizeof version - 1, 0, 0), 0);
    XCTAssertEqualObjects(@(version), @"\"v1\"");
}

- (void)testAFileThatDoesNotReadByRangeHasNoTailReadAndNoRangedRead {
    _store.readsByRange = NO;
    NSData *bytes = PatternBytes(1024 * 1024);
    NSURL *url = [self placeholder:@"a.flac" bytes:bytes];
    NSURL *other = [self placeholder:@"b.flac" bytes:PatternBytes(4000)];

    XCTAssertTrue([self fetch:url]);
    XCTAssertEqualObjects([NSData dataWithContentsOfURL:url], bytes);
    NSArray<NSURLRequest *> *requests = [_stub requestsToPath:@"/a.flac"];
    XCTAssertEqual(requests.count, 1u);
    XCTAssertNil([requests.firstObject valueForHTTPHeaderField:@"Range"]);

    NSError *error = nil;
    XCTAssertNil([_store readPlaceholderAtURL:other offset:0 length:16 error:&error]);
    XCTAssertNotNil(error);
    XCTAssertEqual([_stub requestsToPath:@"/b.flac"].count, 0u);
}

#pragma mark Logs

// Every line the store can log about a file, with a made-up value in each
// private field.
- (void)logEveryStoreLineWith:(HTTPTransferClient *)client {
    _client = client;
    client.retryDelayScale = 0.01;
    _store = [self storeWithBudget:1024 * 1024];
    // Readable, its tail window installed, and downloaded.
    NSURL *url = [self placeholder:@"CANARYFILE.flac" bytes:PatternBytes(1024 * 1024)];
    dispatch_semaphore_t gate = [self stallStreamOf:@"CANARYFILE.flac"];
    FetchExpectations fetch = [self startFetch:url fetched:^(BOOL ok, NSError *error) { XCTAssertTrue(ok, @"%@", error); } cancel:nil];
    [self waitForExpectations:@[fetch.readable] timeout:VIBE_TEST_HANG_TIMEOUT];
    [self waitUntil:^BOOL { return [self->_store availabilityForURL:url].windowLength > 0; }];
    dispatch_semaphore_signal(gate);
    dispatch_semaphore_signal(gate);
    [self waitForExpectations:@[fetch.returned] timeout:VIBE_TEST_HANG_TIMEOUT];
    // The download and its tail read name different versions. The budget then
    // evicts the first file.
    url = [self placeholder:@"CANARYOTHER.flac" bytes:PatternBytes(1024 * 1024)];
    [_stub queueStep:[HTTPStubStep changeHeaders:@{@"ETag": @"\"CANARYFIRST\""}] forPath:@"/CANARYOTHER.flac"];
    [_stub queueStep:[HTTPStubStep changeHeaders:@{@"ETag": @"\"CANARYSECOND\""}] forPath:@"/CANARYOTHER.flac"];
    XCTAssertTrue([self fetch:url]);
    // The tail read fails.
    _store.rangedReadError = [NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorServerCertificateUntrusted
                                             userInfo:@{NSLocalizedDescriptionKey: @"CANARYERROR"}];
    XCTAssertTrue([self fetch:[self placeholder:@"CANARYFAILED.flac" bytes:PatternBytes(1024 * 1024)]]);
    [_store writeIndex:@{@"a": @1} ofDirectory:[_root URLByAppendingPathComponent:@"CANARYFOLDER"]];
    [self measuredDownloads]; // the budget's pass is over
}

- (void)testAStoreOfAPrivateClientLogsNoNameVersionOrErrorText {
    NSString *named = LoggedDuring(^{ [self logEveryStoreLineWith:self->_client]; });
    for (NSString *value in @[@"CANARYFILE.flac readable at", @"tail window for CANARYFILE.flac at", @"downloaded CANARYFILE.flac",
                              @"CANARYFILE.flac back to a placeholder", @"dropped the tail window for CANARYOTHER.flac: version ",
                              @"CANARYFIRST", @"CANARYSECOND", @"no tail window for CANARYFAILED.flac (0 bytes): CANARYERROR",
                              @"could not index CANARYFOLDER: No such file or directory"]) {
        XCTAssertTrue([named containsString:value], @"%@ is in no line of a client that logs names:\n%@", value, named);
    }
    HTTPTransferClient *client = [[PrivateTransferClient alloc] initWithConfiguration:_stub.configuration];
    NSString *quiet = LoggedDuring(^{ [self logEveryStoreLineWith:client]; });
    for (NSString *line in @[@"readable at", @"tail window for remote file at", @"downloaded remote file", @"over budget",
                             @"dropped the tail window", @"no tail window", @"could not index remote file: 2"]) {
        XCTAssertTrue([quiet containsString:line], @"%@ is still logged:\n%@", line, quiet);
    }
    for (NSString *value in @[@"CANARY", @"No such file", _stub.host, _root.lastPathComponent]) {
        XCTAssertFalse([quiet containsString:value], @"%@ is in\n%@", value, quiet);
    }
}

#pragma mark Ranged reads

- (void)testARangedReadOfAPlaceholderAsksForItsRange {
    NSData *bytes = PatternBytes(4000);
    NSURL *url = [self placeholder:@"a.flac" bytes:bytes];
    NSError *error = nil;
    XCTAssertEqualObjects([_store readPlaceholderAtURL:url offset:100 length:200 error:&error],
                          [bytes subdataWithRange:NSMakeRange(100, 200)]);
    XCTAssertNil(error);
    NSURLRequest *read = [_stub requestsToPath:@"/a.flac"].lastObject;
    XCTAssertEqualObjects([read valueForHTTPHeaderField:@"Range"], @"bytes=100-299");
    XCTAssertTrue(IsPlaceholder(url), @"a read is not a download");

    XCTAssertNil([_store readPlaceholderAtURL:[_album URLByAppendingPathComponent:@"unknown.flac"] offset:0
                                       length:16 error:&error]);
    XCTAssertNotNil(error);
}

// The part file's prefix below the bytes written, and only the rest from the
// server: a range past the head and short of the tail does not wait.
- (void)testARangedReadOfAStreamingFileTakesThePartsPrefix {
    NSData *bytes = PatternBytes(4 * 1024 * 1024);
    NSURL *url = [self placeholder:@"a.flac" bytes:bytes];
    dispatch_semaphore_t gate = [self stallStreamOf:@"a.flac"];
    FetchExpectations fetch = [self startFetch:url fetched:^(BOOL answer, NSError *error) {
    } cancel:nil];
    [self waitForExpectations:@[fetch.readable] timeout:VIBE_TEST_HANG_TIMEOUT];
    [self waitUntil:^BOOL {
        CloudFileAvailability *stream = [self->_store availabilityForURL:url];
        return stream.writtenBytes == kStallBytes && stream.windowLength > 0;
    }];

    uint64_t offset = kStallBytes - 1000, length = 800000;
    NSError *error = nil;
    XCTAssertEqualObjects([_store readPlaceholderAtURL:url offset:offset length:length error:&error],
                          [bytes subdataWithRange:NSMakeRange(offset, length)]);
    XCTAssertNil(error);
    NSURLRequest *read = [self closedRangeRequestsTo:@"a.flac"].lastObject;
    XCTAssertEqualObjects([read valueForHTTPHeaderField:@"Range"],
                          ([NSString stringWithFormat:@"bytes=%lu-%llu", (unsigned long)kStallBytes,
                            offset + length - 1]));

    // The tail comes from the window, with no request.
    NSUInteger before = [_stub requestsToPath:@"/a.flac"].count;
    XCTAssertEqualObjects([_store readPlaceholderAtURL:url offset:bytes.length - 128 length:128 error:&error],
                          [bytes subdataWithRange:NSMakeRange(bytes.length - 128, 128)]);
    XCTAssertEqual([_stub requestsToPath:@"/a.flac"].count, before);

    dispatch_semaphore_signal(gate);
    [self waitForExpectations:@[fetch.returned] timeout:VIBE_TEST_HANG_TIMEOUT];
}

#pragma mark The budget

- (void)testDownloadsPastTheBudgetGoBackToPlaceholdersOldestFirst {
    _store = [self storeWithBudget:8];
    NSURL *one = [self placeholder:@"one.flac" bytes:[NSData dataWithBytes:"11111" length:5]];
    NSURL *two = [self placeholder:@"two.flac" bytes:[NSData dataWithBytes:"22222" length:5]];
    XCTAssertTrue([self fetch:one]);
    XCTAssertEqual([self measuredDownloads], 5);
    XCTAssertTrue([self fetch:two]);
    XCTAssertEqual([self measuredDownloads], 5);

    struct stat evicted = StatOf(one);
    XCTAssertEqual(evicted.st_mode & 0777, 0);
    XCTAssertEqual(evicted.st_size, 5);
    XCTAssertEqual(evicted.st_mtimespec.tv_sec, kStamp);
    XCTAssertEqualObjects([NSData dataWithContentsOfURL:two], [NSData dataWithBytes:"22222" length:5]);
    XCTAssertEqualObjects(_store.reportedTotals, (@[@5, @5]));
}

- (void)testTheBudgetNeverEvictsTheFileItKeeps {
    NSURL *one = [self placeholder:@"one.flac" bytes:[NSData dataWithBytes:"11111" length:5]];
    NSURL *two = [self placeholder:@"two.flac" bytes:[NSData dataWithBytes:"22222" length:5]];
    XCTAssertTrue([self fetch:one]);
    XCTAssertTrue([self fetch:two]);
    XCTAssertEqual([self measuredDownloads], 10);

    // The oldest is kept, so the newer one goes, and the rest still exceed 1.
    // A store made over the same root: setting the budget would enforce it
    // with nothing kept.
    TestPlaceholderStore *store = [self storeWithBudget:1];
    __block long long total = -1;
    dispatch_sync(store.diskQueue, ^{
        total = [store enforceDownloadBudgetKeeping:one];
    });
    XCTAssertEqual(total, 5);
    XCTAssertEqualObjects([NSData dataWithContentsOfURL:one], [NSData dataWithBytes:"11111" length:5]);
    XCTAssertTrue(IsPlaceholder(two));
    XCTAssertEqual(StatOf(two).st_size, 5);
}

- (void)testBudgetKeepsARecentDownloadOfAnOlderRecording {
    _store = [self storeWithBudget:10];
    NSData *bytes = [NSData dataWithBytes:"12345" length:5];
    NSURL *one = [self placeholder:@"one.flac" bytes:bytes];
    NSURL *two = [self placeholder:@"two.flac" bytes:bytes];
    NSURL *three = [self placeholder:@"three.flac" bytes:bytes];
    XCTAssertTrue([RemotePlaceholderStore writePlaceholderAtURL:two size:5 modified:kStamp - 86400]);
    XCTAssertTrue([self fetch:one]);
    XCTAssertTrue([self fetch:two]);
    // A metadata change after installation must not make the first download newer.
    XCTAssertEqual(chmod(one.fileSystemRepresentation, 0600), 0);
    XCTAssertTrue([self fetch:three]);
    XCTAssertEqual([self measuredDownloads], 10);
    XCTAssertTrue(IsPlaceholder(one));
    XCTAssertFalse(IsPlaceholder(two));
    XCTAssertEqual(StatOf(two).st_mtimespec.tv_sec, kStamp - 86400);
}

- (void)testASmallerBudgetAppliesAtOnceAndReportsTheTotal {
    NSURL *one = [self placeholder:@"one.flac" bytes:[NSData dataWithBytes:"111" length:3]];
    NSURL *two = [self placeholder:@"two.flac" bytes:[NSData dataWithBytes:"222" length:3]];
    XCTAssertTrue([self fetch:one]);
    XCTAssertTrue([self fetch:two]);
    XCTAssertEqual([self measuredDownloads], 6);

    _store.downloadBudget = 4;
    XCTAssertEqual(_store.downloadBudget, 4);
    XCTAssertEqual([self measuredDownloads], 3);
    XCTAssertTrue(IsPlaceholder(one), @"the oldest went back");
    XCTAssertEqualObjects(_store.reportedTotals.lastObject, @3);
}

- (void)testAStampedDownloadIsEvictedLast {
    NSData *bytes = [NSData dataWithBytes:"12345" length:5];
    NSURL *one = [self placeholder:@"one.flac" bytes:bytes];
    NSURL *two = [self placeholder:@"two.flac" bytes:bytes];
    XCTAssertTrue([self fetch:one]);
    XCTAssertTrue([self fetch:two]);
    // The pass after the second fetch protects that file. Let it end first.
    XCTAssertEqual([self measuredDownloads], 10);
    [RemotePlaceholderStore stampDownloadAtURL:one usedAt:NSDate.date.timeIntervalSince1970 + 60];
    _store.downloadBudget = 5;
    XCTAssertEqual([self measuredDownloads], 5);
    XCTAssertFalse(IsPlaceholder(one));
    XCTAssertTrue(IsPlaceholder(two));
}

- (void)testLegacyDownloadWithoutAnEntryStampUsesItsLocalChangeDate {
    NSData *bytes = [NSData dataWithBytes:"12345" length:5];
    NSURL *legacy = [self placeholder:@"legacy.flac" bytes:bytes];
    NSURL *recent = [self placeholder:@"recent.flac" bytes:bytes];
    XCTAssertTrue([RemotePlaceholderStore writePlaceholderAtURL:recent size:5 modified:kStamp - 86400]);
    XCTAssertTrue([self fetch:legacy]);
    XCTAssertEqual(removexattr(legacy.fileSystemRepresentation, "com.commonwealthrecordings.Vibe.cacheEntryTime", 0), 0);
    XCTAssertTrue([self fetch:recent]);
    _store.downloadBudget = 5;
    XCTAssertEqual([self measuredDownloads], 5);
    XCTAssertTrue(IsPlaceholder(legacy));
    XCTAssertFalse(IsPlaceholder(recent));
}

- (void)testRemovingDownloadsLeavesPlaceholdersAndWhatTheSubclassKeeps {
    NSURL *one = [self placeholder:@"one.flac" bytes:[NSData dataWithBytes:"11111" length:5]];
    XCTAssertTrue([self fetch:one]);
    NSURL *sheet = [_album URLByAppendingPathComponent:@"one.cue"];
    [[NSData dataWithBytes:"FILE" length:4] writeToURL:sheet atomically:NO];

    XCTestExpectation *removed = [self expectationWithDescription:@"remove"];
    [_store removeDownloadsWithCompletion:^{
        [removed fulfill];
    }];
    [self waitForExpectations:@[removed] timeout:VIBE_TEST_HANG_TIMEOUT];
    XCTAssertEqual([self measuredDownloads], 0);
    XCTAssertTrue(IsPlaceholder(one));
    XCTAssertEqual(StatOf(one).st_size, 5);
    XCTAssertEqual(StatOf(one).st_mtimespec.tv_sec, kStamp);
    XCTAssertEqualObjects([NSData dataWithContentsOfURL:sheet], [NSData dataWithBytes:"FILE" length:4]);
    XCTAssertEqualObjects(_store.reportedTotals.lastObject, @0);
}

#pragma mark The backend

- (void)testInstallingTheBackendRoutesTheRootToTheStore {
    NSData *bytes = PatternBytes(1024 * 1024);
    NSURL *url = [self placeholder:@"a.flac" bytes:bytes];
    XCTAssertFalse([PlaceholderFiles isDatalessFile:url], @"no root yet");
    XCTAssertNil([CloudFileMaterializer remoteReadForURL:url]);
    [_store installAsRemoteBackend];
    XCTAssertTrue([PlaceholderFiles isDatalessFile:url]);

    NSError *error = nil;
    XCTAssertEqualObjects([CloudFileMaterializer remoteReadForURL:url](url, 16, 32, &error),
                          [bytes subdataWithRange:NSMakeRange(16, 32)]);
    XCTAssertNil(error);
    XCTAssertEqualObjects([[_stub requestsToPath:@"/a.flac"].lastObject valueForHTTPHeaderField:@"Range"],
                          @"bytes=16-47");

    dispatch_semaphore_t gate = [self stallStreamOf:@"a.flac"];
    CloudFileMaterializer *materializer = [CloudFileMaterializer new];
    CloudFileMaterializationToken *token = [materializer prepareMaterialization];
    XCTestExpectation *readable = [self expectationWithDescription:@"readable"];
    XCTestExpectation *returned = [self expectationWithDescription:@"materialized"];
    __block BOOL materialized = NO;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        materialized = [materializer materializeURL:url token:token onReadable:^{
            [readable fulfill];
        } error:NULL];
        [returned fulfill];
    });
    [self waitForExpectations:@[readable] timeout:VIBE_TEST_HANG_TIMEOUT];
    XCTAssertNotNil([_store availabilityForURL:url]);
    XCTAssertEqual([CloudFileMaterializer availabilityForURL:url], [_store availabilityForURL:url]);

    dispatch_semaphore_signal(gate);
    [self waitForExpectations:@[returned] timeout:VIBE_TEST_HANG_TIMEOUT];
    XCTAssertTrue(materialized);
    XCTAssertNil([CloudFileMaterializer availabilityForURL:url]);
    XCTAssertEqualObjects([NSData dataWithContentsOfURL:url], bytes);
}

// Application Support that failed to resolve leaves a store with no root. It
// installs nothing, and the backend already there stays.
- (void)testAStoreWithNoRootLeavesTheOtherBackendsInstalled {
    NSURL *url = [self placeholder:@"a.flac" bytes:PatternBytes(4096)];
    [_store installAsRemoteBackend];
    TestPlaceholderStore *rootless = [[TestPlaceholderStore alloc] initWithClient:_client rootURL:NoRoot()
                                                                    indexAttribute:kIndexAttribute
                                                                    downloadBudget:1LL << 40];
    [rootless installAsRemoteBackend];
    XCTAssertTrue([PlaceholderFiles isDatalessFile:url]);
    XCTAssertNotNil([CloudFileMaterializer remoteReadForURL:url]);
}

@end
