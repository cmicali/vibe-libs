//
// The SQLite store: writes, replacements, removals, moves, trims by use, the
// age limit from the last use, a reopening, a database that will not open, a
// crash between a file's write and its row, formats, and shared items.
//

#import <XCTest/XCTest.h>

#import "VibeCacheStore.h"
#import "VibeCacheStore+Testing.h"

#import <sqlite3.h>

@interface VibeCacheStoreTests : XCTestCase
@property (nonatomic, copy) NSString *directory;
@property (nonatomic, strong, nullable) VibeCacheStore *store;
@end

static NSData *VibeTestData(NSUInteger length, uint8_t seed) {
    NSMutableData *data = [NSMutableData dataWithLength:length];
    uint8_t *bytes = data.mutableBytes;
    for (NSUInteger i = 0; i < length; i++) {
        bytes[i] = (uint8_t)(seed + i);
    }
    return data;
}

static NSString *VibeTestKey(NSUInteger i) {
    return [NSString stringWithFormat:@"k%lu", (unsigned long)i];
}

@implementation VibeCacheStoreTests

- (void)setUp {
    [super setUp];
    self.directory = [NSTemporaryDirectory() stringByAppendingPathComponent:
        [@"VibeCacheStoreTests-" stringByAppendingString:NSUUID.UUID.UUIDString]];
    self.store = [self openStore];
    XCTAssertNotNil(self.store);
}

- (void)tearDown {
    [self.store close];
    self.store = nil;
    [NSFileManager.defaultManager removeItemAtPath:self.directory error:NULL];
    [super tearDown];
}

- (nullable VibeCacheStore *)openStore {
    return [[VibeCacheStore alloc] initWithDirectory:self.directory];
}

- (void)reopen {
    [self.store close];
    self.store = [self openStore];
    XCTAssertNotNil(self.store);
}

- (void)waitForQueue {
    XCTestExpectation *done = [self expectationWithDescription:@"queue"];
    [self.store performAfterQueuedWork:^{
        [done fulfill];
    }];
    [self waitForExpectations:@[done] timeout:VIBE_TEST_HANG_TIMEOUT];
}

// Waits on the queue until the condition holds, since a trim runs in steps
// that each queue the next.
- (BOOL)waitForQueueUntil:(BOOL (^)(void))condition {
    for (int i = 0; i < 100 && !condition(); i++) {
        [self waitForQueue];
    }
    return condition();
}

- (void)maintain {
    XCTestExpectation *done = [self expectationWithDescription:@"maintenance"];
    [self.store performMaintenanceWithCompletion:^{
        [done fulfill];
    }];
    [self waitForExpectations:@[done] timeout:VIBE_TEST_HANG_TIMEOUT];
}

- (NSString *)filesPath {
    return [self.directory stringByAppendingPathComponent:@"Files"];
}

- (NSArray<NSString *> *)fileNames {
    return [NSFileManager.defaultManager contentsOfDirectoryAtPath:self.filesPath error:NULL] ?: @[];
}

- (void)checkWriterState {
    sqlite3 *db = NULL;
    NSString *path = [self.directory stringByAppendingPathComponent:@"Cache.sqlite"];
    XCTAssertEqual(sqlite3_open_v2(path.fileSystemRepresentation, &db, SQLITE_OPEN_READONLY, NULL), SQLITE_OK);
    const char *check =
        "SELECT NOT EXISTS (SELECT 1 FROM sqlite_schema WHERE type='trigger') "
        "AND entries=(SELECT count(*) FROM entries) AND shared=(SELECT count(*) FROM shared) "
        "AND bytes=coalesce((SELECT sum(size) FROM entries),0)+coalesce((SELECT sum(size) FROM shared),0) "
        "AND NOT EXISTS (SELECT 1 FROM part_bytes p WHERE bytes<>coalesce("
        "    (SELECT sum(size) FROM shared s WHERE s.part=p.part),0)) "
        "AND NOT EXISTS (SELECT part FROM shared EXCEPT SELECT part FROM part_bytes) "
        "AND NOT EXISTS (SELECT 1 FROM pending) FROM totals WHERE id=0";
    sqlite3_stmt *stmt = NULL;
    XCTAssertEqual(sqlite3_prepare_v2(db, check, -1, &stmt, NULL), SQLITE_OK);
    XCTAssertEqual(sqlite3_step(stmt), SQLITE_ROW);
    XCTAssertEqual(sqlite3_column_int(stmt, 0), 1);
    sqlite3_finalize(stmt);
    sqlite3_close(db);
}

- (void)testCountsAndPartBudgetsFollowReplacementsMovesAndSweeps {
    NSData *large = VibeTestData(200 * 1024, 1);
    NSData *small = VibeTestData(11, 2);
    [self.store setData:small forKey:@"a" format:1 sharedName:@"art"];
    [self.store setSharedData:large forName:@"art" part:@"large" format:1];
    [self.store setSharedData:small forName:@"art" part:@"small" format:1];
    [self checkWriterState];
    [self.store setSharedData:small forName:@"art" part:@"large" format:1];
    [self.store setData:large forKey:@"b" format:1 sharedName:nil];
    [self checkWriterState];
    XCTAssertTrue([self.store moveEntryFromKey:@"b" toKey:@"a"]);
    XCTAssertEqual(self.store.usage.sharedItems, 0u);
    [self checkWriterState];
    [self.store removeEntryForKey:@"a"];
    [self.store setSharedData:small forName:@"unknown" part:@"small" format:1];
    [self maintain];
    [self reopen];
    [self checkWriterState];
    XCTAssertEqual(self.store.usage.bytes, 0u);
    XCTAssertEqual(self.fileNames.count, 0u);
}

