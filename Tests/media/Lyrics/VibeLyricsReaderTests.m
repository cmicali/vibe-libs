//
//  VibeLyricsReaderTests.m
//
//  What the reader makes of each thing real LRC and YRC files hold, and its limits.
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

#pragma mark - YRC

- (void)testAYRCLineReadsAsALineWithWordTimes {
    VibeLyrics *lyrics = Read(@"[54260,3090](54260,900,0)Stop (55160,480,0)and (55640,1710,0)stare\n"
                              @"[60000,1000](60000,1000,0)Next\n");
    XCTAssertEqualObjects(Texts(lyrics), (@[@"Stop and stare", @"Next"]));
    XCTAssertEqualObjects(Times(lyrics), (@[@54.26, @60]));
    VibeLyricsWords *words = lyrics.lines[0].words;
    XCTAssertEqual(words.count, 3u);
    XCTAssertTrue(NSEqualRanges([words rangeAtIndex:0], NSMakeRange(0, 5)));
    XCTAssertTrue(NSEqualRanges([words rangeAtIndex:2], NSMakeRange(9, 5)));
    XCTAssertTrue([lyrics lightsWordByWordAtIndex:0 duration:100]);
    XCTAssertEqualWithAccuracy([lyrics startOfWord:1 inLineAtIndex:0], 55.16, 1e-9);
    XCTAssertEqualWithAccuracy([lyrics endOfWord:0 inLineAtIndex:0 duration:100], 55.16, 1e-9);
    XCTAssertEqualWithAccuracy([lyrics endOfWord:2 inLineAtIndex:0 duration:100], 57.35, 1e-9,
                               @"the last word's duration ends it, not the next line");
}

- (void)testYRCCreditLinesAreDropped {
    NSString *credit = @"{\"t\":0,\"c\":[{\"tx\":\"Composer: \"},{\"tx\":\"Someone\"}]}\n";
    XCTAssertEqualObjects(Texts(Read([credit stringByAppendingString:@"[1000,500](1000,500,0)a\n"])), @[@"a"]);
    XCTAssertNil(Read(credit), @"credits alone are no plain lyrics");
}

- (void)testParenthesesSungInAYRCLineStayText {
    XCTAssertEqualObjects(Texts(Read(@"[1000,900](1000,300,0)(Oh) (1300,600,0)(1,2) no\n")), @[@"(Oh) (1,2) no"]);
}

- (void)testAYRCLineTakesTheOffsetAndSortsWithLRCLines {
    VibeLyrics *lyrics = Read(@"[offset:500]\n[3000,500](3000,500,0)b\n[00:02]a\n");
    XCTAssertEqualObjects(Texts(lyrics), (@[@"a", @"b"]));
    XCTAssertEqualObjects(Times(lyrics), (@[@1.5, @2.5]));
}

- (void)testAWordOfNoLengthKeepsItsLineLightingInTurn {
    VibeLyrics *lyrics = Read(@"[420,2000](420,1320,0)Lately(1740,0,0), (1740,570,0)I've\n");
    XCTAssertEqualObjects(Texts(lyrics), @[@"Lately, I've"]);
    XCTAssertTrue([lyrics lightsWordByWordAtIndex:0 duration:100]);
}

- (void)testAnLRCLineKeepsAYRCWordTimeAsText {
    XCTAssertEqualObjects(Texts(Read(@"[00:01](1000,500,0)a\n")), @[@"(1000,500,0)a"]);
}

- (void)testYRCWordTimesCountTowardTheLimit {
    // Each line has 999 word times and a closing time.
    NSString *words = Repeated(@"(0,1,0)a", 999);
    NSString *line = [NSString stringWithFormat:@"[0,1]%@\n", words];
    XCTAssertEqual(Read(Repeated(line, 100)).lines.count, 100u);
    XCTAssertNil(Read([Repeated(line, 100) stringByAppendingString:@"[0,1](0,1,0)a\n"]));
}

#pragma mark - QRC and KRC

