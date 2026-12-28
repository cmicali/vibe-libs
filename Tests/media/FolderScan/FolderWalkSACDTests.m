//
//  FolderWalkSACDTests.m
//  vibe-libs
//
//  An SACD image opens as its tracks, and any other .iso is left out.
//

#import <XCTest/XCTest.h>

#import "DSTFixtures.h"
#import "FolderWalkInternal.h"
#import "VibePlaylistEntry.h"
#import "VibePlaylistFile.h"

#import <objc/runtime.h>

#include <sys/stat.h>

@interface FolderWalkSACDTests : XCTestCase
@end

@implementation FolderWalkSACDTests

- (void)testAnImageIsItsTracksAndAnotherDiscIsNothing {
    NSURL *folder = [NSURL fileURLWithPath:[NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString] isDirectory:YES];
    [NSFileManager.defaultManager createDirectoryAtURL:folder withIntermediateDirectories:YES attributes:nil error:NULL];
    NSMutableData *dsd = [NSMutableData dataWithLength:30 * 4704 * 2];
    memset(dsd.mutableBytes, 0x69, dsd.length);
    NSURL *disc = [folder URLByAppendingPathComponent:@"disc.iso"];
    [VibeSACDImage(dsd, 2, NO, @[@0, @10, @25], @[@"One", @"Café", @"Three"], 150, NO) writeToURL:disc atomically:NO];
    [[NSMutableData dataWithLength:2000000] writeToURL:[folder URLByAppendingPathComponent:@"installer.iso"] atomically:NO];

    for (NSArray<VibePlaylistEntry *> *entries in @[[FolderWalk entriesForFile:disc],
                                                    [FolderWalk entriesInDirectory:folder sortedBy:VibeFolderOpenSortName],
                                                    [FolderWalk expandDirectory:folder sortedBy:VibeFolderOpenSortName]]) {
        XCTAssertEqualObjects([entries valueForKey:@"cueTitle"], (@[@"One", @"Café", @"Three"]));
        XCTAssertEqualObjects([entries valueForKey:@"cuePerformer"], (@[@"Track Artist", @"Track Artist", @"Track Artist"]));
        XCTAssertEqualObjects([entries valueForKey:@"cueStart"], (@[@0, @10, @25]));
        XCTAssertEqualObjects([entries valueForKey:@"cueEnd"], (@[@10, @25, @30]));
        XCTAssertEqualObjects([entries valueForKey:@"cueTrackNumber"], (@[@1, @2, @3]));
    }
    [NSFileManager.defaultManager removeItemAtURL:folder error:NULL];
}

- (NSArray<VibePlaylistEntry *> *)scan:(NSURL *)folder policy:(VibeFolderScanReadPolicy)policy {
    NSMutableArray<VibePlaylistEntry *> *entries = [NSMutableArray array];
    XCTestExpectation *done = [self expectationWithDescription:@"scanned"];
    [FolderWalk scanRoots:@[folder] readPolicy:policy progress:[NSProgress progressWithTotalUnitCount:-1]
                    batch:^(NSArray<VibePlaylistEntry *> *batch) { [entries addObjectsFromArray:batch]; }
               completion:^(NSArray<NSNumber *> *verdicts, NSArray<NSArray<NSError *> *> *failures) { [done fulfill]; }];
    [self waitForExpectations:@[done] timeout:VIBE_TEST_HANG_TIMEOUT];
    return entries;
}

// Under None no image is opened, so an .iso is an entry whatever it holds. A
// pipe is never waited on, and is no entry, under either policy.
- (void)testAScanThatReadsNothingOpensNoImageAndNoScanWaitsOnAPipe {
    NSURL *folder = [NSURL fileURLWithPath:[NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString] isDirectory:YES];
    [NSFileManager.defaultManager createDirectoryAtURL:folder withIntermediateDirectories:YES attributes:nil error:NULL];
    [[NSMutableData dataWithLength:2000000] writeToURL:[folder URLByAppendingPathComponent:@"installer.iso"] atomically:NO];
    XCTAssertEqual(mkfifo([folder URLByAppendingPathComponent:@"pipe.iso"].fileSystemRepresentation, 0600), 0);
    XCTAssertFalse([VibePlaylistFile isSACDImageAtURL:[folder URLByAppendingPathComponent:@"pipe.iso"]]);

    __block _Atomic int opened = 0;
    Method probe = class_getClassMethod(VibePlaylistFile.class, @selector(isSACDImageAtURL:));
    IMP original = method_getImplementation(probe);
    IMP counting = imp_implementationWithBlock(^BOOL(Class self_, NSURL *url) {
        opened++;
        return ((BOOL (*)(Class, SEL, NSURL *))original)(self_, @selector(isSACDImageAtURL:), url);
    });
    method_setImplementation(probe, counting);
    NSArray<VibePlaylistEntry *> *unread = [self scan:folder policy:VibeFolderScanReadPolicyNone];
    const int openedByNone = opened;
    NSArray<VibePlaylistEntry *> *read = [self scan:folder policy:VibeFolderScanReadPolicyLocal];
    method_setImplementation(probe, original);
    imp_removeBlock(counting);

    XCTAssertEqual(openedByNone, 0);
    XCTAssertEqualObjects([unread valueForKeyPath:@"url.lastPathComponent"], @[@"installer.iso"]);
    XCTAssertGreaterThan((int)opened, 0);
    XCTAssertEqual(read.count, 0u);
    [NSFileManager.defaultManager removeItemAtURL:folder error:NULL];
}

// Text is in the character set the disc names.
- (void)testATitleIsReadInTheDiscsCharacterSet {
    NSURL *disc = [NSURL fileURLWithPath:[NSTemporaryDirectory() stringByAppendingPathComponent:[NSUUID.UUID.UUIDString stringByAppendingString:@".iso"]]];
    NSData *dsd = [NSMutableData dataWithLength:4704 * 2];
    NSArray<NSArray *> *cases = @[@[@0, @(kCFStringEncodingISOLatin1), @"Café"], @[@3, @(kCFStringEncodingShiftJIS), @"交響曲第９番"],
                                  @[@4, @(kCFStringEncodingEUC_KR), @"베토벤"], @[@5, @(kCFStringEncodingEUC_CN), @"中国爱乐乐团"],
                                  @[@6, @(kCFStringEncodingBig5), @"臺北市"]];
    for (NSArray *one in cases) {
        NSData *bytes = [one[2] dataUsingEncoding:CFStringConvertEncodingToNSStringEncoding([one[1] unsignedIntValue])];
        NSString *title = [[NSString alloc] initWithData:bytes encoding:NSISOLatin1StringEncoding]; // the fixture writes it back as it was
        NSMutableData *image = [VibeSACDImage(dsd, 2, NO, @[@0], @[title], 0, 0) mutableCopy];
        VibePutBE(image, 540 * 2048 + 90, [one[0] unsignedIntValue], 1);
        [image writeToURL:disc atomically:NO];
        XCTAssertEqualObjects([FolderWalk entriesForFile:disc].firstObject.cueTitle, one[2]);
    }
    [NSFileManager.defaultManager removeItemAtURL:disc error:NULL];
}

@end
