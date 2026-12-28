//
//  AudioPlayerDoPTests.m
//
//  DSD sent as DoP by the whole player on the frame-driven pump: the bits that
//  leave the bus are the file's own, whatever the volume, the gain, a pause, a
//  seek, or a splice does.
//

#import "AudioPlayerCodedTestCase.h"
#import "AudioPlayer+BitPerfect.h"
#import "DSFFixtures.h"
#import "VibeDoP.h"

#import <objc/runtime.h>

static const double kDoPRate = 176400;
static const NSUInteger kDoPFrames = 44100; // a quarter second

@interface AudioPlayer (DoPTests)
- (BOOL)rebindOutputOnQueueToDevice:(AudioDeviceID)deviceID;
- (void)prepareOutputOnQueueForFile:(AudioFileHandle *)file;
- (void)setMasterBusFormatOnQueue:(AVAudioFormat *)format;
@end

@interface AudioPlayerDoPTests : AudioPlayerCodedTestCase
@end

@implementation AudioPlayerDoPTests {
    NSURL *_dsf[4]; // 1 and 2 stereo, 3 mono
    NSData *_bits[4]; // each frame's 16 bits, the channels in turn
}

- (void)setUp {
    [super setUp];
    for (NSUInteger i = 1; i <= 3; i++) {
        uint32_t channels = i == 3 ? 1 : 2;
        NSData *data = VibeDSFFile(channels, 1, NO, kDoPFrames * 16, VibeDSFSine(500.0 * i, 0.5), nil);
        _dsf[i] = [_temporary URLByAppendingPathComponent:[NSString stringWithFormat:@"dsd%lu.dsf", (unsigned long)i]];
        XCTAssertTrue([data writeToURL:_dsf[i] atomically:NO]);
        AudioFileHandle *file = [[AudioFileHandle alloc] initForReading:_dsf[i] error:NULL];
        file.deliversDoP = YES;
        XCTAssertEqual(file.processingFormat.sampleRate, kDoPRate);
        XCTAssertEqual(file.length, (AVAudioFramePosition)kDoPFrames);
        AVAudioPCMBuffer *buffer = [[AVAudioPCMBuffer alloc] initWithPCMFormat:file.processingFormat frameCapacity:kDoPFrames];
        XCTAssertTrue([file readIntoBuffer:buffer frameCount:kDoPFrames error:NULL]);
        XCTAssertEqual(buffer.frameLength, kDoPFrames);
        NSMutableData *bits = [NSMutableData data];
        for (NSUInteger f = 0; f < kDoPFrames; f++) {
            for (uint32_t c = 0; c < channels; c++) {
                int32_t value = VibeDoPBits(buffer.floatChannelData[c][f]);
                XCTAssertGreaterThanOrEqual(value, 0);
                [bits appendBytes:&value length:sizeof(value)];
            }
        }
        _bits[i] = bits;
    }
}

- (void)makePlayerAt:(double)rate dop:(BOOL)dop {
    [_player debugShutdown];
    [_events removeAllObjects];
    _capture = [NSMutableData data];
    AVAudioFormat *format = [[AVAudioFormat alloc] initStandardFormatWithSampleRate:rate channels:2];
    _player = [[AudioPlayer alloc] initForManualRendering:format enableFX:NO automatic:NO delegate:self];
    [self settleUntil:^BOOL { return [self count:@"init"] == 1; }];
    [_player setBitPerfectOutput:YES exclusiveOutput:NO enableFX:NO allowAnyDevice:NO];
    _player.dopOutput = dop;
    XCTAssertEqual(_player.dopOutput, dop);
}

- (BOOL)busCarriesDoP {
    return [_player.bitPerfectReportDictionary[@"dop"] boolValue];
}

