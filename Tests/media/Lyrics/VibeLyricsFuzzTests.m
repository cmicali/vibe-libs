//
//  VibeLyricsFuzzTests.m
//
//  Generated files must read back exactly, which is the only half that
//  catches a dropped or misplaced line. Corrupted bytes must satisfy only
//  what holds for any input.
//
//  Seeded: the seed is in every assertion message, and VIBE_FUZZ_SEED re-runs one.
//

#import <XCTest/XCTest.h>

#import "VibeFuzzRandom.h"
#import "VibeLyrics.h"
#import "VibeLyricsReader.h"

@interface VibeLyricsFuzzTests : XCTestCase
@end

@implementation VibeLyricsFuzzTests {
    uint64_t _baseSeed;
}

- (void)setUp {
    [super setUp];
    _baseSeed = VibeFuzzBaseSeed(0x1EC0FFEE5EED0001ULL);
}

#pragma mark - Generators

static NSString *FuzzWord(VibeFuzzRandom *random) {
    static NSArray<NSString *> *atoms;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        atoms = @[@"a", @"B", @"7", @"é", @"ß", @"日", @"本", @"🎤", @"'", @",", @"-", @"(", @")", @"]", @">", @"!"];
    });
    NSUInteger length = 1 + VibeFuzzBelow(random, 6);
    NSMutableString *word = [NSMutableString string];
    for (NSUInteger i = 0; i < length; i++) {
        [word appendString:atoms[VibeFuzzBelow(random, atoms.count)]];
    }
    return word;
}

static NSString *FuzzTime(int64_t milliseconds, VibeFuzzRandom *random) {
    int64_t minutes = milliseconds / 60000, seconds = milliseconds / 1000 % 60, rest = milliseconds % 1000;
    switch (VibeFuzzBelow(random, 3)) {
        case 0:
            return [NSString stringWithFormat:@"%02lld:%02lld.%03lld", minutes, seconds, rest];
        case 1:
            return [NSString stringWithFormat:@"%02lld:%02lld.%02lld", minutes, seconds, rest / 10];
        default:
            return [NSString stringWithFormat:@"%02lld:%02lld:%02lld", minutes, seconds, rest / 10];
    }
}

static NSString *FuzzLineEnding(VibeFuzzRandom *random) {
    return @[@"\n", @"\r\n", @"\r"][VibeFuzzBelow(random, 3)];
}

typedef struct {
    int64_t milliseconds;
    NSUInteger order;
    NSUInteger source;
} FuzzExpectedLine;

#pragma mark - Well-formed files, known answers