static void AssertComeHome(VibeLyrics *lyrics, NSString *format) {
    XCTAssertEqualObjects(Texts(lyrics), @[@"Come home"], @"%@", format);
    XCTAssertEqualObjects(Times(lyrics), @[@1], @"%@", format);
    XCTAssertEqual(lyrics.lines[0].words.count, 2u, @"%@", format);
    XCTAssertTrue(NSEqualRanges([lyrics.lines[0].words rangeAtIndex:1], NSMakeRange(5, 4)), @"%@", format);
    XCTAssertEqualWithAccuracy([lyrics startOfWord:0 inLineAtIndex:0], 1, 1e-9, @"%@", format);
    XCTAssertEqualWithAccuracy([lyrics startOfWord:1 inLineAtIndex:0], 1.5, 1e-9, @"%@", format);
    XCTAssertEqualWithAccuracy([lyrics endOfWord:1 inLineAtIndex:0 duration:100], 2.5, 1e-9, @"%@", format);
    XCTAssertTrue([lyrics lightsWordByWordAtIndex:0 duration:100], @"%@", format);
}

- (void)testEachWordFormatReadsTheSame {
    AssertComeHome(Read(@"[00:01.00]<00:01.00>Come <00:01.50>home<00:02.50>\n"), @"enhanced LRC");
    AssertComeHome(Read(@"[00:01.00]Come [00:01.50]home[00:02.50]\n"), @"LRC with bracketed words");
    AssertComeHome(Read(@"[1000,1500](1000,500,0)Come (1500,1000,0)home\n"), @"YRC");
    AssertComeHome(Read(@"[1000,1500]Come (1000,500)home(1500,1000)\n"), @"QRC");
    AssertComeHome(Read(@"[1000,1500]<0,500,0>Come <500,1000,0>home\n"), @"KRC");
    AssertComeHome(Read(@"WEBVTT\n\n00:01.000 --> 00:02.500\n<00:01.000>Come <00:01.500>home\n"), @"WebVTT");
    AssertComeHome(Read(@"<tt xmlns=\"http://www.w3.org/ns/ttml\"><body><div><p begin=\"1.000\" end=\"2.500\">"
                        @"<span begin=\"1.000\" end=\"1.500\">Come</span> "
                        @"<span begin=\"1.500\" end=\"2.500\">home</span></p></div></body></tt>"), @"TTML");
}

- (void)testParenthesesSungInAQRCLineStayText {
    XCTAssertEqualObjects(Texts(Read(@"[0,900]Oh (0,300)((300,10)yeah(310,300))(610,10)\n")), @[@"Oh (yeah)"]);
}

- (void)testQRCInItsXMLKeepsItsLineBreaksAndQuotes {
    VibeLyrics *lyrics = Read(@"<?xml version=\"1.0\" encoding=\"utf-8\"?>\n<QrcInfos>\n<LyricInfo LyricCount=\"1\">\n"
                              @"<Lyric_1 LyricType=\"1\" LyricContent=\"[ti:Song]\n[1000,500]Say(1000,200) \"hi\"(1200,300)\n"
                              @"[2000,500]you &amp; me(2000,500)\n\"/>\n</LyricInfo>\n</QrcInfos>");
    XCTAssertEqualObjects(Texts(lyrics), (@[@"Say \"hi\"", @"you & me"]));
    XCTAssertEqualObjects(lyrics.title, @"Song");
}

// The wrapper of a KRC file around the text.
static NSData *KRCFile(NSData *text) {
    static const uint8_t key[] = {64, 71, 97, 119, 94, 50, 116, 71, 81, 54, 49, 45, 206, 210, 110, 105};
    NSData *deflated = [text compressedDataUsingAlgorithm:NSDataCompressionAlgorithmZlib error:NULL];
    NSMutableData *body = [NSMutableData dataWithBytes:"\x78\x9C" length:2];
    [body appendData:deflated];
    uint8_t *bytes = body.mutableBytes;
    for (NSUInteger index = 0; index < body.length; index++) {
        bytes[index] ^= key[index % 16];
    }
    NSMutableData *file = [NSMutableData dataWithBytes:"krc1" length:4];
    [file appendData:body];
    return file;
}

