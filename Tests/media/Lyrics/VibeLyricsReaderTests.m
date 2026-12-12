//
//  VibeLyricsReaderTests.m
//
//  What the reader makes of each thing real LRC files hold, and its limits.
//

#import <XCTest/XCTest.h>

#import "VibeLyrics.h"
#import "VibeLyricsReader.h"

static VibeLyrics *Read(NSString *text) {
    return [VibeLyricsReader lyricsFromData:[text dataUsingEncoding:NSUTF8StringEncoding]];
}

static NSArray<NSString *> *Texts(VibeLyrics *lyrics) {
    return [lyrics.lines valueForKey:@"text"];
}

static NSArray<NSNumber *> *Times(VibeLyrics *lyrics) {
    return [lyrics.lines valueForKey:@"time"];
}

static NSString *Repeated(NSString *piece, NSUInteger count) {
    return [@"" stringByPaddingToLength:piece.length * count withString:piece startingAtIndex:0];
}

@interface VibeLyricsReaderTests : XCTestCase
@end

@implementation VibeLyricsReaderTests

#pragma mark - Times

- (void)testEveryTimeFormatReads {
    VibeLyrics *lyrics = Read(@"[00:01.50]hundredths\n[00:02.250]thousandths\n[00:03]whole\n"
                              @"[00:04:75]colon\n[00:06.5]tenths\n[123:05.00]long\n");
    XCTAssertTrue(lyrics.synced);
    XCTAssertEqualObjects(Texts(lyrics), (@[@"hundredths", @"thousandths", @"whole", @"colon", @"tenths", @"long"]));
    XCTAssertEqualObjects(Times(lyrics), (@[@1.5, @2.25, @3, @4.75, @6.5, @7385]));
}

- (void)testABracketThatIsNoTimeIsNoLine {
    VibeLyrics *lyrics = Read(@"[00:01]one\n[00:02.]dot\n[0a:03]letter\n[-00:05]minus\n[00:06]two\n");
    XCTAssertEqualObjects(Texts(lyrics), (@[@"one", @"two"]));
}

- (void)testFractionDigitsPastTheThirdAreSkipped {
    VibeLyrics *lyrics = Read(@"[00:12.3456]a\n[00:13.99999]b\n");
    XCTAssertEqualObjects(Texts(lyrics), (@[@"a", @"b"]));
    XCTAssertEqualObjects(Times(lyrics), (@[@12.345, @13.999]));
}

- (void)testMinutesTakeUpToNineDigits {
    XCTAssertEqualObjects(Times(Read(@"[999999999:00]a\n")), @[@(999999999.0 * 60)]);
    XCTAssertEqualObjects(Texts(Read(@"[1000000000:00]a\n[00:01]b\n")), @[@"b"], @"ten digits are no time");
}

- (void)testSeveralTimesOnALineMakeALineEachWithOneText {
    VibeLyrics *lyrics = Read(@"[00:21.10][00:45.10]Chorus\n[00:30.00]Verse\n");
    XCTAssertEqualObjects(Texts(lyrics), (@[@"Chorus", @"Verse", @"Chorus"]));
    XCTAssertEqualObjects(Times(lyrics), (@[@21.1, @30, @45.1]));
    XCTAssertTrue(lyrics.lines[0].text == lyrics.lines[2].text, @"repeats share their text");
}

- (void)testLinesSortByTimeAndKeepTheFileOrderForEqualTimes {
    VibeLyrics *lyrics = Read(@"[00:09]last\n[00:01]first\n[00:05]tie one\n[00:05]tie two\n");
    XCTAssertEqualObjects(Texts(lyrics), (@[@"first", @"tie one", @"tie two", @"last"]));
}

- (void)testEveryLineEndingReads {
    VibeLyrics *lyrics = Read(@"[00:01]a\r\n[00:02]b\r[00:03]c\n[00:04]d");
    XCTAssertEqualObjects(Texts(lyrics), (@[@"a", @"b", @"c", @"d"]));
}

- (void)testATimedBlankLineMarksAGap {
    VibeLyrics *lyrics = Read(@"[00:01]a\n[00:05]   \n[00:09]b\n");
    XCTAssertEqualObjects(Texts(lyrics), (@[@"a", @"", @"b"]));
    XCTAssertEqualObjects(Times(lyrics), (@[@1, @5, @9]));
}

- (void)testInASyncedFileAnUntimedLineIsDropped {
    VibeLyrics *lyrics = Read(@"Some credits\n[00:01]a\n[Chorus]\n[00:02]b\n");
    XCTAssertEqualObjects(Texts(lyrics), (@[@"a", @"b"]));
}

#pragma mark - Offset