- (void)testGeneratedFilesReadBackExactly {
    for (NSUInteger round = 0; round < 300; round++) {
        @autoreleasepool {
            uint64_t seed = _baseSeed + round;
            VibeFuzzRandom random = {seed};
            int64_t offset = (int64_t)VibeFuzzBelow(&random, 2001) - 1000;
            NSMutableString *file = [NSMutableString string];
            if (VibeFuzzBelow(&random, 2)) {
                [file appendFormat:@"[ti:Song %llu]%@[offset:%+lld]%@", seed, FuzzLineEnding(&random), offset,
                                   FuzzLineEnding(&random)];
            } else {
                offset = 0;
            }
            NSMutableArray<NSString *> *texts = [NSMutableArray array];
            NSMutableArray<NSNumber *> *wordCounts = [NSMutableArray array];
            NSMutableData *expected = [NSMutableData data];
            NSUInteger sources = 1 + VibeFuzzBelow(&random, 20);
            for (NSUInteger source = 0; source < sources; source++) {
                // Times on a 10 ms grid, so every format spells them exactly.
                NSUInteger repeats = 1 + VibeFuzzBelow(&random, 3);
                int64_t anchor = 0;
                for (NSUInteger r = 0; r < repeats; r++) {
                    int64_t milliseconds = (int64_t)VibeFuzzBelow(&random, 30000) * 10;
                    anchor = r == 0 ? milliseconds : anchor;
                    FuzzExpectedLine line = {milliseconds, expected.length / sizeof(FuzzExpectedLine), source};
                    [expected appendBytes:&line length:sizeof line];
                    [file appendFormat:@"[%@]", FuzzTime(milliseconds, &random)];
                }
                NSUInteger wordCount = VibeFuzzBelow(&random, 5);
                NSMutableString *text = [NSMutableString string];
                int64_t at = anchor;
                for (NSUInteger w = 0; w < wordCount; w++) {
                    NSString *word = FuzzWord(&random);
                    NSString *spelled = w + 1 < wordCount ? [word stringByAppendingString:@" "] : word;
                    [file appendFormat:@"<%@>%@", FuzzTime(at, &random), spelled];
                    [text appendString:spelled];
                    at += (int64_t)VibeFuzzBelow(&random, 100) * 10;
                }
                if (wordCount == 0 && VibeFuzzBelow(&random, 4)) {
                    [text appendString:FuzzWord(&random)];
                    [file appendString:text];
                }
                if (wordCount > 0 && VibeFuzzBelow(&random, 2)) {
                    [file appendFormat:@"<%@>", FuzzTime(at, &random)];
                }
                [file appendString:FuzzLineEnding(&random)];
                [texts addObject:text];
                [wordCounts addObject:@(text.length ? wordCount : 0)];
            }
            NSUInteger count = expected.length / sizeof(FuzzExpectedLine);
            FuzzExpectedLine *lines = expected.mutableBytes;
            qsort_b(lines, count, sizeof *lines, ^int(const void *a, const void *b) {
                const FuzzExpectedLine *left = a, *right = b;
                if (left->milliseconds != right->milliseconds) {
                    return left->milliseconds < right->milliseconds ? -1 : 1;
                }
                return left->order < right->order ? -1 : left->order > right->order;
            });

            VibeLyrics *lyrics = [VibeLyricsReader lyricsFromData:[file dataUsingEncoding:NSUTF8StringEncoding]];
            XCTAssertNotNil(lyrics, @"seed %llu", seed);
            XCTAssertTrue(lyrics.synced, @"seed %llu", seed);
            XCTAssertEqual(lyrics.lines.count, count, @"seed %llu", seed);
            for (NSUInteger index = 0; index < MIN(count, lyrics.lines.count); index++) {
                VibeLyricsLine *line = lyrics.lines[index];
                XCTAssertEqualObjects(line.text, texts[lines[index].source], @"seed %llu line %lu", seed, (unsigned long)index);
                XCTAssertEqualWithAccuracy(line.time, (lines[index].milliseconds - offset) / 1000.0, 1e-9,
                                           @"seed %llu line %lu", seed, (unsigned long)index);
                XCTAssertEqual(line.words.count, wordCounts[lines[index].source].unsignedIntegerValue,
                               @"seed %llu line %lu", seed, (unsigned long)index);
            }
        }
    }
}

#pragma mark - Corrupted files, properties

