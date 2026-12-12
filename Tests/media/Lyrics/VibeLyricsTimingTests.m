//
//  VibeLyricsTimingTests.m
//
//  The rules of when each line and word lights, through the model a view
//  asks, with a case for each end rule and each whole-line fallback.
//

#import <XCTest/XCTest.h>

#import "VibeLyrics.h"
#import "VibeLyricsReader.h"
#import "VibeLyricsTimingRules.h"

static VibeLyrics *Read(NSString *text) {
    return [VibeLyricsReader lyricsFromData:[text dataUsingEncoding:NSUTF8StringEncoding]];
}

@interface VibeLyricsTimingTests : XCTestCase
@end

@implementation VibeLyricsTimingTests

#pragma mark - Lines

- (void)testTheLitLineIsTheLastToStartAtOrBeforeTheTime {
    VibeLyrics *lyrics = Read(@"[00:01]a\n[00:05]b\n[00:05]c\n[00:09]d\n");
    XCTAssertEqual([lyrics lineIndexAtTime:0.5], NSNotFound);
    XCTAssertEqual([lyrics lineIndexAtTime:1], 0u);
    XCTAssertEqual([lyrics lineIndexAtTime:4.99], 0u);
    XCTAssertEqual([lyrics lineIndexAtTime:5], 2u);
    XCTAssertEqual([lyrics lineIndexAtTime:100], 3u);
    XCTAssertEqual([lyrics lineIndexAtTime:NAN], NSNotFound);
}

- (void)testALineEndsAtTheNextStrictlyLaterLine {
    VibeLyrics *lyrics = Read(@"[00:01]a\n[00:01]b\n[00:05]\n[00:09]d\n");
    XCTAssertEqual([lyrics endOfLineAtIndex:0 duration:0], 5);
    XCTAssertEqual([lyrics endOfLineAtIndex:1 duration:0], 5);
    XCTAssertEqual([lyrics endOfLineAtIndex:2 duration:0], 9, @"a gap ends at the next line");
    XCTAssertEqual([lyrics endOfLineAtIndex:3 duration:200], 200, @"the last line ends with the song");
    XCTAssertTrue(isnan([lyrics endOfLineAtIndex:3 duration:0]), @"or has no known end");
    XCTAssertTrue(isnan([lyrics endOfLineAtIndex:3 duration:NAN]));
}

- (void)testALineEndSkipsManyEqualStarts {
    enum { count = 10002 };
    static double starts[count];
    for (NSUInteger index = 0; index < count; index++) {
        starts[index] = index == 0 ? 1 : index == count - 1 ? 9 : 5;
    }
    XCTAssertEqual(VibeLyricsLineEnd(starts, count, 0, 0), 5);
    XCTAssertEqual(VibeLyricsLineEnd(starts, count, 1, 0), 9);
    XCTAssertEqual(VibeLyricsLineEnd(starts, count, 5000, 0), 9);
    XCTAssertEqual(VibeLyricsLineEnd(starts, count, count - 2, 0), 9);
    XCTAssertTrue(isnan(VibeLyricsLineEnd(starts, count, count - 1, 0)));
    XCTAssertEqual(VibeLyricsLineEnd(starts, count, count - 1, 20), 20);
}

- (void)testTheRulesOverNoLines {
    XCTAssertEqual(VibeLyricsLineIndexAtTime(NULL, 0, 1), NSNotFound);
}

#pragma mark - Word ends

- (void)testAWordEndsWhenTheNextStarts {
    VibeLyrics *lyrics = Read(@"[00:10]<00:10.00>one <00:10.40>two <00:11.00>three<00:12.00>\n");
    XCTAssertEqualWithAccuracy([lyrics endOfWord:0 inLineAtIndex:0 duration:0], 10.4, 1e-9);
    XCTAssertEqualWithAccuracy([lyrics endOfWord:1 inLineAtIndex:0 duration:0], 11, 1e-9);
}

- (void)testTheLastWordEndsAtItsClosingTime {
    VibeLyrics *lyrics = Read(@"[00:10]<00:10.00>one <00:10.40>two<00:11.00>\n[00:20]next\n");
    XCTAssertEqualWithAccuracy([lyrics endOfWord:1 inLineAtIndex:0 duration:0], 11, 1e-9);
}

- (void)testWithNoClosingTimeTheLastWordEndsAtTheNextStrictlyLaterLine {
    VibeLyrics *lyrics = Read(@"[00:10]<00:10.00>one <00:10.40>two\n[00:10]duet\n[00:14]next\n");
    XCTAssertEqualWithAccuracy([lyrics endOfWord:1 inLineAtIndex:0 duration:0], 14, 1e-9);
}