- (void)testAPositiveOffsetShowsEveryLineSooner {
    VibeLyrics *lyrics = Read(@"[00:10.00]a\n[offset:+500]\n[00:20.00]<00:20.00>b <00:21.00>c\n");
    XCTAssertEqualObjects(Times(lyrics), (@[@9.5, @19.5]));
    XCTAssertEqualWithAccuracy([lyrics startOfWord:1 inLineAtIndex:1], 20.5, 1e-9, @"words move with their line, once");
}

- (void)testANegativeOffsetShowsLinesLater {
    VibeLyrics *lyrics = Read(@"[offset:-250]\n[00:10.00]a\n");
    XCTAssertEqualObjects(Times(lyrics), (@[@10.25]));
}

- (void)testAnUnreadableOffsetIsIgnored {
    VibeLyrics *lyrics = Read(@"[offset:soon]\n[00:10.00]a\n");
    XCTAssertEqualObjects(Times(lyrics), (@[@10]));
}

#pragma mark - Word times

- (void)testTheFirstTimeOnALineAnchorsItsWordsForEveryRepeat {
    VibeLyrics *lyrics = Read(@"[00:10][00:30]<00:10.00>Come <00:10.50>home<00:11.00>\n");
    XCTAssertEqualObjects(Texts(lyrics), (@[@"Come home", @"Come home"]));
    VibeLyricsWords *words = lyrics.lines[0].words;
    XCTAssertTrue(words == lyrics.lines[1].words, @"repeats share their word offsets");
    XCTAssertEqual(words.count, 2u);
    XCTAssertTrue(NSEqualRanges([words rangeAtIndex:0], NSMakeRange(0, 5)));
    XCTAssertTrue(NSEqualRanges([words rangeAtIndex:1], NSMakeRange(5, 4)));
    XCTAssertEqualWithAccuracy(words.closingOffset, 1, 1e-9);
    XCTAssertEqualWithAccuracy([lyrics startOfWord:1 inLineAtIndex:0], 10.5, 1e-9);
    XCTAssertEqualWithAccuracy([lyrics endOfWord:1 inLineAtIndex:0 duration:0], 11, 1e-9);
    XCTAssertEqualWithAccuracy([lyrics startOfWord:1 inLineAtIndex:1], 30.5, 1e-9);
    XCTAssertEqualWithAccuracy([lyrics endOfWord:1 inLineAtIndex:1 duration:0], 31, 1e-9);
}

- (void)testTheSameChorusWithItsLineTimesReversed {
    VibeLyrics *lyrics = Read(@"[00:30][00:10]<00:30.00>Come <00:30.50>home<00:31.00>\n");
    XCTAssertEqualObjects(Times(lyrics), (@[@10, @30]));
    XCTAssertEqualWithAccuracy([lyrics startOfWord:1 inLineAtIndex:0], 10.5, 1e-9);
    XCTAssertEqualWithAccuracy([lyrics endOfWord:1 inLineAtIndex:0 duration:0], 11, 1e-9);
    XCTAssertEqualWithAccuracy([lyrics startOfWord:1 inLineAtIndex:1], 30.5, 1e-9);
    XCTAssertEqualWithAccuracy([lyrics endOfWord:1 inLineAtIndex:1 duration:0], 31, 1e-9);
    XCTAssertTrue([lyrics lightsWordByWordAtIndex:0 duration:0]);
    XCTAssertTrue([lyrics lightsWordByWordAtIndex:1 duration:0]);
}

- (void)testWithNoClosingTimeTheLastWordHasNone {
    VibeLyrics *lyrics = Read(@"[00:10]<00:10.00>Come <00:10.50>home\n");
    VibeLyricsWords *words = lyrics.lines[0].words;
    XCTAssertEqual(words.count, 2u);
    XCTAssertTrue(isnan(words.closingOffset));
    XCTAssertTrue(NSEqualRanges([words rangeAtIndex:1], NSMakeRange(5, 4)));
}

- (void)testTextBeforeTheFirstWordTimeStartsWithTheLine {
    VibeLyrics *lyrics = Read(@"[00:10]Hey <00:11.00>you\n");
    VibeLyricsWords *words = lyrics.lines[0].words;
    XCTAssertEqual(words.count, 2u);
    XCTAssertEqual([words offsetAtIndex:0], 0);
    XCTAssertEqualWithAccuracy([words offsetAtIndex:1], 1, 1e-9);
    XCTAssertTrue(NSEqualRanges([words rangeAtIndex:0], NSMakeRange(0, 4)));
}

