//
//  AudioBeatGridTests.mm
//  vibe-libs
//

#import <XCTest/XCTest.h>
#import "AudioBeatGrid.h"

static AudioBeatGridAnchor *VibeTestAnchor(double time, NSInteger beat, NSInteger barBeat = 0,
                                           NSInteger beatsPerBar = 4) {
    return [[AudioBeatGridAnchor alloc] initWithTime:time beat:beat barBeat:barBeat beatsPerBar:beatsPerBar];
}

@interface AudioBeatGridTests : XCTestCase
@end

@implementation AudioBeatGridTests

// A steady grid is one anchor and a tempo, and stays exact to its last beat.
- (void)testOneAnchorFollowsTheTempoBothWays {
    AudioBeatGrid *grid = [[AudioBeatGrid alloc] initWithAnchors:@[VibeTestAnchor(0.5, 0)]
                                                      finalTempo:120
                                                      confidence:1
                                                   barConfidence:0.25];
    XCTAssertEqual([grid timeOfBeat:0], 0.5);
    XCTAssertEqual([grid timeOfBeat:1000], 500.5);
    XCTAssertEqual([grid timeOfBeat:-1], 0.0);
    XCTAssertEqual([grid beatAtTime:1.75], 2.5);
    XCTAssertEqual([grid beatAtTime:0.0], -1.0);
}

// Between anchors the beats are even. After the last they follow finalTempo,
// and before the first they follow the first stretch.
- (void)testAnchorsChangeTheTempo {
    AudioBeatGrid *grid = [[AudioBeatGrid alloc] initWithAnchors:@[VibeTestAnchor(1.0, 0), VibeTestAnchor(5.0, 8)]
                                                      finalTempo:60
                                                      confidence:1
                                                   barConfidence:1];
    XCTAssertEqual([grid timeOfBeat:4], 3.0);
    XCTAssertEqual([grid timeOfBeat:8], 5.0);
    XCTAssertEqual([grid timeOfBeat:10], 7.0);
    XCTAssertEqual([grid timeOfBeat:-2], 0.0);
    XCTAssertEqual([grid beatAtTime:3.25], 4.5);
    XCTAssertEqual([grid beatAtTime:6.5], 9.5);
    for (NSInteger beat = -2; beat < 12; beat++) {
        XCTAssertEqualWithAccuracy([grid beatAtTime:[grid timeOfBeat:beat]], (double)beat, 1e-12);
    }
}

// The bar counts from the anchor before a beat, so a meter can change at one.
- (void)testBarsCountFromEachAnchor {
    AudioBeatGrid *grid = [[AudioBeatGrid alloc] initWithAnchors:@[
        VibeTestAnchor(0.0, 0, 1, 4), VibeTestAnchor(4.0, 7, 0, 3)
    ]
                                                      finalTempo:120
                                                      confidence:1
                                                   barConfidence:1];
    NSArray<NSNumber *> *expected = @[@0, @1, @2, @3, @0, @1, @2, @3, @0, @1, @2, @0, @1, @2];
    for (NSInteger beat = -1; beat < 13; beat++) {
        XCTAssertEqual([grid barBeatOfBeat:beat], expected[beat + 1].integerValue, @"beat %ld", (long)beat);
    }
}

- (void)testPropertyListRoundTrips {
    AudioBeatGrid *grid = [[AudioBeatGrid alloc] initWithAnchors:@[
        VibeTestAnchor(0.0123456789, 0, 2), VibeTestAnchor(30.5, 64, 2, 3)
    ]
                                                      finalTempo:127.99987
                                                      confidence:0.8
                                                   barConfidence:0.25];
    NSDictionary *plist = grid.propertyList;
    XCTAssertTrue([NSPropertyListSerialization propertyList:plist isValidForFormat:NSPropertyListBinaryFormat_v1_0]);
    NSData *data = [NSPropertyListSerialization dataWithPropertyList:plist
                                                              format:NSPropertyListBinaryFormat_v1_0
                                                             options:0
                                                               error:nil];
    id read = [NSPropertyListSerialization propertyListWithData:data options:0 format:nil error:nil];
    XCTAssertEqualObjects([[AudioBeatGrid alloc] initWithPropertyList:read], grid);
}