- (void)testInflatedTotalsCannotKeepAnEmptyCacheTrimming {
    for (int i = 0; i < 40; i++) {
        [self.store setData:VibeTestData(1024, 1) forKey:@(i).stringValue format:1 sharedName:nil];
    }
    [self waitForQueue];
    sqlite3 *db = NULL;
    NSString *path = [self.directory stringByAppendingPathComponent:@"Cache.sqlite"];
    XCTAssertEqual(sqlite3_open(path.fileSystemRepresentation, &db), SQLITE_OK);
    XCTAssertEqual(sqlite3_exec(db, "UPDATE totals SET bytes = bytes + 1000000000", NULL, NULL, NULL), SQLITE_OK);
    sqlite3_close(db);
    self.store.byteLimit = 1024 * 1024;
    XCTAssertTrue([self waitForQueueUntil:^BOOL { return self.store.usage.bytes == 0; }]);
    [self checkWriterState];
    [self.store setData:VibeTestData(42, 1) forKey:@"after" format:1 sharedName:nil];
    XCTAssertEqual(self.store.usage.bytes, 42u);
}

- (void)testMissingPartAccountingRebuildsInsteadOfRepeatingTheTrim {
    NSData *large = VibeTestData(200 * 1024, 1);
    [self.store setData:large forKey:@"a" format:1 sharedName:@"art"];
    [self.store setSharedData:large forName:@"art" part:@"preview" format:1];
    sqlite3 *db = NULL;
    NSString *path = [self.directory stringByAppendingPathComponent:@"Cache.sqlite"];
    XCTAssertEqual(sqlite3_open(path.fileSystemRepresentation, &db), SQLITE_OK);
    XCTAssertEqual(sqlite3_exec(db, "DELETE FROM part_bytes", NULL, NULL, NULL), SQLITE_OK);
    sqlite3_close(db);
    self.store.byteLimit = 1024;
    XCTAssertTrue([self waitForQueueUntil:^BOOL { return self.store.usage.bytes == 0; }]);
    [self checkWriterState];
    XCTAssertEqual(self.fileNames.count, 0u);
    [self.store setData:VibeTestData(12, 1) forKey:@"new" format:1 sharedName:nil];
    XCTAssertEqual(self.store.usage.bytes, 12u);
}

- (void)testFreshSchemaDiscardsFilesLeftByInterruptedRebuild {
    [self.store setData:VibeTestData(200 * 1024, 1) forKey:@"a" format:1 sharedName:nil];
    [self.store close];
    XCTAssertEqual(self.fileNames.count, 1u);
    NSString *database = [self.directory stringByAppendingPathComponent:@"Cache.sqlite"];
    for (NSString *suffix in @[@"", @"-wal", @"-shm"]) {
        [NSFileManager.defaultManager removeItemAtPath:[database stringByAppendingString:suffix] error:NULL];
    }
    self.store = [self openStore];
    XCTAssertNotNil(self.store);
    XCTAssertEqual(self.fileNames.count, 0u);
    [self checkWriterState];
}

- (void)testReplacingBothFilesWithInlineValuesKeepsOnlyTheNewBytes {
    NSData *large = VibeTestData(200 * 1024, 1);
    NSData *small = VibeTestData(21, 2);
    [self.store setData:large forKey:@"entry" format:1 sharedName:@"image"];
    [self.store setSharedData:large forName:@"image" part:@"a" format:1];
    [self waitForQueue];
    XCTAssertEqual(self.fileNames.count, 2u);
    [self.store setData:small forKey:@"entry" format:1 sharedName:@"image"];
    [self.store setSharedData:small forName:@"image" part:@"a" format:1];
    [self reopen];
    XCTAssertEqual(self.store.usage.bytes, 42u);
    XCTAssertEqual(self.fileNames.count, 0u);
    XCTAssertEqualObjects([self.store hitForKey:@"entry" format:1].data, small);
    XCTAssertEqualObjects([self.store sharedHitForName:@"image" part:@"a" format:1].data, small);
    [self checkWriterState];
}

- (void)testFailedUnlinkRetriesAfterReopen {
    [self.store setData:VibeTestData(200 * 1024, 1) forKey:@"a" format:1 sharedName:nil];
    NSString *name = self.fileNames.firstObject;
    XCTAssertNotNil(name);
    if (!name) return;
    NSString *path = [self.filesPath stringByAppendingPathComponent:name];
    NSFileManager *fm = NSFileManager.defaultManager;
    XCTAssertTrue([fm removeItemAtPath:path error:NULL]);
    XCTAssertTrue([fm createDirectoryAtPath:path withIntermediateDirectories:NO attributes:nil error:NULL]);
    [self.store removeEntryForKey:@"a"];
    NSData *large = VibeTestData(200 * 1024, 2);
    for (int i = 0; i < 100; i++) {
        [self.store setData:large forKey:@"b" format:1 sharedName:nil];
        [self.store removeEntryForKey:@"b"];
    }
    [self waitForQueue];
    sqlite3 *db = NULL;
    NSString *database = [self.directory stringByAppendingPathComponent:@"Cache.sqlite"];
    XCTAssertEqual(sqlite3_open_v2(database.fileSystemRepresentation, &db, SQLITE_OPEN_READONLY, NULL), SQLITE_OK);
    sqlite3_stmt *list = NULL;
    XCTAssertEqual(sqlite3_prepare_v2(db, "SELECT count(*), sum(doomed) FROM pending", -1, &list, NULL), SQLITE_OK);
    XCTAssertEqual(sqlite3_step(list), SQLITE_ROW);
    XCTAssertEqual(sqlite3_column_int(list, 0), 1);
    XCTAssertEqual(sqlite3_column_int(list, 1), 0);
    sqlite3_finalize(list);
    sqlite3_close(db);
    XCTAssertTrue([fm removeItemAtPath:path error:NULL]);
    XCTAssertTrue([fm createFileAtPath:path contents:nil attributes:nil]);
    [self reopen];
    XCTAssertFalse([fm fileExistsAtPath:path]);
    [self checkWriterState];
}