- (void)testAWrappedKRCFileReads {
    NSData *file = KRCFile([@"\uFEFF[id:$00000000]\r\n[1000,1500]<0,500,0>Come <500,1000,0>home\r\n"
        dataUsingEncoding:NSUTF8StringEncoding]);
    AssertComeHome([VibeLyricsReader lyricsFromData:file], @"a KRC file");
    XCTAssertNil([VibeLyricsReader lyricsFromData:[file subdataWithRange:NSMakeRange(0, 6)]]);
    XCTAssertNil([VibeLyricsReader lyricsFromData:[@"krc1" dataUsingEncoding:NSUTF8StringEncoding]]);
}

- (void)testAKRCFileThatUnpacksPastTheLimitIsRefused {
    NSData *line = [@"[00:01]a\n" dataUsingEncoding:NSUTF8StringEncoding];
    NSMutableData *text = [line mutableCopy];
    text.length = VibeLyricsMaxFileBytes;
    memset((char *)text.mutableBytes + line.length, '\n', text.length - line.length);
    XCTAssertEqual([VibeLyricsReader lyricsFromData:KRCFile(text)].lines.count, 1u);
    [text appendBytes:"\n" length:1];
    XCTAssertNil([VibeLyricsReader lyricsFromData:KRCFile(text)]);
}

- (void)testUnclosedTagsInACueReadInLinearTime {
    // Found by fuzzing. Each of these took minutes.
    for (NSString *tag in @[@"<i", @"<c.", @"{\\a"]) {
        NSString *tags = [@"" stringByPaddingToLength:1000000 withString:tag startingAtIndex:0];
        NSDate *start = NSDate.date;
        XCTAssertNil(Read([@"1\n00:00:01,000 --> 00:00:02,000\n" stringByAppendingString:tags]));
        XCTAssertLessThan(-start.timeIntervalSinceNow, 10, @"%@", tag);
    }
    XCTAssertEqualObjects(Texts(Read(@"1\n00:00:01,000 --> 00:00:02,000\n<i>a</i> {\\an8}b <c {\\d\n")), @[@"a b <c {\\d"]);
}

- (void)testControlCharactersAndOtherLineBreaksShowAsSpaces {
    XCTAssertEqualObjects(Texts(Read(@"[00:01.00]a\u2028b\u2029c\x01" "d\x7f" "e\tf\n")), @[@"a b c d e\tf"]);
    XCTAssertEqualObjects(Texts(Read(@"one\u2028two\u2029three\n")), @[@"one two three"]);
}

- (void)testLyricifySyllableReads {
    AssertComeHome(Read(@"[ti:Song]\n[4]Come (1000,500)home(1500,1000)\n[7](Ooh)(1200,300)\n"), @"LYS, without its background line");
    XCTAssertEqualObjects(Texts(Read(@"[0]a(1000,500)\n[0]b(9000,500)\n")), (@[@"a", @"", @"b"]), @"a gap from the last word's end");
    XCTAssertFalse(Read(@"[1] first\n[2] second\n").synced);
    XCTAssertFalse(Read(@"[9]a(1000,500)\n").synced);
}

- (void)testLyricifyLinesReads {
    VibeLyrics *lyrics = Read(@"[type:LyricifyLines]\n[1000,2000]Come home\n[9000,9500]Again\n");
    XCTAssertEqualObjects(Texts(lyrics), (@[@"Come home", @"", @"Again"]));
    XCTAssertEqualObjects(Times(lyrics), (@[@1, @2, @9]));
}

- (void)testAStartAndEndWithNoWordTimesIsNoLine {
    XCTAssertFalse(Read(@"[1000,2000]Come home\n").synced);
}

#pragma mark - SRT and WebVTT