- (void)testALaterVersionOrAMalformedListIsRefused {
    AudioBeatGrid *grid = [[AudioBeatGrid alloc] initWithAnchors:@[VibeTestAnchor(0.5, 0)]
                                                      finalTempo:120
                                                      confidence:1
                                                   barConfidence:1];
    NSMutableDictionary *later = [grid.propertyList mutableCopy];
    later[@"version"] = @2;
    XCTAssertNil([[AudioBeatGrid alloc] initWithPropertyList:later]);
    NSMutableDictionary *noAnchors = [grid.propertyList mutableCopy];
    noAnchors[@"anchors"] = @[];
    XCTAssertNil([[AudioBeatGrid alloc] initWithPropertyList:noAnchors]);
    NSMutableDictionary *wrongType = [grid.propertyList mutableCopy];
    wrongType[@"anchors"] = @[@"beat"];
    XCTAssertNil([[AudioBeatGrid alloc] initWithPropertyList:wrongType]);
    XCTAssertNil([[AudioBeatGrid alloc] initWithPropertyList:@[]]);
    NSMutableDictionary *fractionalVersion = [grid.propertyList mutableCopy];
    fractionalVersion[@"version"] = @1.5;
    XCTAssertNil([[AudioBeatGrid alloc] initWithPropertyList:fractionalVersion]);
}

// A beat number must be a whole number a double holds exactly, so two
// anchors' beats can be subtracted.
- (void)testAFractionalOrHugeBeatIsRefused {
    AudioBeatGrid *grid = [[AudioBeatGrid alloc] initWithAnchors:@[VibeTestAnchor(0.5, 0)]
                                                      finalTempo:120
                                                      confidence:1
                                                   barConfidence:1];
    for (NSNumber *beat in @[@2.7, @1e300, @(NAN)]) {
        NSMutableDictionary *plist = [grid.propertyList mutableCopy];
        NSMutableDictionary *anchor = [plist[@"anchors"][0] mutableCopy];
        anchor[@"beat"] = beat;
        plist[@"anchors"] = @[anchor];
        XCTAssertNil([[AudioBeatGrid alloc] initWithPropertyList:plist], @"%@", beat);
    }
}

- (void)testAnchorsOutOfOrderOrOutOfRangeAreRefused {
    AudioBeatGrid * (^grid)(NSArray *, double, double) = ^AudioBeatGrid *(NSArray *anchors, double tempo,
                                                                         double confidence) {
        return [[AudioBeatGrid alloc] initWithAnchors:anchors
                                           finalTempo:tempo
                                           confidence:confidence
                                        barConfidence:1];
    };
    XCTAssertNil(grid(@[], 120, 1));
    XCTAssertNil(grid((@[VibeTestAnchor(1, 4), VibeTestAnchor(2, 4)]), 120, 1));
    XCTAssertNil(grid((@[VibeTestAnchor(2, 0), VibeTestAnchor(1, 4)]), 120, 1));
    XCTAssertNil(grid(@[VibeTestAnchor(0, 0)], 0, 1));
    XCTAssertNil(grid(@[VibeTestAnchor(0, 0)], 120, 1.5));
    XCTAssertNotNil(grid(@[VibeTestAnchor(0, 0)], 120, 1));
    XCTAssertNil([[AudioBeatGridAnchor alloc] initWithTime:0 beat:0 barBeat:4 beatsPerBar:4]);
    XCTAssertNil([[AudioBeatGridAnchor alloc] initWithTime:NAN beat:0 barBeat:0 beatsPerBar:4]);
    XCTAssertNil([[AudioBeatGridAnchor alloc] initWithTime:0 beat:0 barBeat:0 beatsPerBar:0]);
}

@end
