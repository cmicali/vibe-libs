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

// No candidate takes these bytes, so the playlist fallbacks do: Windows-1252
// leaves 0x81 undefined, and Latin-1 takes every byte.
- (void)testWithNoClearChoiceTheFallbacksRead {
    const uint8_t bytes[] = {'[', '0', '0', ':', '0', '1', ']', 0x81, 0x8D, 0x8F, 0x90, 0x9D, 0xFF};
    NSData *data = [NSData dataWithBytes:bytes length:sizeof bytes];
    XCTAssertEqualObjects([VibeLyricsReader textFromData:data],
                          [[NSString alloc] initWithData:data encoding:NSISOLatin1StringEncoding]);
}

@end