- (void)testRemovalBurstBoundsTheJournalWithoutAnotherPut {
    NSData *small = VibeTestData(128, 1);
    NSMutableArray<NSString *> *keys = [NSMutableArray array];
    for (NSUInteger i = 0; i < 5000; i++) {
        NSString *key = @(i).stringValue;
        [keys addObject:key];
        [self.store setData:small forKey:key format:1 sharedName:nil];
    }
    [self waitForQueue];
    XCTAssertEqual(self.store.usage.entries, keys.count);
    NSString *wal = [self.directory stringByAppendingPathComponent:@"Cache.sqlite-wal"];
    unsigned long long largest = 0;
    for (NSString *key in keys) {
        [self.store removeEntryForKey:key];
        NSDictionary *attributes = [NSFileManager.defaultManager attributesOfItemAtPath:wal error:NULL];
        largest = MAX(largest, attributes.fileSize);
    }
    XCTAssertGreaterThan(largest, 0u);
    XCTAssertLessThan(largest, 8ull * 1024 * 1024);
    XCTAssertEqual(self.store.usage.entries, 0u);
    [self checkWriterState];
}

- (void)testPreviousSchemaRebuildsOnce {
    NSData *large = VibeTestData(200 * 1024, 1);
    [self.store setData:large forKey:@"a" format:1 sharedName:nil];
    [self.store close];
    sqlite3 *db = NULL;
    NSString *path = [self.directory stringByAppendingPathComponent:@"Cache.sqlite"];
    XCTAssertEqual(sqlite3_open(path.fileSystemRepresentation, &db), SQLITE_OK);
    XCTAssertEqual(sqlite3_exec(db, "PRAGMA user_version = 2", NULL, NULL, NULL), SQLITE_OK);
    sqlite3_close(db);
    self.store = [self openStore];
    XCTAssertEqual(self.store.usage.entries, 0u);
    [self checkWriterState];
    [self.store setData:large forKey:@"b" format:1 sharedName:nil];
    [self reopen];
    XCTAssertEqualObjects([self.store hitForKey:@"b" format:1].data, large);
    [self checkWriterState];
}

// MARK: Writes and reads

- (void)testWritesReadBackInARowAndInAFile {
    NSData *small = VibeTestData(900, 1);
    NSData *large = VibeTestData(200 * 1024, 2);
    [self.store setData:small forKey:@"small" format:3 sharedName:nil];
    [self.store setData:large forKey:@"large" format:3 sharedName:@"picture"];

    VibeCacheHit *hit = [self.store hitForKey:@"small" format:3];
    XCTAssertEqualObjects(hit.data, small);
    XCTAssertEqual(hit.format, 3);
    XCTAssertFalse(hit.older);
    XCTAssertNil(hit.sharedName);
    hit = [self.store hitForKey:@"large" format:3];
    XCTAssertEqualObjects(hit.data, large);
    XCTAssertEqualObjects(hit.sharedName, @"picture");
    XCTAssertNil([self.store hitForKey:@"missing" format:3]);
    XCTAssertTrue([self.store hasEntryForKey:@"large"]);
    XCTAssertFalse([self.store hasEntryForKey:@"missing"]);

    XCTAssertEqual(self.fileNames.count, 1u);
    VibeCacheUsage usage = self.store.usage;
    XCTAssertEqual(usage.entries, 2u);
    XCTAssertEqual(usage.bytes, small.length + large.length);
}

- (void)testAnEmptyBlobReadsBack {
    [self.store setData:[NSData data] forKey:@"empty" format:1 sharedName:nil];
    VibeCacheHit *hit = [self.store hitForKey:@"empty" format:1];
    XCTAssertNotNil(hit);
    XCTAssertEqual(hit.data.length, 0u);
}

- (void)testAReplacementRemovesTheOldFileAndCountsTheNewSize {
    [self.store setData:VibeTestData(100 * 1024, 1) forKey:@"k" format:1 sharedName:nil];
    NSArray *first = self.fileNames;
    XCTAssertEqual(first.count, 1u);

    NSData *second = VibeTestData(120 * 1024, 2);
    [self.store setData:second forKey:@"k" format:1 sharedName:nil];
    NSArray *now = self.fileNames;
    XCTAssertEqual(now.count, 1u);
    XCTAssertNotEqualObjects(now, first);
    XCTAssertEqualObjects([self.store hitForKey:@"k" format:1].data, second);

    NSData *inlined = VibeTestData(500, 3);
    [self.store setData:inlined forKey:@"k" format:1 sharedName:nil];
    XCTAssertEqual(self.fileNames.count, 0u);
    XCTAssertEqualObjects([self.store hitForKey:@"k" format:1].data, inlined);
    XCTAssertEqual(self.store.usage.entries, 1u);
    XCTAssertEqual(self.store.usage.bytes, 500u);
}