- (void)testSRTReads {
    VibeLyrics *lyrics = Read(@"1\r\n00:00:01,000 --> 00:00:04,000\r\n<i>Come</i> {\\an8}home\r\n& stay\r\n\r\n"
                              @"2\r\n01:00:05,500 --> 01:00:06,000\r\n1 < 2\r\n");
    XCTAssertEqualObjects(Texts(lyrics), (@[@"Come home & stay", @"", @"1 < 2"]));
    XCTAssertEqualObjects(Times(lyrics), (@[@1, @4, @3605.5]));
    XCTAssertNil(lyrics.lines[0].words);
}

- (void)testWebVTTReadsPastItsNotesNamesAndSettings {
    VibeLyrics *lyrics = Read(@"WEBVTT - A song\n\nSTYLE\n::cue { color: red }\n\nNOTE nothing here\n\nintro\n"
                              @"00:01.000 --> 00:02.000 align:start position:0%\n<v Ann>Rock &amp; <c.loud>roll</c>\n\n"
                              @"00:00:03.000 --> 00:00:04.000\nAgain\n");
    XCTAssertEqualObjects(Texts(lyrics), (@[@"Rock & roll", @"Again"]));
    XCTAssertEqualObjects(Times(lyrics), (@[@1, @3]));
}

- (void)testCuesWithNoBlankLineBetweenThemBothRead {
    VibeLyrics *lyrics = Read(@"00:00:01.000 --> 00:00:02.000\na\n00:00:03.000 --> 00:00:04.000\nb\n");
    XCTAssertEqualObjects(Texts(lyrics), (@[@"a", @"b"]));
}

- (void)testAnArrowInALyricIsText {
    XCTAssertEqualObjects(Texts(Read(@"A --> B\n12\nC\n")), (@[@"A --> B", @"12", @"C"]));
}

#pragma mark - TTML

static NSString *TTML(NSString *body) {
    return [NSString stringWithFormat:@"<?xml version=\"1.0\" encoding=\"utf-8\"?>\n<tt xmlns=\"http://www.w3.org/ns/ttml\" "
                                      @"xmlns:ttm=\"http://www.w3.org/ns/ttml#metadata\" xmlns:tts=\"http://www.w3.org/ns/ttml#styling\">"
                                      @"<head><metadata><ttm:title>T</ttm:title></metadata></head><body><div begin=\"9s\">%@</div></body></tt>", body];
}

- (void)testEveryTTMLTimeReads {
    VibeLyrics *lyrics = Read(TTML(@"<p begin=\"00:00:01.500\">a</p><p begin=\"0:02.25\">b</p><p begin=\"3.5\">c</p>"
                                   @"<p begin=\"4s\">d</p><p begin=\"5250ms\">e</p><p begin=\"00:00:06:12\">f</p>"
                                   @"<p begin=\"1m\">g</p><p begin=\"900t\">h</p>"));
    XCTAssertEqualObjects(Texts(lyrics), (@[@"a", @"b", @"c", @"d", @"e", @"f", @"g"]));
    XCTAssertEqualObjects(Times(lyrics), (@[@1.5, @2.25, @3.5, @4, @5.25, @6, @60]));
}

- (void)testTTMLSyllablesJoinAndIndentsCollapse {
    VibeLyrics *lyrics = Read(TTML(@"<p begin=\"1s\" end=\"3s\">\n    <span begin=\"1s\" end=\"2s\">Hel</span>"
                                   @"<span begin=\"2s\" end=\"2.5s\">lo</span>\n    <span begin=\"2.5s\" end=\"3s\">you</span>\n  </p>"));
    XCTAssertEqualObjects(Texts(lyrics), @[@"Hello you"]);
    XCTAssertEqual(lyrics.lines[0].words.count, 3u);
    XCTAssertTrue([lyrics lightsWordByWordAtIndex:0 duration:10]);
}

- (void)testTTMLLeavesOutBackgroundVocalsTranslationsAndRuby {
    VibeLyrics *lyrics = Read(TTML(@"<p begin=\"1s\" end=\"3s\"><span begin=\"1s\" end=\"2s\">Stay</span>"
                                   @"<span ttm:role=\"x-bg\"><span begin=\"1.2s\" end=\"3s\">(ooh)</span></span>"
                                   @"<span ttm:role=\"x-translation\" xml:lang=\"fr\">Reste</span>"
                                   @"<span tts:ruby=\"text\">st</span></p>"));
    XCTAssertEqualObjects(Texts(lyrics), @[@"Stay"]);
}