// Every captured frame is DoP, its marker following the last frame's. The bits
// come back, silence left out when `silence` is NO.
- (NSData *)capturedBitsWithSilence:(BOOL)silence {
    NSMutableData *bits = [NSMutableData data];
    int32_t last = 0;
    for (NSUInteger i = 0; i < self.capturedFrames; i++) {
        const float *frame = [self frame:i];
        int32_t value[2] = {VibeDoPBits(frame[0]), VibeDoPBits(frame[1])};
        if (value[0] < 0 || value[1] < 0) {
            XCTFail(@"frame %lu is not DoP: %.9g, %.9g", (unsigned long)i, frame[0], frame[1]);
            return nil;
        }
        int32_t marker = (int32_t)(frame[0] * 8388608.0f) >> 16 & 0xFF;
        XCTAssertEqual((int32_t)(frame[1] * 8388608.0f) >> 16 & 0xFF, marker);
        XCTAssertEqual(marker, i ? 0xFF - last : marker, @"frame %lu", (unsigned long)i);
        last = marker;
        if (silence || value[0] != kVibeDoPSilence || value[1] != kVibeDoPSilence) {
            [bits appendBytes:value length:sizeof(value)];
        }
    }
    return bits;
}

- (NSData *)bitsOf:(NSUInteger)file from:(NSUInteger)first count:(NSUInteger)count {
    return [_bits[file] subdataWithRange:NSMakeRange(first * 8, count * 8)];
}

- (void)assertCaptureContains:(NSData *)expected in:(NSString *)when {
    NSData *all = [self capturedBitsWithSilence:YES];
    XCTAssertTrue(all && [all rangeOfData:expected options:0 range:NSMakeRange(0, all.length)].location != NSNotFound, @"%@", when);
}

- (void)testTheBitsLeaveUnchangedAtAnyVolumeAndGain {
    [self makePlayerAt:kDoPRate dop:YES];
    _player.volume = 0.3f;
    [self playTrack:[VibeTestTrack withURL:_dsf[1] fileGain:0.5f dsdFileGain:2]];
    XCTAssertTrue(self.busCarriesDoP);
    // The slider scales nothing, so the report does not say it does.
    XCTAssertEqualObjects(_player.bitPerfectReportDictionary[@"playerVolume"], @1);
    _player.volume = 0.2f;
    [_player runSyncOnQueue:^{}];
    XCTAssertEqualObjects(_player.bitPerfectReportDictionary[@"playerVolume"], @1);
    XCTAssertEqual(_player.currentFileGain, 1.0f);
    XCTAssertEqualWithAccuracy(_player.duration, 0.25, 1e-9);
    [self render:kDoPFrames + 4096];
    [self assertCaptureContains:_bits[1] in:@"the whole file"];
}

- (void)testASpliceASeekAndAPauseKeepTheStream {
    [self makePlayerAt:kDoPRate dop:YES];
    [self playTrack:[VibeTestTrack withURL:_dsf[1]]];
    [self queueTrack:[VibeTestTrack withURL:_dsf[2]]];
    [self render:2 * kDoPFrames + 4096];
    NSMutableData *both = [_bits[1] mutableCopy];
    [both appendData:_bits[2]];
    [self assertCaptureContains:both in:@"a gapless splice"];

    [self makePlayerAt:kDoPRate dop:YES];
    [self playTrack:[VibeTestTrack withURL:_dsf[1]]];
    [self render:5000];
    [_player seekToPosition:0.125];
    [self settleUntil:^BOOL { return [self count:@"seek"] == 1; }];
    [self render:4096];
    [_player pause];
    [self settleUntil:^BOOL { return [self count:@"pause"] == 1; }];
    [self render:1024];
    [self assertCaptureContains:[self bitsOf:1 from:0 count:4900] in:@"before the seek"];
    [self assertCaptureContains:[self bitsOf:1 from:kDoPFrames / 2 count:4000] in:@"after the seek"];
}