- (void)testARemovalTakesTheRowAndItsFile {
    [self.store setData:VibeTestData(100 * 1024, 1) forKey:@"large" format:1 sharedName:nil];
    [self.store setData:VibeTestData(10, 1) forKey:@"small" format:1 sharedName:nil];
    [self.store removeEntryForKey:@"large"];
    [self.store removeEntryForKey:@"missing"];
    XCTAssertNil([self.store hitForKey:@"large" format:1]);
    XCTAssertEqual(self.fileNames.count, 0u);
    XCTAssertEqual(self.store.usage.entries, 1u);
    XCTAssertEqual(self.store.usage.bytes, 10u);
}

- (void)testAMoveCarriesTheEntryAndReplacesOneThere {
    NSData *moved = VibeTestData(100 * 1024, 1);
    [self.store setData:moved forKey:@"old" format:1 sharedName:@"a"];
    [self.store setData:VibeTestData(90 * 1024, 2) forKey:@"new" format:1 sharedName:@"b"];
    [self.store setSharedData:VibeTestData(10, 1) forName:@"b" part:@"thumb" format:1];

    XCTAssertTrue([self.store moveEntryFromKey:@"old" toKey:@"new"]);
    XCTAssertNil([self.store hitForKey:@"old" format:1]);
    VibeCacheHit *hit = [self.store hitForKey:@"new" format:1];
    XCTAssertEqualObjects(hit.data, moved);
    XCTAssertEqualObjects(hit.sharedName, @"a");
    // The replaced entry's file goes, and the shared item only it named.
    XCTAssertEqual(self.fileNames.count, 1u);
    XCTAssertFalse([self.store hasSharedItemForName:@"b" part:@"thumb"]);
    XCTAssertEqual(self.store.usage.entries, 1u);
    XCTAssertEqual(self.store.usage.bytes, moved.length);

    XCTAssertFalse([self.store moveEntryFromKey:@"missing" toKey:@"other"]);
    XCTAssertTrue([self.store hasEntryForKey:@"new"]);
}

- (void)testRemovingEverythingEmptiesTheStore {
    for (NSUInteger i = 0; i < 20; i++) {
        [self.store setData:VibeTestData(i % 2 ? 100 * 1024 : 100, (uint8_t)i)
                     forKey:VibeTestKey(i) format:1 sharedName:@"p"];
    }
    [self.store setSharedData:VibeTestData(10, 1) forName:@"p" part:@"thumb" format:1];
    XCTestExpectation *done = [self expectationWithDescription:@"removed"];
    [self.store removeAllWithCompletion:^{
        [done fulfill];
    }];
    [self waitForExpectations:@[done] timeout:VIBE_TEST_HANG_TIMEOUT];
    VibeCacheUsage usage = self.store.usage;
    XCTAssertEqual(usage.entries, 0u);
    XCTAssertEqual(usage.sharedItems, 0u);
    XCTAssertEqual(usage.bytes, 0u);
    XCTAssertEqual(self.fileNames.count, 0u);
    XCTAssertNil([self.store hitForKey:@"k0" format:1]);

    [self.store setData:VibeTestData(10, 1) forKey:@"after" format:1 sharedName:nil];
    XCTAssertNotNil([self.store hitForKey:@"after" format:1]);
}

- (void)testTheUsageCompletionRunsOnMain {
    [self.store setData:VibeTestData(10, 1) forKey:@"k" format:1 sharedName:nil];
    XCTestExpectation *done = [self expectationWithDescription:@"usage"];
    [self.store usageWithCompletion:^(VibeCacheUsage usage) {
        XCTAssertTrue(NSThread.isMainThread);
        XCTAssertEqual(usage.entries, 1u);
        XCTAssertEqual(usage.bytes, 10u);
        [done fulfill];
    }];
    [self waitForExpectations:@[done] timeout:VIBE_TEST_HANG_TIMEOUT];
}

// MARK: Limits

- (void)testATrimTakesTheLeastRecentlyUsedFirst {
    self.store.byteLimit = 10000;
    for (NSUInteger i = 0; i < 10; i++) {
        [self.store setData:VibeTestData(1000, (uint8_t)i)
                     forKey:VibeTestKey(i) format:1 sharedName:nil];
    }
    [self waitForQueue];
    XCTAssertEqual(self.store.usage.entries, 10u);

    [self.store setDayOffsetForTesting:1];
    for (NSUInteger i = 0; i < 5; i++) {
        XCTAssertNotNil([self.store hitForKey:VibeTestKey(i) format:1]);
    }
    [self.store recordUsesNowForTesting];
    [self.store setData:VibeTestData(1000, 10) forKey:@"k10" format:1 sharedName:nil];
    [self waitForQueue];

    // 11,000 bytes over a limit of 10,000 cut to 9,000: the two oldest unread.
    XCTAssertEqual(self.store.usage.bytes, 9000u);
    XCTAssertFalse([self.store hasEntryForKey:@"k5"]);
    XCTAssertFalse([self.store hasEntryForKey:@"k6"]);
    for (NSString *key in @[@"k0", @"k1", @"k2", @"k3", @"k4", @"k7", @"k8", @"k9", @"k10"]) {
        XCTAssertTrue([self.store hasEntryForKey:key], @"%@", key);
    }
}