- (void)testUntimedTTMLIsPlain {
    VibeLyrics *lyrics = Read(TTML(@"<p>one<br/>two</p><p>three</p>"));
    XCTAssertFalse(lyrics.synced);
    XCTAssertEqualObjects(Texts(lyrics), (@[@"one two", @"three"]));
}

- (void)testBrokenTTMLReadsAsNothing {
    XCTAssertNil(Read(@"<tt xmlns=\"http://www.w3.org/ns/ttml\"><body><div><p begin=\"1s\">a</div></body></tt>"));
    XCTAssertNil(Read(@"<tt><body>"));
}

// An entity that names a file, or that multiplies itself, brings nothing in.
- (void)testTTMLEntitiesReachNothing {
    NSString *path = [NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
    XCTAssertTrue([@"SECRET" writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:NULL]);
    NSString *outside = [NSString stringWithFormat:@"<!DOCTYPE tt [<!ENTITY x SYSTEM \"file://%@\">]>"
                                                   @"<tt><body><p begin=\"1s\">a&x;</p></body></tt>", path];
    XCTAssertFalse([[Texts(Read(outside)) componentsJoinedByString:@""] containsString:@"SECRET"]);
    [NSFileManager.defaultManager removeItemAtPath:path error:NULL];

    NSMutableString *bomb = [NSMutableString stringWithString:@"<!DOCTYPE tt [<!ENTITY a0 \"lol\">"];
    for (int level = 1; level < 12; level++) {
        [bomb appendFormat:@"<!ENTITY a%d \"%@\">", level, Repeated([NSString stringWithFormat:@"&a%d;", level - 1], 10)];
    }
    [bomb appendString:@"]><tt><body><p begin=\"1s\">&a11;</p></body></tt>"];
    for (VibeLyricsLine *line in Read(bomb).lines) {
        XCTAssertLessThanOrEqual(line.text.length, VibeLyricsMaxLineLength);
    }
}

- (void)testADamagedTTMLFileKeepsItsFirstLines {
    XCTAssertEqualObjects(Texts(Read(@"<tt><body><p begin=\"1s\">Q & A</p><p begin=\"2s\">b &lt; c</p><p begin=\"3s\">cu")),
                          (@[@"Q & A", @"b < c"]));
}

#pragma mark - Damage, formats, and timing

- (void)testDataIsNeverPlainLyrics {
    for (NSString *file in @[@"<?xml version=\"1.0\"?><song>a</song>", @"<html><body>404</body></html>", @"{\"lyrics\":\"a\"}",
                             @"{\\rtf1\\ansi a}", Repeated(@"0A1B2C3D", 64), @"a\x01\x02 b", @"<QrcInfos></QrcInfos>"]) {
        XCTAssertNil(Read(file), @"%@", file);
    }
    XCTAssertEqualObjects(Texts(Read(@"<3 you\n{sigh}\n")), (@[@"<3 you", @"{sigh}"]));
}

- (void)testAMillisecondLineThatLostItsWordTimesKeepsItsOwn {
    VibeLyrics *lyrics = Read(@"[1000,500](1000,500,0)a\n[2000,500]b (2000,x)\n");
    XCTAssertEqualObjects(Texts(lyrics), (@[@"a", @"b (2000,x)"]));
    XCTAssertEqualObjects(Times(lyrics), (@[@1, @2]));
}

// "Come" ends at 1.2 and "home" starts at 1.5 in each.
- (void)testAPauseBetweenWordsIsKept {
    for (NSString *file in @[@"[1000,1500](1000,200,0)Come (1500,1000,0)home\n", @"[1000,1500]Come (1000,200)home(1500,1000)\n",
                             @"[1000,1500]<0,200,0>Come <500,1000,0>home\n",
                             @"<tt><p begin=\"1s\"><span begin=\"1s\" end=\"1.2s\">Come</span> <span begin=\"1.5s\" end=\"2.5s\">home</span></p></tt>"]) {
        VibeLyrics *lyrics = Read(file);
        XCTAssertEqualObjects(Texts(lyrics), @[@"Come home"], @"%@", file);
        XCTAssertEqual(lyrics.lines[0].words.count, 3u, @"%@", file);
        XCTAssertEqual([lyrics.lines[0].words rangeAtIndex:1].length, 0u, @"%@", file);
        XCTAssertEqualWithAccuracy([lyrics endOfWord:0 inLineAtIndex:0 duration:9], 1.2, 1e-9, @"%@", file);
        XCTAssertEqualWithAccuracy([lyrics startOfWord:2 inLineAtIndex:0], 1.5, 1e-9, @"%@", file);
        XCTAssertTrue([lyrics lightsWordByWordAtIndex:0 duration:9], @"%@", file);
    }
}

- (void)testTheFormatAndTimingAreTold {
    NSDictionary<NSString *, NSArray *> *files = @{
        @"a\n": @[@"plain", @0], @"[00:01]a\n": @[@"lrc", @1], @"[00:01]<00:01>a<00:02>\n": @[@"lrc", @2],
        @"[00:01]<00:09>a<00:02>\n": @[@"lrc", @1],
        @"[1000,500](1000,500,0)a\n": @[@"yrc", @2], @"[1000,500]a(1000,500)\n": @[@"qrc", @2],
        @"[1000,500]<0,500,0>a\n": @[@"krc", @2], @"[0]a(1000,500)\n": @[@"lys", @2],
        @"[type:LyricifyLines]\n[1000,2000]a\n": @[@"lyl", @1], @"1\n00:00:01,000 --> 00:00:02,000\na\n": @[@"cues", @1],
        @"<tt><p begin=\"1s\">a</p></tt>": @[@"ttml", @1],
    };
    for (NSString *file in files) {
        VibeLyricsFormat format = VibeLyricsFormatNone;
        VibeLyrics *lyrics = [VibeLyricsReader lyricsFromData:[file dataUsingEncoding:NSUTF8StringEncoding] format:&format];
        XCTAssertEqualObjects(VibeLyricsFormatName(format), files[file][0], @"%@", file);
        XCTAssertEqual(lyrics.timing, [files[file][1] integerValue], @"%@", file);
    }
    VibeLyricsFormat format = VibeLyricsFormatPlain;
    XCTAssertNil([VibeLyricsReader lyricsFromData:NSData.data format:&format]);
    XCTAssertEqual(format, VibeLyricsFormatNone);
}

#pragma mark - Gaps

- (void)testALongStretchAfterALineThatEndsIsAGap {
    VibeLyrics *lyrics = Read(@"[1000,1000](1000,1000,0)a\n[7000,1000](7000,1000,0)b\n[12999,1000](12999,1000,0)c\n");
    XCTAssertEqualObjects(Texts(lyrics), (@[@"a", @"", @"b", @"c"]), @"5 seconds is a gap, and a millisecond less is not");
    XCTAssertEqualObjects(Times(lyrics), (@[@1, @2, @7, @12.999]));
}

- (void)testAGapWaitsForTheLongestLine {
    VibeLyrics *lyrics = Read(@"[1000,9000](1000,9000,0)long\n[2000,500](2000,500,0)short\n[12000,1](12000,1,0)c\n");
    XCTAssertEqualObjects(Texts(lyrics), (@[@"long", @"short", @"c"]));
}

- (void)testAnLRCLineHasNoEndSoMakesNoGap {
    XCTAssertEqualObjects(Texts(Read(@"[00:01]a\n[00:30]b\n")), (@[@"a", @"b"]));
}

- (void)testGapsCountTowardTheLineLimit {
    NSMutableString *file = [NSMutableString string];
    for (int line = 0; line < 5001; line++) {
        [file appendFormat:@"[%d,1](%d,1,0)a\n", line * 6000, line * 6000];
    }
    XCTAssertNil(Read(file), @"5,001 lines and 5,000 gaps");
}

@end
