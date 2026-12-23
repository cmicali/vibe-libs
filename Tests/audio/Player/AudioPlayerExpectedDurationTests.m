//
//  AudioPlayerExpectedDurationTests.m
//
//  The whole player on the frame-driven pump, playing an MP3 that a server
//  converts while it sends it: no size, no count of its frames, and only the
//  length the app's listing gives.
//

#import "AudioPlayerCodedTestCase.h"

#import "AudioFileFixtures.h"
#import "CloudFileMaterializer.h"
#import "PlaceholderFiles.h"

// 192 kbps at 48 kHz: 576 bytes and 24 ms a frame.
static const NSUInteger kFrameBytes = 576;
static const NSUInteger kSongFrames = 700; // 16.8 s
static const double kSongSeconds = kSongFrames * 0.024;

@interface AudioPlayerExpectedDurationTests : AudioPlayerCodedTestCase
@end

@implementation AudioPlayerExpectedDurationTests {
    NSURL *_song;
    NSData *_bytes;
    CloudFileAvailability *_stream;
    dispatch_semaphore_t _finished;
    NSTimeInterval _settled;
}

- (void)setUp {
    [super setUp];
    _bytes = VibeMP3WithoutVBRHeader((uint32_t)kSongFrames, 48000, ^uint8_t(uint32_t frame) { return 11; });
    XCTAssertEqual(_bytes.length, kSongFrames * kFrameBytes);
    _song = [_temporary URLByAppendingPathComponent:@"converted.mp3"];
    NSURL *part = [PlaceholderFiles remotePlaceholderPartURL:_song];
    XCTAssertTrue([NSFileManager.defaultManager createFileAtPath:_song.path contents:nil
                                                      attributes:@{NSFilePosixPermissions: @0}]);
    XCTAssertTrue([NSFileManager.defaultManager createFileAtPath:part.path contents:nil attributes:nil]);
    CloudFileAvailability *stream = _stream = [[CloudFileAvailability alloc] initWithPartURL:part size:UINT64_MAX];
    dispatch_semaphore_t finished = _finished = dispatch_semaphore_create(0);
    NSString *path = _song.path;
    [CloudFileMaterializer setRemoteRoot:_temporary fetch:^BOOL(NSURL *url, dispatch_block_t onReadable,
                                                                 void (^onCancel)(dispatch_block_t), NSError **error) {
        onCancel(^{ dispatch_semaphore_signal(finished); });
        onReadable();
        dispatch_semaphore_wait(finished, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(VIBE_TEST_GATE_TIMEOUT * NSEC_PER_SEC)));
        return YES;
    } read:^NSData *(NSURL *url, uint64_t offset, uint64_t length, NSError **error) {
        return nil;
    } availability:^CloudFileAvailability *(NSURL *url) {
        return [url.path isEqual:path] ? stream : nil;
    }];
    [self makePlayer];
}

- (void)tearDown {
    [_stream finishWithError:[NSError errorWithDomain:NSCocoaErrorDomain code:NSUserCancelledError userInfo:nil]];
    dispatch_semaphore_signal(_finished);
    [super tearDown];
    [CloudFileMaterializer setRemoteRoot:nil fetch:nil read:nil availability:nil];
}

// Everything up to `seconds` of the song has arrived.
- (void)receiveTo:(double)seconds {
    NSUInteger end = MIN((NSUInteger)(seconds / 0.024) * kFrameBytes, _bytes.length), written = (NSUInteger)_stream.writtenBytes;
    NSFileHandle *part = [NSFileHandle fileHandleForWritingToURL:_stream.partURL error:NULL];
    [part seekToEndOfFile];
    [part writeData:[_bytes subdataWithRange:NSMakeRange(written, end - written)]];
    [part closeFile];
    [_stream noteWrittenBytes:end];
}

- (void)receiveTheRest {
    [self receiveTo:kSongSeconds + 1];
    XCTAssertEqual(rename(_stream.partURL.fileSystemRepresentation, _song.fileSystemRepresentation), 0);
    [_stream noteSize:_bytes.length];
    [_stream finishWithError:nil];
    dispatch_semaphore_signal(_finished);
}

- (void)audioPlayer:(AudioPlayer *)audioPlayer didSettleDurationOfTrack:(id<VibePlayableItem>)track {
    _settled = audioPlayer.duration;
}

// The listing's whole seconds show from the start, with only three seconds
// of the song here, and a seek past those goes where it was asked. The length
// the file turns out to have takes over once the rest arrives, and the song
// ends there.
- (void)testAListedLengthShowsAndSeeksBeforeTheSongArrives {
    [self receiveTo:3];
    [self playTrack:[VibeTestTrack withURL:_song expectedDuration:17]];
    XCTAssertEqual(_player.duration, 17);
    [self render:9600];
    XCTAssertEqual(_player.duration, 17);

    NSUInteger seeks = [self count:@"seek"];
    [_player seekToPosition:12];
    [self settleUntil:^BOOL { return [self count:@"seek"] > seeks; }];
    XCTAssertEqualWithAccuracy(_player.position, 12, 0.001, @"it isn't held to what has arrived");
    XCTAssertEqual([self count:@"finish"], 0u);

    [self receiveTheRest];
    [self render:4800];
    [self settleUntil:^BOOL { return self->_settled > 0; }];
    XCTAssertEqualWithAccuracy(_settled, kSongSeconds, 0.001);
    XCTAssertEqual(_player.duration, _settled);
    XCTAssertEqualWithAccuracy(_player.position, 12.1, 0.001, @"it plays on from the seek");
    [self render:(NSUInteger)((kSongSeconds - 12.1) * kCodedRate) - 4800];
    XCTAssertEqual([self count:@"finish"], 0u, @"not before its end");
    [self render:9600];
    [self settleUntil:^BOOL { return [self count:@"finish"] == 1; }];
    XCTAssertNil(_error);
}

// A listing shorter than the song never ends it: the song plays past that
// length, no crossfade starts there, and the next song comes only at the
// true end.
- (void)testAListedLengthThatIsShortEndsNothingEarly {
    _player.crossfadeMilliseconds = 500;
    [self receiveTo:12];
    [self playTrack:[VibeTestTrack withURL:_song expectedDuration:4]];
    [_player prefetchTrack:[VibeTestTrack withURL:_files[1]]];
    [self settleUntil:^BOOL { return [self onQueue:@"prefetchedFile"] != nil; }];
    [self render:(NSUInteger)(6 * kCodedRate)];
    XCTAssertEqual([self count:@"advance"], 0u);
    XCTAssertEqualWithAccuracy(_player.position, 6, 0.001);
    XCTAssertGreaterThanOrEqual(_player.duration, 6);

    [self receiveTheRest];
    [self render:(NSUInteger)((kSongSeconds - 6 - 1) * kCodedRate)];
    XCTAssertEqual([self count:@"advance"], 0u, @"a second before the end");
    [self render:(NSUInteger)kCodedRate];
    [self settleUntil:^BOOL { return [self count:@"advance"] == 1; }];
    XCTAssertNil(_error);
}

@end