- (void)testATrimTakesSharedItemsByUseToo {
    self.store.byteLimit = 10000;
    [self.store setSharedData:VibeTestData(4000, 1) forName:@"old" part:@"thumb" format:1];
    [self.store setData:VibeTestData(100, 1) forKey:@"names-old" format:1 sharedName:@"old"];
    [self.store setDayOffsetForTesting:1];
    XCTAssertNotNil([self.store hitForKey:@"names-old" format:1]);
    [self.store recordUsesNowForTesting];
    [self.store setSharedData:VibeTestData(4000, 2) forName:@"new" part:@"thumb" format:1];
    [self.store setData:VibeTestData(100, 2) forKey:@"names-new" format:1 sharedName:@"new"];
    [self.store setData:VibeTestData(4000, 3) forKey:@"big" format:1 sharedName:nil];
    [self waitForQueue];

    // The oldest is the shared item, and the entry that names it then reads
    // as naming one that is not cached.
    XCTAssertFalse([self.store hasSharedItemForName:@"old" part:@"thumb"]);
    XCTAssertEqualObjects([self.store hitForKey:@"names-old" format:1].sharedName, @"old");
    XCTAssertTrue([self.store hasSharedItemForName:@"new" part:@"thumb"]);
    XCTAssertLessThanOrEqual(self.store.usage.bytes, 9000u);
}

// A part with a limit of its own: art over it loses its least recently used
// parts and never an entry, and its bytes never count against the store's
// limit.
- (void)testAPartWithItsOwnLimitNeverPushesOutAnEntry {
    self.store.byteLimit = 3000;
    [self.store setByteLimit:250 * 1024 ofSharedPart:@"display"];
    for (int i = 0; i < 10; i++) {
        NSString *name = [NSString stringWithFormat:@"picture-%d", i];
        [self.store setData:VibeTestData(200, i) forKey:[NSString stringWithFormat:@"entry-%d", i] format:1
                 sharedName:name];
        [self.store setSharedData:VibeTestData(100 * 1024, i) forName:name part:@"display" format:1];
        [self.store setSharedData:VibeTestData(50, i) forName:name part:@"thumb" format:1];
    }
    XCTAssertTrue([self waitForQueueUntil:^BOOL {
        return ![self.store hasSharedItemForName:@"picture-7" part:@"display"];
    }]);
    for (int i = 0; i < 10; i++) {
        NSString *key = [NSString stringWithFormat:@"entry-%d", i];
        NSString *name = [NSString stringWithFormat:@"picture-%d", i];
        XCTAssertTrue([self.store hasEntryForKey:key], @"%@", key);
        XCTAssertTrue([self.store hasSharedItemForName:name part:@"thumb"], @"%@", name);
        if (i < 8) {
            XCTAssertFalse([self.store hasSharedItemForName:name part:@"display"], @"the oldest art goes first, %@", name);
        }
    }
    XCTAssertTrue([self.store hasSharedItemForName:@"picture-9" part:@"display"]);
    // The art's bytes count against its own limit alone: every entry stays,
    // though the store holds far more than its limit of 3,000 bytes.
    XCTAssertGreaterThan(self.store.usage.bytes, 200u * 1024);
    XCTAssertEqual(self.store.usage.entries, 10u);
}

// An entry's row id is its key's hash, so a key reads back after a move and
// a reopening, and two keys stay apart.
- (void)testKeysReadBackByTheirHash {
    [self.store setData:VibeTestData(10, 1) forKey:@"a" format:1 sharedName:nil];
    [self.store setData:VibeTestData(10, 2) forKey:@"b" format:1 sharedName:nil];
    XCTAssertTrue([self.store moveEntryFromKey:@"a" toKey:@"c"]);
    [self reopen];
    XCTAssertNil([self.store hitForKey:@"a" format:1]);
    XCTAssertEqualObjects([self.store hitForKey:@"c" format:1].data, VibeTestData(10, 1));
    XCTAssertEqualObjects([self.store hitForKey:@"b" format:1].data, VibeTestData(10, 2));
    XCTAssertEqual(self.store.usage.entries, 2u);
}

- (void)testTheAgeCountsFromTheLastUse {
    [self.store setData:VibeTestData(10, 1) forKey:@"read" format:1 sharedName:nil];
    [self.store setData:VibeTestData(10, 2) forKey:@"unread" format:1 sharedName:nil];
    [self.store setData:VibeTestData(100 * 1024, 3) forKey:@"unread-file" format:1 sharedName:nil];

    [self.store setDayOffsetForTesting:100];
    XCTAssertNotNil([self.store hitForKey:@"read" format:1]);
    [self.store recordUsesNowForTesting];
    [self maintain];
    XCTAssertTrue([self.store hasEntryForKey:@"unread"]);

    [self.store setDayOffsetForTesting:200];
    [self maintain];
    XCTAssertTrue([self.store hasEntryForKey:@"read"]);
    XCTAssertFalse([self.store hasEntryForKey:@"unread"]);
    XCTAssertFalse([self.store hasEntryForKey:@"unread-file"]);
    XCTAssertEqual(self.fileNames.count, 0u);
    XCTAssertEqual(self.store.usage.entries, 1u);
}

- (void)testAnAgeLimitOfZeroKeepsEverything {
    self.store.ageLimit = 0;
    [self.store setData:VibeTestData(10, 1) forKey:@"k" format:1 sharedName:nil];
    [self.store setDayOffsetForTesting:10000];
    [self maintain];
    XCTAssertTrue([self.store hasEntryForKey:@"k"]);
}

- (void)testTheDefaultsAreTodaysTerms {
    XCTAssertEqual(self.store.byteLimit, 1024ULL * 1024 * 1024);
    XCTAssertEqual(self.store.ageLimit, 180.0 * 86400);
}

// MARK: Opening