- (void)testPCMAndMonoDSDPlayAsBefore {
    [self makePlayerAt:kDoPRate dop:YES];
    [self playTrack:[VibeTestTrack withURL:_dsf[1]]];
    [self render:4096];
    [self capturedBitsWithSilence:YES];
    for (NSURL *url in @[_files[1], _dsf[3]]) {
        [self playTrack:[VibeTestTrack withURL:url]];
        XCTAssertFalse(self.busCarriesDoP);
        [_capture setLength:0];
        [self render:8192];
        NSUInteger marked = 0, sounding = 0;
        for (NSUInteger i = 0; i < self.capturedFrames; i++) {
            marked += VibeDoPBits([self frame:i][0]) >= 0;
            sounding += [self frame:i][0] != 0;
        }
        XCTAssertGreaterThan(sounding, 4000u);
        XCTAssertLessThan(marked, 200u, @"%@ is not DoP", url.lastPathComponent);
    }
}

// A DSD file and a PCM one never splice under DoP, whatever their formats.
- (void)testPCMNeverSplicesOntoDoP {
    AVAudioFormat *format = [[AVAudioFormat alloc] initStandardFormatWithSampleRate:kDoPRate channels:2];
    AVAudioPCMBuffer *buffer = [[AVAudioPCMBuffer alloc] initWithPCMFormat:format frameCapacity:4096];
    buffer.frameLength = 4096;
    NSURL *pcm = [_temporary URLByAppendingPathComponent:@"same-rate.wav"];
    XCTAssertNotNil(VibeWriteFixture(pcm, buffer, NULL));
    for (NSNumber *dsdFirst in @[@YES, @NO]) {
        [self makePlayerAt:kDoPRate dop:YES];
        [self playTrack:[VibeTestTrack withURL:dsdFirst.boolValue ? _dsf[1] : pcm]];
        [_player prefetchTrack:[VibeTestTrack withURL:dsdFirst.boolValue ? pcm : _dsf[1]]];
        [self settleUntil:^BOOL { return [self->_player.debugRenderCounts[@"prefetched"] boolValue]; }];
        XCTAssertNil([self onQueue:@"successorTrack"]);
    }
}

- (void)testTheSwitchMovesThePlayingTrackInPlace {
    [self makePlayerAt:kDoPRate dop:NO];
    [self playTrack:[VibeTestTrack withURL:_dsf[1]]];
    [self render:8192];
    XCTAssertFalse(self.busCarriesDoP);
    AudioFileHandle *before = [self onQueue:@"file"];
    _player.dopOutput = YES;
    [self settleUntil:^BOOL { return [self count:@"start"] == 2; }];
    XCTAssertTrue(self.busCarriesDoP);
    // A decoder may still be reading the old handle, so that one is left as it was.
    XCTAssertNotEqual([self onQueue:@"file"], before);
    XCTAssertFalse(before.deliversDoP);
    XCTAssertEqualWithAccuracy(_player.position, 8192 / kDoPRate, 0.002);
    [_capture setLength:0];
    [self render:4096];
    [self assertCaptureContains:[self bitsOf:1 from:8600 count:3000] in:@"after the switch"];
    before = [self onQueue:@"file"];
    [_player pause];
    [self settleUntil:^BOOL { return [self count:@"pause"] == 1; }];
    [_player setBitPerfectOutput:NO exclusiveOutput:NO enableFX:NO allowAnyDevice:NO];
    [self settleUntil:^BOOL { return [self count:@"start"] == 3; }];
    XCTAssertFalse(self.busCarriesDoP);
    XCTAssertTrue(before.deliversDoP);
    XCTAssertEqual([[self onQueue:@"state"] integerValue], VibePlayerStatePaused);
}

