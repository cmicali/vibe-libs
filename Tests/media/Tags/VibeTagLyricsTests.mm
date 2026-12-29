//
//  VibeTagLyricsTests.mm
//  vibe-libs
//
//  VibeTagLibReadLyrics over real files: each tag's lyrics fields, and an
//  ID3v2 tag's SYLT and USLT frames.
//

#import <XCTest/XCTest.h>

#import "AudioTrackMetadataTagFixtures.h"
#import "TagLibAudioFile.h"
#import "VibeTagLyrics.h"

#include <id3v2tag.h>
#include <mpegfile.h>
#include <synchronizedlyricsframe.h>
#include <unsynchronizedlyricsframe.h>

#import <AVFoundation/AVFoundation.h>

using TagLib::ID3v2::SynchronizedLyricsFrame;
using TagLib::ID3v2::UnsynchronizedLyricsFrame;

@interface VibeTagLyricsTests : XCTestCase
@end

@implementation VibeTagLyricsTests {
    NSURL *_dir;
}

- (void)setUp {
    _dir = VibeTagFixtureDirectory();
}

- (void)tearDown {
    [NSFileManager.defaultManager removeItemAtURL:_dir error:NULL];
}

- (NSString *)mp3 {
    NSURL *url = [_dir URLByAppendingPathComponent:@"song.mp3"];
    XCTAssertTrue([VibeMP3WithInfoFrame(38, NO) writeToURL:url atomically:YES]);
    return url.path;
}

- (NSString *)write:(NSString *)name codec:(AudioFormatID)codec {
    NSURL *url = [_dir URLByAppendingPathComponent:name];
    XCTAssertNotNil(VibeTagFixtureEncode(url, codec));
    return url.path;
}

