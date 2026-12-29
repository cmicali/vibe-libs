//
//  VibeLyricsEncodingTests.m
//
//  A song in each encoding the reader guesses, an ambiguous sample, and the
//  Unicode checks and fallbacks it shares with the playlist readers.
//

#import <XCTest/XCTest.h>

#import "VibeLyrics.h"
#import "VibeLyricsReader.h"

static NSStringEncoding CFEncoding(CFStringEncoding encoding) {
    return CFStringConvertEncodingToNSStringEncoding(encoding);
}

static NSArray<NSNumber *> *Candidates(void) {
    return @[@(CFEncoding(kCFStringEncodingGB_18030_2000)), @(NSShiftJISStringEncoding),
             @(CFEncoding(kCFStringEncodingBig5)), @(CFEncoding(kCFStringEncodingEUC_KR)),
             @(NSWindowsCP1252StringEncoding)];
}

@interface VibeLyricsEncodingTests : XCTestCase
@end

@implementation VibeLyricsEncodingTests

- (void)assertSong:(NSString *)song readsIn:(NSStringEncoding)encoding {
    NSData *data = [song dataUsingEncoding:encoding allowLossyConversion:NO];
    XCTAssertNotNil(data);
    XCTAssertNil([[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding], @"the test needs bytes UTF-8 refuses");
    XCTAssertEqualObjects([VibeLyricsReader textFromData:data], song);
    VibeLyrics *lyrics = [VibeLyricsReader lyricsFromData:data];
    XCTAssertEqual(lyrics.lines.count, 3u);
    XCTAssertEqualObjects(lyrics.title, [song substringWithRange:NSMakeRange(4, [song rangeOfString:@"]"].location - 4)]);
}

- (void)testASongInGB18030 {
    [self assertSong:@"[ti:春天的歌]\n[00:01.00]春天来了花儿开放\n[00:05.00]我们一起唱歌跳舞\n[00:09.00]阳光照在小河上面\n"
             readsIn:CFEncoding(kCFStringEncodingGB_18030_2000)];
}

- (void)testASongInShiftJIS {
    [self assertSong:@"[ti:春の歌]\n[00:01.00]さくらの花が咲いている\n[00:05.00]みんなで一緒に歌おう\n[00:09.00]青い空と白い雲\n"
             readsIn:NSShiftJISStringEncoding];
}

- (void)testASongInBig5 {
    [self assertSong:@"[ti:春天的歌]\n[00:01.00]春天來了花兒開放\n[00:05.00]我們一起唱歌跳舞\n[00:09.00]陽光照在小河上面\n"
             readsIn:CFEncoding(kCFStringEncodingBig5)];
}

- (void)testASongInEUCKR {
    [self assertSong:@"[ti:봄 노래]\n[00:01.00]봄이 오면 꽃이 피어요\n[00:05.00]우리 함께 노래해요\n[00:09.00]파란 하늘 하얀 구름\n"
             readsIn:CFEncoding(kCFStringEncodingEUC_KR)];
}

- (void)testASongInWindows1252 {
    [self assertSong:@"[ti:Café]\n[00:01.00]Déjà vu – naïve “quotes”\n[00:05.00]Ça va très bien\n[00:09.00]Über alles\n"
             readsIn:NSWindowsCP1252StringEncoding];
}

- (void)testUnicodeComesFirst {
    NSString *song = @"[ti:春]\n[00:01]春天\n[00:02]b\n[00:03]c\n";
    for (NSNumber *encoding in @[@(NSUTF8StringEncoding), @(NSUTF16StringEncoding), @(NSUTF16LittleEndianStringEncoding),
                                 @(NSUTF16BigEndianStringEncoding)]) {
        NSData *data = [song dataUsingEncoding:encoding.unsignedIntegerValue];
        XCTAssertEqualObjects([VibeLyricsReader textFromData:data], song, @"encoding %@", encoding);
    }
    NSMutableData *bom = [NSMutableData dataWithBytes:"\xEF\xBB\xBF" length:3];
    [bom appendData:[song dataUsingEncoding:NSUTF8StringEncoding]];
    XCTAssertEqualObjects([VibeLyricsReader textFromData:bom], song);
}

// Every candidate reads these bytes without loss, so the guess is whichever
// Foundation picks. It must still be one that gives the bytes back.
- (void)testAnAmbiguousSampleReadsAsOneLosslessCandidate {
    const uint8_t bytes[] = {'[', '0', '0', ':', '0', '1', ']', 0xB0, 0xA1, 0xB0, 0xA2};
    NSData *data = [NSData dataWithBytes:bytes length:sizeof bytes];
    NSMutableSet<NSString *> *readings = [NSMutableSet set];
    for (NSNumber *encoding in Candidates()) {
        NSString *text = [[NSString alloc] initWithData:data encoding:encoding.unsignedIntegerValue];
        if ([[text dataUsingEncoding:encoding.unsignedIntegerValue allowLossyConversion:NO] isEqualToData:data]) {
            [readings addObject:text];
        }
    }
    XCTAssertGreaterThan(readings.count, 1u, @"the sample must be ambiguous");
    NSString *text = [VibeLyricsReader textFromData:data];
    XCTAssertTrue([readings containsObject:text], @"%@", text);
    XCTAssertEqual([VibeLyricsReader lyricsFromData:data].lines.count, 1u);
}

// Windows-1252 leaves most of these undefined, so no reading is the right one.
// The file must still read, with its line time.
- (void)testBytesInNoLikelyEncodingStillRead {
    const uint8_t bytes[] = {'[', '0', '0', ':', '0', '1', ']', 0x81, 0x8D, 0x8F, 0x90, 0x9D, 0xFF};
    NSData *data = [NSData dataWithBytes:bytes length:sizeof bytes];
    XCTAssertNotNil([VibeLyricsReader textFromData:data]);
    XCTAssertEqualObjects([[VibeLyricsReader lyricsFromData:data].lines valueForKey:@"time"], @[@1]);
}

// Songs whose bytes Foundation's guess gets right alone, and the ones it takes
// for another script: KOI8-R, DOS Cyrillic, and Hebrew.
- (void)testASongInEachOlderEncoding {
    NSString *russian = @"[ti:Дорога]\n[00:01.00]Выхожу один я на дорогу\n[00:05.00]Сквозь туман кремнистый путь блестит\n[00:09.00]Ночь тиха\n";
    NSString *polish = @"[ti:Pieśń]\n[00:01.00]Litwo ojczyzno moja ty jesteś jak zdrowie\n[00:05.00]Ile cię trzeba cenić\n[00:09.00]Kto cię stracił\n";
    [self assertSong:russian readsIn:CFEncoding(kCFStringEncodingWindowsCyrillic)];
    [self assertSong:russian readsIn:CFEncoding(kCFStringEncodingKOI8_R)];
    [self assertSong:russian readsIn:CFEncoding(kCFStringEncodingDOSRussian)];
    [self assertSong:russian readsIn:CFEncoding(kCFStringEncodingISOLatinCyrillic)];
    [self assertSong:@"[ti:Пісня]\n[00:01.00]Реве та стогне Дніпр широкий\n[00:05.00]Сердитий вітер завива\n[00:09.00]Горами хвилю підійма\n"
             readsIn:CFEncoding(kCFStringEncodingWindowsCyrillic)];
    [self assertSong:polish readsIn:CFEncoding(kCFStringEncodingWindowsLatin2)];
    [self assertSong:polish readsIn:CFEncoding(kCFStringEncodingISOLatin2)];
    [self assertSong:@"[ti:Ύμνος]\n[00:01.00]Σε γνωρίζω από την κόψη\n[00:05.00]του σπαθιού την τρομερή\n[00:09.00]με βια μετράει τη γη\n"
             readsIn:CFEncoding(kCFStringEncodingWindowsGreek)];
    [self assertSong:@"[ti:Marş]\n[00:01.00]Korkma sönmez bu şafaklarda\n[00:05.00]Sönmeden yurdumun üstünde\n[00:09.00]milletimin yıldızıdır\n"
             readsIn:CFEncoding(kCFStringEncodingWindowsLatin5)];
    [self assertSong:@"[ti:התקווה]\n[00:01.00]כל עוד בלבב פנימה\n[00:05.00]נפש יהודי הומיה\n[00:09.00]עין לציון צופיה\n"
             readsIn:CFEncoding(kCFStringEncodingWindowsHebrew)];
    [self assertSong:@"[ti:قفا]\n[00:01.00]قفا نبك من ذكرى حبيب ومنزل\n[00:05.00]بسقط اللوى بين الدخول\n[00:09.00]فتوضح فالمقراة\n"
             readsIn:CFEncoding(kCFStringEncodingWindowsArabic)];
    [self assertSong:@"[ti:เพลง]\n[00:01.00]ประเทศไทยรวมเลือดเนื้อ\n[00:05.00]เป็นประชารัฐ\n[00:09.00]อยู่ดำรงคงไว้ได้\n"
             readsIn:CFEncoding(kCFStringEncodingDOSThai)];
    [self assertSong:@"[ti:春の歌]\n[00:01.00]さくらの花が咲いている\n[00:05.00]みんなで一緒に歌おう\n[00:09.00]青い空と白い雲\n"
             readsIn:NSJapaneseEUCStringEncoding];
}

// Accents in Latin text are never taken for Hebrew or Cyrillic letters.
- (void)testShortWesternLinesStayWestern {
    for (NSString *line in @[@"é", @"Für Elise", @"Señorita", @"à la folie", @"Ça été", @"Déjà vu", @"¿Dónde estás?", @"El Niño"]) {
        NSString *song = [NSString stringWithFormat:@"[00:01.00]%@\n", line];
        XCTAssertEqualObjects([VibeLyricsReader textFromData:[song dataUsingEncoding:NSWindowsCP1252StringEncoding]], song);
    }
}

- (void)testISO2022JPReads {
    NSString *song = @"[00:01.00]さくらの花\n";
    XCTAssertEqualObjects([VibeLyricsReader textFromData:[song dataUsingEncoding:NSISO2022JPStringEncoding]], song);
}

- (void)testUTF32ReadsWithItsMark {
    NSString *song = @"[00:01.00]春 é 🎤\n";
    for (NSNumber *encoding in @[@(NSUTF32LittleEndianStringEncoding), @(NSUTF32BigEndianStringEncoding)]) {
        NSData *data = [[@"\uFEFF" stringByAppendingString:song] dataUsingEncoding:encoding.unsignedIntegerValue];
        XCTAssertEqualObjects([VibeLyricsReader textFromData:data], song);
    }
}

// A cut or damaged byte costs its own character, not the whole file.
- (void)testUTF8WithADamagedByteKeepsTheRest {
    NSMutableData *data = [[@"[00:01]春天来了花儿开放鸟儿唱\n[00:02]" dataUsingEncoding:NSUTF8StringEncoding] mutableCopy];
    [data appendBytes:"a\xFF" "b\n[00:03]c\xE6\x98" length:14];
    XCTAssertEqualObjects([[VibeLyricsReader lyricsFromData:data].lines valueForKey:@"text"],
                          (@[@"春天来了花儿开放鸟儿唱", @"a\uFFFDb", @"c\uFFFD"]));
}

- (void)testAnXMLDeclarationNamesItsEncoding {
    NSString *file = @"<?xml version=\"1.0\" encoding=\"windows-1251\"?><tt><body><p begin=\"1s\">Да</p></body></tt>";
    VibeLyrics *lyrics = [VibeLyricsReader lyricsFromData:
        [file dataUsingEncoding:CFEncoding(kCFStringEncodingWindowsCyrillic)]];
    XCTAssertEqualObjects(lyrics.lines.firstObject.text, @"Да", @"too short to guess");
    // The file was saved again as UTF-8, and the declaration left behind.
    lyrics = [VibeLyricsReader lyricsFromData:[file dataUsingEncoding:NSUTF8StringEncoding]];
    XCTAssertEqualObjects(lyrics.lines.firstObject.text, @"Да");
}

- (void)testSRTInWindowsCyrillicReads {
    NSData *data = [@"1\n00:00:01,000 --> 00:00:02,000\nВыхожу один я на дорогу\n"
        dataUsingEncoding:CFEncoding(kCFStringEncodingWindowsCyrillic)];
    XCTAssertEqualObjects([VibeLyricsReader lyricsFromData:data].lines.firstObject.text, @"Выхожу один я на дорогу");
}

@end