// A device can offer 24 bits at the rate and then not take them. The file
// plays as PCM, at a play and when the device changes under it.
- (void)testAnOutputThatDoesNotCarryDoPGetsPCM {
    __block _Atomic bool carries = false;
    Method method = class_getInstanceMethod(AudioPlayer.class, @selector(outputCarriesDoPOnQueueForFile:));
    IMP original = method_getImplementation(method);
    IMP refusing = imp_implementationWithBlock(^BOOL(AudioPlayer *player, AudioFileHandle *file) { return carries; });
    method_setImplementation(method, refusing);
    [self makePlayerAt:kDoPRate dop:YES];
    [self playTrack:[VibeTestTrack withURL:_dsf[1]]];
    XCTAssertFalse(self.busCarriesDoP);
    XCTAssertFalse([(AudioFileHandle *)[self onQueue:@"file"] deliversDoP]);
    carries = true;
    [self playTrack:[VibeTestTrack withURL:_dsf[2]]];
    XCTAssertTrue(self.busCarriesDoP);
    carries = false;
    NSUInteger started = [self count:@"start"];
    [_player runSyncOnQueue:^{ [self->_player rebindOutputOnQueueToDevice:kAudioObjectUnknown]; }];
    [self settleUntil:^BOOL { return [self count:@"start"] == started + 1; }];
    XCTAssertFalse(self.busCarriesDoP);
    XCTAssertFalse([(AudioFileHandle *)[self onQueue:@"file"] deliversDoP]);
    [_player debugShutdown];
    method_setImplementation(method, original);
    imp_removeBlock(refusing);
}

// The device's depth drops under a playing track, which then plays as PCM.
- (void)testADepthThatDropsUnderDoPEndsIt {
    [self makePlayerAt:kDoPRate dop:YES];
    _player.volume = 0.3f;
    [self playTrack:[VibeTestTrack withURL:_dsf[1]]];
    [_player debugSetOutputBits:24 deviceVolumeDecibels:0];
    XCTAssertTrue(self.busCarriesDoP);
    XCTAssertEqual([self count:@"start"], 1u);
    [_player debugSetOutputBits:16 deviceVolumeDecibels:0];
    [self settleUntil:^BOOL { return [self count:@"start"] == 2; }];
    XCTAssertFalse(self.busCarriesDoP);
    XCTAssertFalse([(AudioFileHandle *)[self onQueue:@"file"] deliversDoP]);
    XCTAssertEqualWithAccuracy([_player.bitPerfectReportDictionary[@"playerVolume"] doubleValue], 0.3, 1e-6);
}

// The format is checked after the last prepare: none follows it that could
// settle elsewhere. A prepare that moves the bus sends the file as PCM.
- (void)testNoPrepareFollowsTheCheck {
    __block _Atomic int prepares = 0, movesAt = 0;
    Method method = class_getInstanceMethod(AudioPlayer.class, @selector(prepareOutputOnQueueForFile:));
    IMP original = method_getImplementation(method);
    IMP moving = imp_implementationWithBlock(^(AudioPlayer *player, AudioFileHandle *file) {
        if (++prepares == movesAt) {
            [player setMasterBusFormatOnQueue:[[AVAudioFormat alloc] initStandardFormatWithSampleRate:96000 channels:2]];
        }
    });
    method_setImplementation(method, moving);
    for (int at = 1; at <= 2; at++) {
        prepares = 0;
        movesAt = at;
        [self makePlayerAt:kDoPRate dop:YES];
        [self playTrack:[VibeTestTrack withURL:_dsf[1]]];
        AudioFileHandle *file = [self onQueue:@"file"];
        XCTAssertEqual(self.busCarriesDoP, at == 2);
        XCTAssertEqual(file.deliversDoP, at == 2);
        if (at == 2) XCTAssertEqual((int)prepares, 1);
    }
    [_player debugShutdown];
    method_setImplementation(method, original);
    imp_removeBlock(moving);
}

// A repeated DSD track parked and queued as PCM is not turned to DoP when it
// plays: its decoder may be inside it. It opens again.
- (void)testAQueuedParkOpensAgainToChange {
    [self makePlayerAt:kDoPRate dop:NO];
    [self playTrack:[VibeTestTrack withURL:_dsf[1]]];
    [self queueTrack:[VibeTestTrack withURL:_dsf[1]]];
    AudioFileHandle *parked = [self onQueue:@"prefetchedFile"];
    XCTAssertNotNil(parked);
    _player.dopOutput = YES;
    [self settleUntil:^BOOL { return [self count:@"start"] == 2; }];
    XCTAssertTrue(self.busCarriesDoP);
    XCTAssertNotEqual([self onQueue:@"file"], parked);
    XCTAssertFalse(parked.deliversDoP);
}

@end