- (void)testAReopeningKeepsEverything {
    NSData *large = VibeTestData(100 * 1024, 1);
    [self.store setData:VibeTestData(10, 1) forKey:@"small" format:2 sharedName:@"p"];
    [self.store setData:large forKey:@"large" format:2 sharedName:nil];
    [self.store setSharedData:VibeTestData(20, 1) forName:@"p" part:@"thumb" format:2];
    VibeCacheUsage before = self.store.usage;
    [self reopen];
    VibeCacheUsage after = self.store.usage;
    XCTAssertEqual(after.entries, before.entries);
    XCTAssertEqual(after.sharedItems, before.sharedItems);
    XCTAssertEqual(after.bytes, before.bytes);
    XCTAssertEqualObjects([self.store hitForKey:@"large" format:2].data, large);
    XCTAssertNotNil([self.store sharedHitForName:@"p" part:@"thumb" format:2]);
}

- (void)testOneOpenAtATime {
    XCTAssertNil([self openStore]);
    [self.store close];
    VibeCacheStore *second = [self openStore];
    XCTAssertNotNil(second);
    [second close];
}

- (void)testAClosedStoreIsEmptyAndIgnoresWrites {
    [self.store setData:VibeTestData(10, 1) forKey:@"k" format:1 sharedName:nil];
    [self.store close];
    XCTAssertNil([self.store hitForKey:@"k" format:1]);
    [self.store setData:VibeTestData(10, 1) forKey:@"other" format:1 sharedName:nil];
    XCTAssertEqual(self.store.usage.entries, 0u);
}

- (void)testADatabaseThatWillNotOpenIsMadeAgain {
    [self.store setData:VibeTestData(100 * 1024, 1) forKey:@"large" format:1 sharedName:nil];
    [self.store close];
    NSString *database = [self.directory stringByAppendingPathComponent:@"Cache.sqlite"];
    for (NSString *suffix in @[@"-wal", @"-shm"]) {
        [NSFileManager.defaultManager removeItemAtPath:[database stringByAppendingString:suffix] error:NULL];
    }
    XCTAssertTrue([VibeTestData(8192, 7) writeToFile:database atomically:NO]);

    self.store = [self openStore];
    XCTAssertNotNil(self.store);
    XCTAssertEqual(self.store.usage.entries, 0u);
    XCTAssertEqual(self.fileNames.count, 0u);
    [self.store setData:VibeTestData(10, 1) forKey:@"k" format:1 sharedName:nil];
    XCTAssertNotNil([self.store hitForKey:@"k" format:1]);
}

// A crash after a file's write and before its row leaves the file listed as
// pending, with no row. The open removes it.
- (void)testACrashBetweenAFileAndItsRowLeavesNoEntryAndNoFile {
    [self.store setData:VibeTestData(10, 1) forKey:@"other" format:1 sharedName:nil];
    [self.store close];
    XCTAssertTrue([VibeTestData(100 * 1024, 1) writeToFile:[self.filesPath stringByAppendingPathComponent:@"0123456789abcdef"]
                                               atomically:NO]);
    sqlite3 *db = NULL;
    NSString *database = [self.directory stringByAppendingPathComponent:@"Cache.sqlite"];
    XCTAssertEqual(sqlite3_open(database.fileSystemRepresentation, &db), SQLITE_OK);
    XCTAssertEqual(sqlite3_exec(db, "INSERT INTO pending VALUES ('0123456789abcdef', 0)", NULL, NULL, NULL), SQLITE_OK);
    sqlite3_close(db);
    XCTAssertEqual(self.fileNames.count, 1u);

    self.store = [self openStore];
    XCTAssertNotNil(self.store);
    XCTAssertEqual(self.fileNames.count, 0u);
    XCTAssertEqual(self.store.usage.entries, 1u);
    XCTAssertTrue([self.store hasEntryForKey:@"other"]);
}

- (void)testAFileOfTheWrongSizeIsAMissAndGoes {
    [self.store setData:VibeTestData(100 * 1024, 1) forKey:@"k" format:1 sharedName:nil];
    NSString *file = [self.filesPath stringByAppendingPathComponent:self.fileNames.firstObject];
    NSFileHandle *handle = [NSFileHandle fileHandleForWritingAtPath:file];
    [handle truncateAtOffset:10 error:NULL];
    [handle closeFile];

    XCTAssertNil([self.store hitForKey:@"k" format:1]);
    [self waitForQueue];
    XCTAssertFalse([self.store hasEntryForKey:@"k"]);
    XCTAssertEqual(self.fileNames.count, 0u);
}

- (void)testAReadNeverWaitsForTheWriter {
    [self.store setData:VibeTestData(10, 1) forKey:@"k" format:1 sharedName:nil];
    dispatch_semaphore_t hold = dispatch_semaphore_create(0);
    [self.store performAfterQueuedWork:^{
        dispatch_semaphore_wait(hold, dispatch_time(DISPATCH_TIME_NOW, VIBE_TEST_HANG_TIMEOUT * NSEC_PER_SEC));
    }];
    XCTAssertNotNil([self.store hitForKey:@"k" format:1]);
    XCTAssertEqual(self.store.usage.entries, 1u);
    dispatch_semaphore_signal(hold);
}

// MARK: Formats

- (void)testAnOlderRowIsAMissForACurrentRead {
    [self.store setData:VibeTestData(10, 1) forKey:@"k" format:3 sharedName:nil];
    XCTAssertNil([self.store hitForKey:@"k" format:4]);
    XCTAssertTrue([self.store hasEntryForKey:@"k"]);
}

