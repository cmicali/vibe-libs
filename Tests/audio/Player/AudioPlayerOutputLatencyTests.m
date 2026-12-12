//
//  AudioPlayerOutputLatencyTests.m
//
//  The whole player on the frame-driven pump, through outputLatency: the
//  stages' delay while the output runs, and 0 once it stops. The pump has no
//  device, so the output unit's part is AudioOutputUnitTests'.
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
    XCTAssertEqualWithAccuracy(_player.outputLatency, varispeed, 1e-12);

    _player.loudnessEqualization = YES;
    [self settleUntil:^BOOL {
        [self render:256];
        return [self latencyOfStage:@"loudness"] > 0;
    }];
    NSTimeInterval loudness = [self latencyOfStage:@"loudness"];
    XCTAssertEqualWithAccuracy(_player.outputLatency, varispeed + loudness, 1e-12);

    [_player pause];
    [self settleUntil:^BOOL { return [self count:@"pause"] == 1; }];
    [self render:2048];
    XCTAssertGreaterThan(_player.outputLatency, 0.0, @"a paused output still runs until the idle stop");
    // Paused renders consume nothing, so the 1 s file outlasts the 6 s stop.
    [self render:(NSUInteger)(kCodedRate * 6.1) block:4096];
    XCTAssertEqualObjects(_player.debugRenderCounts[@"running"], @NO);
    XCTAssertEqual(_player.outputLatency, 0.0, @"a stopped output has no delay");
}

@end