- (void)testSeveralTimesAfterTheLastWordFoldIntoTheClosingTime {
    VibeLyrics *lyrics = Read(@"[00:10]<00:10.00>Come <00:10.50>home<00:11.00><00:11.50> <00:12.00>\n");
    VibeLyricsWords *words = lyrics.lines[0].words;
    XCTAssertEqual(words.count, 2u, @"no empty word");
    XCTAssertEqualWithAccuracy(words.closingOffset, 2, 1e-9, @"the last time closes the line");
    XCTAssertTrue(NSEqualRanges([words rangeAtIndex:1], NSMakeRange(5, 4)));
}

- (void)testALineOfOnlyAClosingTimeIsOneWord {
    VibeLyrics *lyrics = Read(@"[00:10]Hey<00:11.00>\n");
    VibeLyricsWords *words = lyrics.lines[0].words;
    XCTAssertEqual(words.count, 1u);
    XCTAssertEqualWithAccuracy(words.closingOffset, 1, 1e-9);
    XCTAssertTrue(NSEqualRanges([words rangeAtIndex:0], NSMakeRange(0, 3)));
}

- (void)testAGapKeepsNoWords {
    VibeLyrics *lyrics = Read(@"[00:10]<00:10.00> <00:11.00>\n");
    XCTAssertEqualObjects(lyrics.lines[0].text, @"");
    XCTAssertNil(lyrics.lines[0].words);
}

- (void)testALineWithNoWordTimesHasNoWords {
    XCTAssertNil(Read(@"[00:10]plain line\n").lines[0].words);
}

#pragma mark - Tags and plain lyrics

- (void)testTheIDTagsAreKept {
    VibeLyrics *lyrics = Read(@"[ti: A Song ]\n[AR:Someone]\n[al:A Record]\n[length: 03:45]\n[by:x]\n[re:y]\n[00:01]a\n");
    XCTAssertEqualObjects(lyrics.title, @"A Song");
    XCTAssertEqualObjects(lyrics.artist, @"Someone");
    XCTAssertEqualObjects(lyrics.album, @"A Record");
    XCTAssertEqual(lyrics.length, 225);
    XCTAssertEqualObjects(Texts(lyrics), @[@"a"]);
}

- (void)testASectionLabelWithAColonIsTextInAPlainFile {
    VibeLyrics *lyrics = Read(@"[ti:Plain]\n[Verse 1: Name]\nFirst line\n[Chorus:All]\n[ThisKeyIsLong:x]\n");
    XCTAssertEqualObjects(lyrics.title, @"Plain");
    XCTAssertEqualObjects(Texts(lyrics), (@[@"[Verse 1: Name]", @"First line", @"[ThisKeyIsLong:x]"]),
                          @"a key of 1 to 10 letters, digits, or # with no space is a tag");
}

- (void)testASectionLabelWithAColonIsTextInASyncedFile {
    VibeLyrics *lyrics = Read(@"[#:a comment]\n[00:01][Verse 1: Name]\n[00:02]First line\n");
    XCTAssertEqualObjects(Texts(lyrics), (@[@"[Verse 1: Name]", @"First line"]));
}

- (void)testAbsentTagsAreNilAndNAN {
    VibeLyrics *lyrics = Read(@"[00:01]a\n");
    XCTAssertNil(lyrics.title);
    XCTAssertNil(lyrics.artist);
    XCTAssertNil(lyrics.album);
    XCTAssertTrue(isnan(lyrics.length));
}

- (void)testAFileWithNoTimesIsPlainLyrics {
    VibeLyrics *lyrics = Read(@"[ti:Plain]\n\n  First line\n\n[Chorus]\nSecond line\n\n");
    XCTAssertFalse(lyrics.synced);
    XCTAssertEqualObjects(lyrics.title, @"Plain");
    XCTAssertEqualObjects(Texts(lyrics), (@[@"First line", @"", @"[Chorus]", @"Second line"]));
    XCTAssertTrue(isnan(lyrics.lines[0].time));
    XCTAssertEqual([lyrics lineIndexAtTime:10], NSNotFound);
    XCTAssertTrue(isnan([lyrics endOfLineAtIndex:0 duration:100]));
}

- (void)testNothingToShowReadsNil {
    XCTAssertNil([VibeLyricsReader lyricsFromData:[NSData data]]);
    XCTAssertNil(Read(@"[ti:Only tags]\n[ar:Someone]\n"));
    XCTAssertNil(Read(@"\n \n\t\n"));
}

#pragma mark - Limits