- (void)testAnOlderRowAnswersAReadThatAcceptsIt {
    NSData *data = VibeTestData(10, 1);
    [self.store setData:data forKey:@"k" format:3 sharedName:@"p"];
    VibeCacheHit *hit = [self.store hitForKey:@"k" acceptingFormatsUpTo:4];
    XCTAssertEqualObjects(hit.data, data);
    XCTAssertEqual(hit.format, 3);
    XCTAssertTrue(hit.older);
    XCTAssertEqualObjects(hit.sharedName, @"p");

    hit = [self.store hitForKey:@"k" acceptingFormatsUpTo:3];
    XCTAssertFalse(hit.older);
}

- (void)testANewerRowIsAMissForEveryRead {
    [self.store setData:VibeTestData(10, 1) forKey:@"k" format:5 sharedName:nil];
    [self.store setSharedData:VibeTestData(10, 1) forName:@"p" part:@"thumb" format:5];
    XCTAssertNil([self.store hitForKey:@"k" format:4]);
    XCTAssertNil([self.store hitForKey:@"k" acceptingFormatsUpTo:4]);
    XCTAssertNil([self.store sharedHitForName:@"p" part:@"thumb" acceptingFormatsUpTo:4]);
}

- (void)testARewriteInTheCurrentFormatReplacesAnOlderRow {
    [self.store setData:VibeTestData(10, 1) forKey:@"k" format:3 sharedName:nil];
    NSData *current = VibeTestData(12, 2);
    [self.store setData:current forKey:@"k" format:4 sharedName:nil];
    VibeCacheHit *hit = [self.store hitForKey:@"k" format:4];
    XCTAssertEqualObjects(hit.data, current);
    XCTAssertEqual(self.store.usage.entries, 1u);
}

- (void)testAnOlderSharedItemIsMarked {
    [self.store setSharedData:VibeTestData(10, 1) forName:@"p" part:@"thumb" format:1];
    XCTAssertNil([self.store sharedHitForName:@"p" part:@"thumb" format:2]);
    VibeCacheHit *hit = [self.store sharedHitForName:@"p" part:@"thumb" acceptingFormatsUpTo:2];
    XCTAssertTrue(hit.older);
    XCTAssertNil(hit.sharedName);
}

// MARK: Shared items

// One part goes, with its file, as a trim may take it. The other part and
// the entry that names the item stay.
- (void)testAPartOfASharedItemIsRemovedAlone {
    [self.store setSharedData:VibeTestData(9000, 1) forName:@"sha" part:@"thumb" format:1];
    [self.store setSharedData:VibeTestData(114 * 1024, 2) forName:@"sha" part:@"display" format:1];
    [self.store setData:VibeTestData(900, 1) forKey:@"a" format:1 sharedName:@"sha"];
    [self.store removeSharedItemForName:@"sha" part:@"display"];
    XCTAssertNil([self.store sharedHitForName:@"sha" part:@"display" format:1]);
    XCTAssertEqual(self.fileNames.count, 0u);
    XCTAssertNotNil([self.store sharedHitForName:@"sha" part:@"thumb" format:1]);
    XCTAssertEqualObjects([self.store hitForKey:@"a" format:1].sharedName, @"sha");
    VibeCacheUsage usage = self.store.usage;
    XCTAssertEqual(usage.entries, 1u);
    XCTAssertEqual(usage.sharedItems, 1u);
    XCTAssertEqual(usage.bytes, 9900u);
}

- (void)testTwoEntriesShareOneItem {
    NSData *thumb = VibeTestData(9000, 1);
    NSData *rendition = VibeTestData(114 * 1024, 2);
    [self.store setSharedData:thumb forName:@"sha" part:@"thumb" format:1];
    [self.store setSharedData:rendition forName:@"sha" part:@"display" format:1];
    [self.store setData:VibeTestData(900, 1) forKey:@"a" format:1 sharedName:@"sha"];
    [self.store setData:VibeTestData(900, 2) forKey:@"b" format:1 sharedName:@"sha"];

    VibeCacheUsage usage = self.store.usage;
    XCTAssertEqual(usage.entries, 2u);
    XCTAssertEqual(usage.sharedItems, 2u);
    XCTAssertEqual(self.fileNames.count, 1u);
    XCTAssertEqualObjects([self.store sharedHitForName:@"sha" part:@"thumb" format:1].data, thumb);
    XCTAssertEqualObjects([self.store sharedHitForName:@"sha" part:@"display" format:1].data, rendition);

    [self.store removeEntryForKey:@"a"];
    XCTAssertTrue([self.store hasSharedItemForName:@"sha" part:@"display"]);
    [self.store removeEntryForKey:@"b"];
    XCTAssertFalse([self.store hasSharedItemForName:@"sha" part:@"thumb"]);
    XCTAssertFalse([self.store hasSharedItemForName:@"sha" part:@"display"]);
    XCTAssertEqual(self.fileNames.count, 0u);
    XCTAssertEqual(self.store.usage.bytes, 0u);
}

- (void)testARewriteNamingAnotherItemLetsTheOldOneGo {
    [self.store setSharedData:VibeTestData(10, 1) forName:@"old" part:@"thumb" format:1];
    [self.store setData:VibeTestData(10, 1) forKey:@"k" format:1 sharedName:@"old"];
    [self.store setData:VibeTestData(10, 1) forKey:@"k" format:1 sharedName:@"new"];
    XCTAssertFalse([self.store hasSharedItemForName:@"old" part:@"thumb"]);
}