- (NSArray<NSString *> *)lyricsOf:(NSString *)path {
    NSArray<NSData *> *found = VibeTagLibReadLyrics(path, 1 << 20);
    XCTAssertNotNil(found);
    NSMutableArray *texts = [NSMutableArray array];
    for (NSData *data in found) {
        [texts addObject:[[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] ?: (id)data];
    }
    return texts;
}

- (void)save:(NSString *)path properties:(NSDictionary<NSString *, NSString *> *)fields {
    TagLibAudioFile ref(path.fileSystemRepresentation, false, nil, 0, true);
    TagLib::PropertyMap map;
    for (NSString *key in fields) {
        map.insert(VibeTagString(key), TagLib::StringList(VibeTagString(fields[key])));
    }
    ref.file()->setProperties(map);
    XCTAssertTrue(ref.file()->save());
}

- (void)testVorbisCommentsInAFLAC {
    NSString *path = [self write:@"song.flac" codec:kAudioFormatFLAC];
    XCTAssertEqualObjects([self lyricsOf:path], @[]);
    [self save:path properties:@{@"UNSYNCEDLYRICS": @"Plain été", @"LYRICS": @"[00:01.00]春", @"SYNCEDLYRICS": @"[00:02.00]b",
                                 @"LYRICIST": @"Someone"}];
    XCTAssertEqualObjects([self lyricsOf:path], (@[@"[00:02.00]b", @"[00:01.00]春", @"Plain été"]));
}

- (void)testAnM4AOfEitherCodec {
    for (NSNumber *codec in @[@(kAudioFormatMPEG4AAC), @(kAudioFormatAppleLossless)]) {
        NSString *path = [self write:@"song.m4a" codec:codec.unsignedIntValue];
        [self save:path properties:@{@"LYRICS": @"Come\nhome 春"}];
        XCTAssertEqualObjects([self lyricsOf:path], @[@"Come\nhome 春"]);
    }
}

- (void)testAnMP3sUSLTFrames {
    NSString *path = [self mp3];
    {
        TagLib::MPEG::File file(path.fileSystemRepresentation, false);
        auto *blank = new UnsynchronizedLyricsFrame(TagLib::String::UTF8);
        blank->setText(" \n");
        auto *unicode = new UnsynchronizedLyricsFrame(TagLib::String::UTF16);
        unicode->setText(VibeTagString(@"Come 春"));
        file.ID3v2Tag(true)->addFrame(blank);
        file.ID3v2Tag()->addFrame(unicode);
        XCTAssertTrue(file.save());
    }
    XCTAssertEqualObjects([self lyricsOf:path], @[@"Come 春"]);
}

// Many taggers mark a frame Latin-1 and write the system's encoding in it.
- (void)testALatin1FrameGivesItsOwnBytes {
    NSString *path = [self mp3];
    NSMutableData *body = [NSMutableData dataWithBytes:"\0eng\0" length:5];
    NSData *gbk = [NSData dataWithBytes:"\xB4\xBA\xCC\xEC" length:4];
    [body appendData:gbk];
    NSMutableData *file = [VibeID3v2Tag(3, 0, VibeID3v2Frame("USLT", 3, (uint32_t)body.length, 0, body)) mutableCopy];
    [file appendData:[NSData dataWithContentsOfFile:path]];
    XCTAssertTrue([file writeToFile:path atomically:YES]);
    XCTAssertEqualObjects(VibeTagLibReadLyrics(path, 1 << 20).firstObject, gbk, @"before TagLib's Latin-1 reading of it");
}

- (NSString *)mp3WithSYLT:(NSArray<NSArray *> *)entries
                   format:(SynchronizedLyricsFrame::TimestampFormat)format
                     type:(SynchronizedLyricsFrame::Type)type {
    NSString *path = [self mp3];
    TagLib::MPEG::File file(path.fileSystemRepresentation, false);
    auto *frame = new SynchronizedLyricsFrame(TagLib::String::UTF16);
    frame->setTimestampFormat(format);
    frame->setType(type);
    frame->setDescription("d");
    SynchronizedLyricsFrame::SynchedTextList list;
    for (NSArray *entry in entries) {
        list.append(SynchronizedLyricsFrame::SynchedText([entry[0] unsignedIntValue], VibeTagString(entry[1])));
    }
    frame->setSynchedText(list);
    file.ID3v2Tag(true)->addFrame(frame);
    auto *plain = new UnsynchronizedLyricsFrame(TagLib::String::UTF8);
    plain->setText("plain");
    file.ID3v2Tag()->addFrame(plain);
    XCTAssertTrue(file.save());
    return path;
}

- (void)testSYLTSyllablesComeAsLRCWithWordTimes {
    NSString *path = [self mp3WithSYLT:@[@[@1000, @"Come "], @[@1500, @"home"], @[@2500, @"\n春"], @[@61005, @"x"], @[@62000, @"\n"]]
                                format:SynchronizedLyricsFrame::AbsoluteMilliseconds type:SynchronizedLyricsFrame::Lyrics];
    XCTAssertEqualObjects([self lyricsOf:path].firstObject,
                          @"[00:01.000]<00:01.000>Come <00:01.500>home<00:02.500>\n[00:02.500]<00:02.500>春<01:01.005>x<01:02.000>\n");
    XCTAssertEqualObjects([self lyricsOf:path].lastObject, @"plain");
}

- (void)testSYLTWithNoBreaksHasALineInEachEntry {
    NSString *path = [self mp3WithSYLT:@[@[@1000, @"Come home"], @[@2500, @""], @[@9000, @"Again"]]
                                format:SynchronizedLyricsFrame::AbsoluteMilliseconds type:SynchronizedLyricsFrame::Lyrics];
    XCTAssertEqualObjects([self lyricsOf:path].firstObject, @"[00:01.000]Come home\n[00:02.500]\n[00:09.000]Again\n");
}

- (void)testSYLTOfChordsOrInMPEGFramesIsLeftOut {
    XCTAssertEqualObjects(([self lyricsOf:[self mp3WithSYLT:@[@[@1, @"Am"]] format:SynchronizedLyricsFrame::AbsoluteMilliseconds
                                                       type:SynchronizedLyricsFrame::Chord]]), @[@"plain"]);
    XCTAssertEqualObjects(([self lyricsOf:[self mp3WithSYLT:@[@[@1, @"a"]] format:SynchronizedLyricsFrame::AbsoluteMpegFrames
                                                       type:SynchronizedLyricsFrame::Lyrics]]), @[@"plain"]);
}

- (void)testATextOverTheCapIsLeftOut {
    NSString *path = [self write:@"song.flac" codec:kAudioFormatFLAC];
    [self save:path properties:@{@"LYRICS": @"12345"}];
    XCTAssertEqual(VibeTagLibReadLyrics(path, 5).count, 1u);
    XCTAssertEqual(VibeTagLibReadLyrics(path, 4).count, 0u);
}

- (void)testAFileNoParserTakesIsAFailure {
    NSString *path = [_dir URLByAppendingPathComponent:@"song.txt"].path;
    XCTAssertTrue([@"text" writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:NULL]);
    XCTAssertNil(VibeTagLibReadLyrics(path, 100));
}

@end