- (void)testTheFileSizeLimit {
    // 8,192 lines of 128 bytes fill 1 MiB within every other limit.
    NSString *line = [@"[00:01.00]" stringByAppendingString:[Repeated(@"a", 117) stringByAppendingString:@"\n"]];
    XCTAssertEqual(line.length, 128u);
    NSMutableData *data = [[Repeated(line, VibeLyricsMaxFileBytes / 128) dataUsingEncoding:NSUTF8StringEncoding] mutableCopy];
    XCTAssertEqual(data.length, VibeLyricsMaxFileBytes);
    XCTAssertEqual([VibeLyricsReader lyricsFromData:data].lines.count, 8192u);
    [data appendBytes:"\n" length:1];
    XCTAssertNil([VibeLyricsReader lyricsFromData:data]);
}

- (void)testTheLineLengthLimit {
    NSString *atLimit = Repeated(@"a", VibeLyricsMaxLineLength);
    XCTAssertEqual(Read([@"[00:01]" stringByAppendingString:atLimit]).lines[0].text.length, VibeLyricsMaxLineLength);
    XCTAssertNil(Read([@"[00:01]" stringByAppendingString:[atLimit stringByAppendingString:@"a"]]));
    XCTAssertEqual(Read(atLimit).lines[0].text.length, VibeLyricsMaxLineLength);
    XCTAssertNil(Read([atLimit stringByAppendingString:@"a"]));
}

- (void)testTheLineLengthLimitCountsTextWithoutItsWordTimes {
    NSString *words = Repeated(@"<00:01.00>a", VibeLyricsMaxLineLength);
    XCTAssertEqual(Read([@"[00:01]" stringByAppendingString:words]).lines[0].words.count, VibeLyricsMaxLineLength);
}

- (void)testTheLineLimit {
    NSString *atLimit = Repeated(@"[00:01]a\n", VibeLyricsMaxLines);
    XCTAssertEqual(Read(atLimit).lines.count, VibeLyricsMaxLines);
    XCTAssertNil(Read([atLimit stringByAppendingString:@"[00:02]b\n"]));
}

- (void)testTheLineLimitCountsEveryRepeat {
    NSString *half = [Repeated(@"[00:01]", VibeLyricsMaxLines / 2) stringByAppendingString:@"Chorus\n"];
    XCTAssertEqual(Read([half stringByAppendingString:half]).lines.count, VibeLyricsMaxLines);
    XCTAssertNil(Read([[half stringByAppendingString:half] stringByAppendingString:@"[00:02]b\n"]));
    XCTAssertNil(Read([Repeated(@"[00:01]", VibeLyricsMaxLines + 1) stringByAppendingString:@"Chorus\n"]));
}

- (void)testThePlainLineLimit {
    NSString *atLimit = Repeated(@"a\n", VibeLyricsMaxLines);
    XCTAssertEqual(Read(atLimit).lines.count, VibeLyricsMaxLines);
    XCTAssertNil(Read([atLimit stringByAppendingString:@"b\n"]));
}

- (void)testAShortFileWhoseRepeatedChorusExceedsTheWordLimit {
    // A chorus of 1,000 word times, written once and sung 100 times, is
    // exactly the limit. Once more is over it.
    NSString *chorus = Repeated(@"<00:01.00>a", 1000);
    NSUInteger repeats = VibeLyricsMaxWordTimes / 1000;
    NSString *atLimit = [Repeated(@"[00:01]", repeats) stringByAppendingString:chorus];
    XCTAssertLessThan(atLimit.length, 20000u);
    XCTAssertEqual(Read(atLimit).lines.count, repeats);
    XCTAssertNil(Read([@"[00:02]" stringByAppendingString:atLimit]));
}

- (void)testTheWordLimitCountsLinesAcrossTheFile {
    // The shortest times, so 100,000 of them fit in the file.
    NSString *line = [@"[0:01]" stringByAppendingString:[Repeated(@"<0:01>a", 1000) stringByAppendingString:@"\n"]];
    NSString *atLimit = Repeated(line, VibeLyricsMaxWordTimes / 1000);
    XCTAssertEqual(Read(atLimit).lines.count, VibeLyricsMaxWordTimes / 1000);
    XCTAssertNil(Read([atLimit stringByAppendingString:@"[00:02]<00:02.00>b\n"]));
}

- (void)testASingleLineThatFillsTheFileReadsNil {
    NSUInteger bytes = VibeLyricsMaxFileBytes;
    XCTAssertNil(Read([@"[00:01]" stringByAppendingString:Repeated(@"a", bytes - 7)]));
    XCTAssertNil(Read(Repeated(@"a", bytes)));
    XCTAssertNil(Read([@"[00:01]" stringByAppendingString:Repeated(@"<00:01.00>", (bytes - 7) / 10)]));
    XCTAssertNil(Read([Repeated(@"[00:01]", (bytes - 1) / 7) stringByAppendingString:@"a"]));
}

@end
