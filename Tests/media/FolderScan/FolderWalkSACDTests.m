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

@end