- (void)testThatLaterLineMayBeATimedBlankLine {
    VibeLyrics *lyrics = Read(@"[00:10]<00:10.00>one <00:10.40>two\n[00:12]\n[00:30]next\n");
    XCTAssertEqualWithAccuracy([lyrics endOfWord:1 inLineAtIndex:0 duration:0], 12, 1e-9);
}

- (void)testWithNoLaterLineTheLastWordEndsWithTheSong {
    VibeLyrics *lyrics = Read(@"[00:10]<00:10.00>one <00:10.40>two\n");
    XCTAssertEqualWithAccuracy([lyrics endOfWord:1 inLineAtIndex:0 duration:15], 15, 1e-9);
}

- (void)testWithNoKnownEndTheLastWordLightsAtItsStart {
    VibeLyrics *lyrics = Read(@"[00:10]<00:10.00>one <00:10.40>two\n");
    XCTAssertEqualWithAccuracy([lyrics endOfWord:1 inLineAtIndex:0 duration:0], 10.4, 1e-9);
    XCTAssertTrue([lyrics lightsWordByWordAtIndex:0 duration:0]);
}

- (void)testTheFillStopsAtTheNextLineEvenWhenTheClosingTimeIsLater {
    VibeLyrics *lyrics = Read(@"[00:10]<00:10.00>one <00:10.40>two<00:20.00>\n[00:12]next\n");
    XCTAssertEqualWithAccuracy([lyrics endOfWord:1 inLineAtIndex:0 duration:0], 12, 1e-9);
    XCTAssertTrue([lyrics lightsWordByWordAtIndex:0 duration:0]);
}

- (void)testTheFillStopsAtTheSongsEndEvenWhenTheClosingTimeIsLater {
    VibeLyrics *lyrics = Read(@"[00:10]<00:10.00>one <00:10.40>two<00:20.00>\n");
    XCTAssertEqualWithAccuracy([lyrics endOfWord:1 inLineAtIndex:0 duration:15], 15, 1e-9);
}

#pragma mark - Lighting the whole line

- (void)testWordTimesThatGoBackwardsLightTheWholeLine {
    VibeLyrics *lyrics = Read(@"[00:10]<00:10.50>one <00:10.20>two\n");
    XCTAssertFalse([lyrics lightsWordByWordAtIndex:0 duration:0]);
}

- (void)testAWordBeforeTheLineLightsTheWholeLine {
    VibeLyrics *lyrics = Read(@"[00:10]<00:09.50>one <00:10.20>two\n");
    XCTAssertFalse([lyrics lightsWordByWordAtIndex:0 duration:0]);
}

- (void)testAWordAtOrAfterTheLinesEndLightsTheWholeLine {
    VibeLyrics *lyrics = Read(@"[00:10]<00:10.00>one <00:12.00>two\n[00:12]next\n");
    XCTAssertFalse([lyrics lightsWordByWordAtIndex:0 duration:0]);
    VibeLyrics *last = Read(@"[00:10]<00:10.00>one <00:16.00>two\n");
    XCTAssertTrue([last lightsWordByWordAtIndex:0 duration:0], @"no known end limits nothing");
    XCTAssertFalse([last lightsWordByWordAtIndex:0 duration:15], @"the song's end is the line's end");
}

- (void)testAWordAfterTheClosingTimeLightsTheWholeLine {
    VibeLyrics *lyrics = Read(@"[00:10]<00:10.00>one <00:11.00>two <00:10.50>\n");
    XCTAssertFalse([lyrics lightsWordByWordAtIndex:0 duration:0]);
}

- (void)testOnlyTheOccurrenceThatBreaksARuleLightsWhole {
    // The second repeat's next line comes before its last word starts.
    VibeLyrics *lyrics = Read(@"[00:10][00:30]<00:10.00>one <00:13.00>two\n[00:32]next\n");
    XCTAssertTrue([lyrics lightsWordByWordAtIndex:0 duration:0]);
    XCTAssertFalse([lyrics lightsWordByWordAtIndex:1 duration:0]);
}

- (void)testALineWithNoWordsLightsWhole {
    XCTAssertFalse([Read(@"[00:10]plain\n") lightsWordByWordAtIndex:0 duration:0]);
    XCTAssertFalse([Read(@"plain\n") lightsWordByWordAtIndex:0 duration:0]);
    XCTAssertFalse(VibeLyricsLightsWordByWord(0, NAN, NULL, 0, NAN));
}

@end
