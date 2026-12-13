//
//  AudioPlayerOutputLatencyTests.m
//
//  The whole player on the frame-driven pump, through outputLatency: the
//  stages' delay while the output runs, kept across a restart, and 0 after
//  the idle stop. The pump has no device, so the output unit's part is
//  AudioOutputUnitTests'.
//

#import "AudioPlayerCodedTestCase.h"

@interface AudioPlayerOutputLatencyTests : AudioPlayerCodedTestCase
@end

@implementation AudioPlayerOutputLatencyTests

- (NSTimeInterval)latencyOfStage:(NSString *)name {
    for (NSDictionary *stage in _player.audioPathSnapshot) {
        if ([stage[@"stage"] isEqual:name]) {
            return [stage[@"latencySeconds"] doubleValue];
        }
    }
    XCTFail(@"no %@ stage", name);
    return 0;
}

- (void)testOutputLatencyAddsTheEngagedStagesWhileTheOutputRuns {
    [self makePlayer];
    XCTAssertEqual(_player.outputLatency, 0.0, @"no output has started");
    [self playTrack:[VibeTestTrack withURL:_files[1]]];
    [self render:4800];
    XCTAssertEqual(_player.outputLatency, 0.0, @"no stage delays the bus at zero pitch");

    _player.pitch = 5;
    [self render:4800];
    NSTimeInterval varispeed = [self latencyOfStage:@"varispeed"];
    XCTAssertGreaterThan(varispeed, 0.0);
    XCTAssertEqualWithAccuracy(_player.outputLatency, varispeed, 1e-12); // exact: the pump drains after each render

    _player.loudnessEqualization = YES;
    [self settleUntil:^BOOL {
        [self render:256];
        return [self latencyOfStage:@"loudness"] > 0;
    }];
    NSTimeInterval loudness = [self latencyOfStage:@"loudness"];
    XCTAssertEqualWithAccuracy(_player.outputLatency, varispeed + loudness, 1e-12); // exact: the pump drains after each render

    [_player pause];
    [self settleUntil:^BOOL { return [self count:@"pause"] == 1; }];
    [self render:2048];
    XCTAssertGreaterThan(_player.outputLatency, 0.0, @"a paused output still runs until the idle stop");
    // Paused renders consume nothing, so the 1 s file outlasts the 6 s stop.
    [self render:(NSUInteger)(kCodedRate * 6.1) block:4096];
    XCTAssertEqualObjects(_player.debugRenderCounts[@"running"], @NO);
    XCTAssertEqual(_player.outputLatency, 0.0, @"a stopped output has no delay");
}

// An FX toggle and a rate change each stop the output and start it again. A
// reader on another thread, as a display would be, must never see 0 between.
- (void)testTheDelayHoldsAcrossAStopAndRestart {
    [self makePlayer];
    _player.pitch = 5;
    [self playTrack:[VibeTestTrack withURL:_files[1]]];
    [self render:4800];
    XCTAssertGreaterThan(_player.outputLatency, 0.0);

    _Atomic bool *done = calloc(1, sizeof(_Atomic bool));
    _Atomic uint64_t *reads = calloc(2, sizeof(_Atomic uint64_t)); // all, then zeros
    AudioPlayer *player = _player;
    dispatch_semaphore_t finished = dispatch_semaphore_create(0);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        while (!atomic_load(done)) {
            atomic_fetch_add(&reads[0], 1);
            if (player.outputLatency == 0) atomic_fetch_add(&reads[1], 1);
        }
        dispatch_semaphore_signal(finished);
    });
    @try {
        for (int round = 0; round < 4; round++) {
            [_player setFXEnabled:round % 2 == 0];
            (void)_player.audioPathSnapshot; // a player-queue round trip: the toggle landed
            [self render:2048];
            XCTAssertTrue([_player debugSetOutputRate:round % 2 == 0 ? 44100 : kCodedRate]);
            [self render:2048];
        }
    } @finally {
        atomic_store(done, true);
    }
    XCTAssertEqual(dispatch_semaphore_wait(finished, dispatch_time(DISPATCH_TIME_NOW, VIBE_TEST_HANG_TIMEOUT * NSEC_PER_SEC)), 0);
    XCTAssertGreaterThan(atomic_load(&reads[0]), 0ull);
    XCTAssertEqual(atomic_load(&reads[1]), 0ull, @"the delay read 0 across a restart");
    XCTAssertGreaterThan(_player.outputLatency, 0.0);
    free(done);
    free(reads);
}

@end
