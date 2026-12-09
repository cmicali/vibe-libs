//
//  AudioPlayerStopTests.m
//
//  The whole player on the frame-driven pump, through a stop: the stopped
//  voice lets go of its slot and its file, so the file's drive can eject.
//

#import "AudioPlayerCodedTestCase.h"

@interface AudioPlayerStopTests : AudioPlayerCodedTestCase
@end

@implementation AudioPlayerStopTests

// Past the idle stop no render comes to retire the paused voice. So the
// kill finishes on the player's queue, and nothing more is rendered here.
- (void)testAStopPastTheIdleStopReleasesThePausedFile {
    [self assertAStopReleasesTheFilePausedPastTheIdleStop:YES];
}

// Under a running output the render retires the voice, as it always has.
- (void)testAStopUnderARunningOutputReleasesThePausedFile {
    [self assertAStopReleasesTheFilePausedPastTheIdleStop:NO];
}

- (void)assertAStopReleasesTheFilePausedPastTheIdleStop:(BOOL)idle {
    [self makePlayer];
    [self playTrack:[VibeTestTrack withURL:_files[1]]];
    [self render:4800];
    AudioVoiceBus *bus = [self onQueue:@"voiceBus"];
    __weak AudioFileHandle *file = nil;
    @autoreleasepool {
        file = [self onQueue:@"file"];
    }
    XCTAssertNotNil(file);
    [_player pause];
    [self settleUntil:^BOOL { return [self count:@"pause"] == 1; }];
    [self render:2048];
    // Paused renders consume nothing, so the 1 s file outlasts the 6 s stop.
    [self render:(NSUInteger)(kCodedRate * (idle ? 6.1 : 1)) block:4096];
    XCTAssertEqualObjects(_player.debugRenderCounts[@"running"], @(!idle));
    [_player stop];
    if (!idle) {
        [self render:2048];
    }
    __block NSUInteger occupied = NSNotFound;
    [self settleUntil:^BOOL {
        [self->_player runSyncOnQueue:^{ occupied = bus.occupiedSlotCount; }];
        return occupied == 0;
    }];
    [self settleUntil:^BOOL { return file == nil; }];
}

@end