- (void)testARewriteMatchesSharedNamesByTheirStoredBytes {
    NSString *first = @"\u00E9";
    NSString *second = @"e\u0301";
    NSData *data = VibeTestData(10, 1);
    [self.store setSharedData:data forName:first part:@"thumb" format:1];
    [self.store setSharedData:data forName:second part:@"thumb" format:1];
    [self.store setData:data forKey:@"a" format:1 sharedName:first];
    [self.store setData:data forKey:@"b" format:1 sharedName:first];
    [self.store setData:data forKey:@"a" format:1 sharedName:second];
    XCTAssertTrue([self.store hasSharedItemForName:first part:@"thumb"]);
    [self.store setData:data forKey:@"b" format:1 sharedName:second];
    XCTAssertFalse([self.store hasSharedItemForName:first part:@"thumb"]);
    XCTAssertTrue([self.store hasSharedItemForName:second part:@"thumb"]);
    XCTAssertEqual(self.store.usage.sharedItems, 1u);
}

- (void)testAnImportKeepsExistingEntriesAndParts {
    NSData *existing = VibeTestData(10, 1);
    NSData *incoming = VibeTestData(20, 2);
    [self.store setSharedData:existing forName:@"p" part:@"thumb" format:1];
    [self.store setData:existing forKey:@"a" format:1 sharedName:@"p"
     missingSharedParts:@{@"thumb": incoming, @"display": incoming} partFormat:1];
    XCTAssertEqualObjects([self.store sharedHitForName:@"p" part:@"thumb" format:1].data, existing);
    XCTAssertEqualObjects([self.store sharedHitForName:@"p" part:@"display" format:1].data, incoming);
    NSString *path = [self.directory stringByAppendingPathComponent:@"incoming"];
    XCTAssertTrue([incoming writeToFile:path atomically:YES]);
    XCTAssertFalse([self.store adoptFileAtPath:path forKey:@"a" format:1 lastUse:nil]);
    XCTAssertEqualObjects([self.store hitForKey:@"a" format:1].data, existing);
    XCTAssertTrue([self.store adoptFileAtPath:path forKey:@"b" format:1 lastUse:nil]);
    XCTAssertEqualObjects([self.store hitForKey:@"b" format:1].data, incoming);
    [self checkWriterState];
}

- (void)testAMoveKeepsTheItem {
    [self.store setSharedData:VibeTestData(10, 1) forName:@"p" part:@"thumb" format:1];
    [self.store setData:VibeTestData(10, 1) forKey:@"old" format:1 sharedName:@"p"];
    XCTAssertTrue([self.store moveEntryFromKey:@"old" toKey:@"new"]);
    XCTAssertTrue([self.store hasSharedItemForName:@"p" part:@"thumb"]);
}

- (void)testTheDailySweepTakesItemsNoEntryNames {
    [self.store setSharedData:VibeTestData(10, 1) forName:@"named" part:@"thumb" format:1];
    [self.store setData:VibeTestData(10, 1) forKey:@"k" format:1 sharedName:@"named"];
    [self.store setSharedData:VibeTestData(10, 1) forName:@"orphan" part:@"thumb" format:1];
    [self.store setSharedData:VibeTestData(100 * 1024, 1) forName:@"orphan" part:@"display" format:1];
    [self maintain];
    XCTAssertTrue([self.store hasSharedItemForName:@"named" part:@"thumb"]);
    XCTAssertFalse([self.store hasSharedItemForName:@"orphan" part:@"thumb"]);
    XCTAssertFalse([self.store hasSharedItemForName:@"orphan" part:@"display"]);
    XCTAssertEqual(self.fileNames.count, 0u);
}

// MARK: Marks (CH34)

// A store that held nothing at the mark holds nothing from before it.
- (void)testAnEmptyStoreHoldsNothingFromBeforeAMark {
    XCTAssertFalse([self.store mayHoldEntriesFromBeforeMark:@"change"]);
    [self.store setData:VibeTestData(10, 1) forKey:@"k" format:1 sharedName:nil];
    XCTAssertFalse([self.store mayHoldEntriesFromBeforeMark:@"change"], @"the mark keeps its first answer");
}

// A store that held entries at the mark may hold them until the age limit
// has passed since, and the mark outlives a reopening.
- (void)testEntriesFromBeforeAMarkLastTheAgeLimit {
    [self.store setData:VibeTestData(10, 1) forKey:@"k" format:1 sharedName:nil];
    self.store.ageLimit = 10 * 86400;
    XCTAssertTrue([self.store mayHoldEntriesFromBeforeMark:@"change"]);
    [self.store setDayOffsetForTesting:10];
    XCTAssertTrue([self.store mayHoldEntriesFromBeforeMark:@"change"]);
    [self reopen];
    self.store.ageLimit = 10 * 86400;
    [self.store setDayOffsetForTesting:11];
    XCTAssertFalse([self.store mayHoldEntriesFromBeforeMark:@"change"]);
    self.store.ageLimit = 0;
    XCTAssertTrue([self.store mayHoldEntriesFromBeforeMark:@"change"], @"with no age limit, nothing ages out");
}

// A renewal, as after an import under the old keys, starts the days again.
- (void)testARenewedMarkStartsAgain {
    self.store.ageLimit = 10 * 86400;
    XCTAssertFalse([self.store mayHoldEntriesFromBeforeMark:@"change"]);
    [self.store setDayOffsetForTesting:30];
    [self.store renewMark:@"change"];
    XCTAssertTrue([self.store mayHoldEntriesFromBeforeMark:@"change"]);
    [self.store setDayOffsetForTesting:41];
    XCTAssertFalse([self.store mayHoldEntriesFromBeforeMark:@"change"]);
}

@end