static NSData *FuzzSeedFile(VibeFuzzRandom *random) {
    static NSArray<NSString *> *files;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        files = @[
            @"[ti:A]\n[ar:B]\n[offset:+120]\n[00:01.00]one\n[00:02.50][00:40.00]<00:02.50>Come <00:03.00>home<00:03.50>\n[00:05]\n",
            @"[00:10][00:30]<00:10.00>Come <00:10.50>home<00:11.00>\r\n[00:20.000]x\r\n",
            @"Plain line\n\n[Chorus]\nAnother\n",
            @"{\"t\":0,\"c\":[{\"tx\":\"A\"}]}\n[1000,1500](1000,500,0)Come (1500,1000,0)home\n[4000,900](4000,900,0)(Hey)\n",
            @"[ti:A]\n[1000,1500]Come (1000,500)home(1500,1000)\n[9000,900]((9000,100)Hey(9100,300))(9400,500)\n",
            @"<?xml version=\"1.0\"?><QrcInfos><Lyric_1 LyricContent=\"[1000,500]a &amp; b(1000,500)\n\"/></QrcInfos>",
            @"[id:$0]\n[1000,1500]<0,500,0>Come <500,1000,0>home\n[9000,900]<0,900,0>x\n",
            @"[4]Come (1000,500)home(1500,1000)\n[7](x)(1200,300)\n",
            @"[type:LyricifyLines]\n[1000,2000]Come home\n[9000,9500]x\n",
            @"1\n00:00:01,000 --> 00:00:02,000\n<i>Come</i> home\nstay\n\n2\n00:00:09,500 --> 00:00:10,000\n{\\an8}x &lt;\n",
            @"WEBVTT\n\nNOTE a\n\n00:01.000 --> 00:02.000 align:start\n<v Ann>Come <00:01.500>home\n\n1:00:09.000 --> 1:00:10.000\ny\n",
            @"<?xml version=\"1.0\" encoding=\"utf-8\"?><tt xmlns:ttm=\"m\"><body><div><p begin=\"1s\" end=\"2.5\">\n <span begin=\"1s\" end=\"00:01.5\">Come</span> <span begin=\"1500ms\">home</span><span ttm:role=\"x-bg\">(o)</span></p><p>z</p></div></body></tt>",
            @"[123:45:67]long<123:46:00>word\n[length:03:45]\n[00:00]<00:00>a<00:01>b<00:02>c<00:03>\n",
        ];
    });
    static const NSStringEncoding encodings[] = {NSUTF8StringEncoding, NSUTF16LittleEndianStringEncoding,
                                                 NSUTF16StringEncoding, NSUTF32StringEncoding,
                                                 NSWindowsCP1252StringEncoding};
    NSString *file = files[VibeFuzzBelow(random, files.count)];
    return [file dataUsingEncoding:encodings[VibeFuzzBelow(random, sizeof encodings / sizeof *encodings)]];
}

static NSData *FuzzMutated(NSData *data, VibeFuzzRandom *random) {
    static const char *const tokens[] = {"[", "]", "<", ">", ":", ".", "[00:00]", "<00:00.00>", "[offset:",
                                         "999999999", "[99999999:59.999]", "\n", "\r", "\xC3", "\xFF\xFE", "[ti:", "[1000,500]", "(1000,500,0)", ",", "(1000,500)", "<0,500,0>", "-->",
                                         "00:00:01,000 --> 00:00:02,000\n", "WEBVTT", "<p begin=\"1s\">", "</p>", "<tt>", "&", ";", "\"",
                                         "\x1B$B", "\xE0\xE5\xE8", "\x00",
                                         "-", "+"};
    NSMutableData *bytes = [data mutableCopy];
    NSUInteger edits = 1 + VibeFuzzBelow(random, 8);
    for (NSUInteger edit = 0; edit < edits; edit++) {
        NSUInteger at = bytes.length ? VibeFuzzBelow(random, bytes.length) : 0;
        switch (VibeFuzzBelow(random, 5)) {
            case 0:
                if (bytes.length) {
                    ((uint8_t *)bytes.mutableBytes)[at] ^= (uint8_t)(1 << VibeFuzzBelow(random, 8));
                }
                break;
            case 1:
                if (bytes.length) {
                    NSUInteger cut = VibeFuzzBelow(random, 8);
                    [bytes replaceBytesInRange:NSMakeRange(at, MIN(bytes.length - at, cut)) withBytes:NULL length:0];
                }
                break;
            case 2: {
                const char *token = tokens[VibeFuzzBelow(random, sizeof tokens / sizeof *tokens)];
                [bytes replaceBytesInRange:NSMakeRange(at, 0) withBytes:token length:strlen(token)];
                break;
            }
            case 3:
                bytes.length = at;
                break;
            default: {
                // TRAP: draw before MIN, which may evaluate an argument twice.
                NSUInteger span = VibeFuzzBelow(random, 40);
                NSRange copied = NSMakeRange(at, MIN(bytes.length - at, span));
                NSData *slice = [bytes subdataWithRange:copied];
                [bytes replaceBytesInRange:NSMakeRange(VibeFuzzBelow(random, bytes.length + 1), 0)
                                 withBytes:slice.bytes length:slice.length];
                break;
            }
        }
    }
    return bytes;
}

- (void)testMutatedFilesKeepEveryProperty {
    for (NSUInteger round = 0; round < 10000; round++) {
        @autoreleasepool {
            uint64_t seed = _baseSeed + round;
            VibeFuzzRandom random = {seed};
            NSData *data = FuzzMutated(FuzzSeedFile(&random), &random);
            VibeLyrics *lyrics = [VibeLyricsReader lyricsFromData:data];
            if (!lyrics) {
                continue;
            }
            XCTAssertGreaterThan(lyrics.lines.count, 0u, @"seed %llu", seed);
            XCTAssertLessThanOrEqual(lyrics.lines.count, VibeLyricsMaxLines, @"seed %llu", seed);
            for (NSUInteger index = 0; index < lyrics.lines.count; index++) {
                VibeLyricsLine *line = lyrics.lines[index];
                XCTAssertLessThanOrEqual(line.text.length, VibeLyricsMaxLineLength, @"seed %llu", seed);
                XCTAssertEqual(lyrics.synced, !isnan(line.time), @"seed %llu", seed);
                if (index > 0 && lyrics.synced) {
                    XCTAssertLessThanOrEqual(lyrics.lines[index - 1].time, line.time, @"seed %llu: sorted", seed);
                }
                if (lyrics.synced) {
                    XCTAssertLessThanOrEqual([lyrics lineIndexAtTime:line.time], lyrics.lines.count, @"seed %llu", seed);
                    XCTAssertGreaterThanOrEqual([lyrics lineIndexAtTime:line.time], index, @"seed %llu", seed);
                }
                NSTimeInterval end = [lyrics endOfLineAtIndex:index duration:500];
                XCTAssertFalse(lyrics.synced && end < line.time, @"seed %llu", seed);
                VibeLyricsWords *words = line.words;
                XCTAssertFalse(words && line.text.length == 0, @"seed %llu: a gap has no words", seed);
                BOOL inTurn = [lyrics lightsWordByWordAtIndex:index duration:500];
                for (NSUInteger word = 0; word < words.count; word++) {
                    NSRange range = [words rangeAtIndex:word];
                    XCTAssertLessThanOrEqual(NSMaxRange(range), line.text.length, @"seed %llu", seed);
                    NSTimeInterval start = [lyrics startOfWord:word inLineAtIndex:index];
                    NSTimeInterval wordEnd = [lyrics endOfWord:word inLineAtIndex:index duration:500];
                    if (inTurn) {
                        XCTAssertLessThanOrEqual(start, wordEnd, @"seed %llu", seed);
                        XCTAssertLessThanOrEqual(wordEnd, end, @"seed %llu", seed);
                    }
                }
            }
        }
    }
}

// Bytes with no format at all, bare and inside each wrapper the reader opens.
- (void)testRandomBytesNeverBreakTheReader {
    static const char *const openings[] = {"", "krc1", "\xFF\xFE", "WEBVTT\n", "<tt>", "[1,2]", "\x1B$B",
                                           "<QrcInfos LyricContent=\"", "<?xml encoding=\"big5\"?><tt "};
    for (NSUInteger round = 0; round < 5000; round++) {
        @autoreleasepool {
            uint64_t seed = _baseSeed + round;
            VibeFuzzRandom random = {seed};
            const char *opening = openings[VibeFuzzBelow(&random, sizeof openings / sizeof *openings)];
            NSMutableData *data = [NSMutableData dataWithBytes:opening length:strlen(opening)];
            // Two zeros after UTF-16's mark make it UTF-32's.
            [data increaseLengthBy:opening[0] == '\xFF' && round % 2 ? 2 : 0];
            for (NSUInteger count = VibeFuzzBelow(&random, 300); count > 0; count--) {
                uint8_t byte = (uint8_t)VibeFuzzBelow(&random, 256);
                [data appendBytes:&byte length:1];
            }
            XCTAssertNotNil([VibeLyricsReader textFromData:data] ?: (data.length ? nil : @""), @"seed %llu", seed);
            VibeLyrics *lyrics = [VibeLyricsReader lyricsFromData:data];
            XCTAssertTrue(!lyrics || lyrics.lines.count > 0, @"seed %llu", seed);
        }
    }
}

@end
