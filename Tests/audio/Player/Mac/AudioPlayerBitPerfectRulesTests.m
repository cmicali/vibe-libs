//
//  AudioPlayerBitPerfectRulesTests.m
//
//  The player's report of bit-perfect output, folded into one status, and when
//  a saved device may bind.
//

#import <XCTest/XCTest.h>

#import "AudioFileFormat.h"
#import "AudioPlayerInternal.h"
#import "AudioReferenceFixtures.h"
#import "../AudioPlayerCodedTestCase.h"
#import "AudioOutputUnitInternal.h"
#import "AudioDevice.h"
#import "CoreAudioUtil.h"
#import <objc/runtime.h>

@interface AudioPlayerBitPerfectRulesTests : XCTestCase
@end

@implementation AudioPlayerBitPerfectRulesTests

- (void)testFloatAPEChoosesFloatAndKeepsPeaksPastFullScale {
    AudioStreamRangedDescription offers[] = {VibeRangedPCMFormat(48000, 32, NO), VibeRangedPCMFormat(48000, 32, YES)};
    for (NSString *name in @[@"float-peaks.ape", @"depth32.ape"]) {
        AudioFileHandle *file = [[AudioFileHandle alloc] initForReading:VibeAPEFixture(name) error:NULL];
        XCTAssertNotNil(file);
        if (!file) return;
        BOOL floating = [name isEqualToString:@"float-peaks.ape"];
        XCTAssertEqual(file.fileFormat.streamDescription->mFormatID, (AudioFormatID)kVibeAudioFormatMonkeysAudio);
        AudioStreamBasicDescription source = *file.sourceFormatForOutput.streamDescription, chosen = {0};
        XCTAssertTrue(VibeBitPerfectChooseFormat(source, 48000, offers, 2, &chosen));
        XCTAssertEqual(VibePhysicalFormatIsFloat(chosen), floating);
        XCTAssertEqual(VibePhysicalFormatSatisfies(chosen, source, *file.processingFormat.streamDescription), floating);
        if (floating) {
            AVAudioPCMBuffer *buffer = [[AVAudioPCMBuffer alloc] initWithPCMFormat:file.processingFormat frameCapacity:1];
            XCTAssertTrue([file readIntoBuffer:buffer error:NULL]);
            XCTAssertEqual(buffer.frameLength, 1u);
            XCTAssertEqual(buffer.floatChannelData[0][0], -8194.0f / 4096.0f);
        }
    }
}

#pragma mark - The fold

// Everything perfect; each test below breaks one input and expects the fold
// to name it.
static VibeBitPerfectReport Perfect(void) {
    return (VibeBitPerfectReport){
        .enabled = YES, .eligibleDevice = YES, .hasTrack = YES,
        .rateExact = YES, .formatConfirmed = YES, .channelsMatch = YES,
        .depthOK = YES, .softwareVolume = 1.0f, .balance = 0.5f, .playerVolume = 1.0f,
        .hogWanted = YES, .exclusive = YES, .sourceBits = 16,
    };
}

- (void)testEverythingPerfectIsActive {
    XCTAssertEqual(VibeBitPerfectFold(Perfect()), VibeBitPerfectStatusActive);
}

- (void)testFailedSwitchIsNotAnUnsupportedRate {
    VibeBitPerfectReport r = Perfect();
    r.rateExact = NO;
    r.formatConfirmed = NO; // the supported rate was requested but never reached
    XCTAssertEqual(VibeBitPerfectFold(r), VibeBitPerfectStatusSwitchFailed);
    r.formatConfirmed = YES; // a confirmed fallback to an offered multiple
    XCTAssertEqual(VibeBitPerfectFold(r), VibeBitPerfectStatusRateUnsupported);
}

- (void)testUnconfirmedOutputCannotBeActiveEvenAtTheRightRateAndUnityVolume {
    VibeBitPerfectReport r = Perfect();
    r.formatConfirmed = NO; // wrong route or a failed format/volume/mute read
    XCTAssertEqual(VibeBitPerfectFold(r), VibeBitPerfectStatusSwitchFailed);
}

// The app is told about a report only when it differs. So every field it
// shows must count. The volume is the one a user moves mid-track.
- (void)testReportEqualityCountsEveryRenderedField {
    XCTAssertTrue(VibeBitPerfectReportsEqual(Perfect(), Perfect()));
    VibeBitPerfectReport r = Perfect();
    r.softwareVolume = 0.5f;
    XCTAssertFalse(VibeBitPerfectReportsEqual(Perfect(), r));
    r = Perfect();
    r.balance = 0;
    XCTAssertFalse(VibeBitPerfectReportsEqual(Perfect(), r));
    r = Perfect();
    r.sampleRate = 96000;
    XCTAssertFalse(VibeBitPerfectReportsEqual(Perfect(), r));
    r = Perfect();
    r.exclusive = NO;
    XCTAssertFalse(VibeBitPerfectReportsEqual(Perfect(), r));
    r = Perfect();
    r.status = VibeBitPerfectStatusIdle;
    XCTAssertFalse(VibeBitPerfectReportsEqual(Perfect(), r));
    r = Perfect();
    r.channelsMatch = NO;
    XCTAssertFalse(VibeBitPerfectReportsEqual(Perfect(), r));
    r = Perfect();
    r.muted = YES;
    XCTAssertFalse(VibeBitPerfectReportsEqual(Perfect(), r));
    r = Perfect();
    r.playerVolume = 0.5f;
    XCTAssertFalse(VibeBitPerfectReportsEqual(Perfect(), r));
    r = Perfect();
    r.fileGainScaled = YES;
    XCTAssertFalse(VibeBitPerfectReportsEqual(Perfect(), r));
}

// A file gain other than 1 changes every sample. It has its own reason, so
// an app never says the volume is below full while it is full.
- (void)testAFileGainHasItsOwnReason {
    VibeBitPerfectReport r = Perfect();
    r.fileGainScaled = YES;
    XCTAssertEqual(VibeBitPerfectFold(r), VibeBitPerfectStatusFileGain);
    r.sourceBits = 0;
    r.exclusive = NO;
    XCTAssertEqual(VibeBitPerfectFold(r), VibeBitPerfectStatusFileGain);
    r.playerVolume = 0.5f;
    XCTAssertEqual(VibeBitPerfectFold(r), VibeBitPerfectStatusVolumeScaled);
}

- (void)testMuteAndChannelConversionEachPreventAnActiveReport {
    VibeBitPerfectReport r = Perfect();
    r.muted = YES; // volume is still exactly 1.0
    XCTAssertEqual(VibeBitPerfectFold(r), VibeBitPerfectStatusMuted);
    r = Perfect();
    r.channelsMatch = NO; // rate, precision and every gain check still pass
    XCTAssertEqual(VibeBitPerfectFold(r), VibeBitPerfectStatusChannelConversion);
}

// One assertion per adjacent pair of the priority order, so a reorder fails:
// each report carries every breaker below it in the order as well.
- (void)testFoldPriority {
    VibeBitPerfectReport r = Perfect();
    r.sourceBits = 0;
    XCTAssertEqual(VibeBitPerfectFold(r), VibeBitPerfectStatusSourceLossy);
    r.exclusive = NO;
    XCTAssertEqual(VibeBitPerfectFold(r), VibeBitPerfectStatusExclusiveRefused);
    r.fileGainScaled = YES;
    XCTAssertEqual(VibeBitPerfectFold(r), VibeBitPerfectStatusFileGain);
    r.playerVolume = 0.5f;
    XCTAssertEqual(VibeBitPerfectFold(r), VibeBitPerfectStatusVolumeScaled);
    r.softwareVolume = 0.5f;
    XCTAssertEqual(VibeBitPerfectFold(r), VibeBitPerfectStatusVolumeScaled);
    r.muted = YES;
    XCTAssertEqual(VibeBitPerfectFold(r), VibeBitPerfectStatusMuted);
    r.depthOK = NO;
    XCTAssertEqual(VibeBitPerfectFold(r), VibeBitPerfectStatusDepthInsufficient);
    r.channelsMatch = NO;
    XCTAssertEqual(VibeBitPerfectFold(r), VibeBitPerfectStatusChannelConversion);
    r.rateExact = NO;
    XCTAssertEqual(VibeBitPerfectFold(r), VibeBitPerfectStatusRateUnsupported);
    r.formatConfirmed = NO;
    XCTAssertEqual(VibeBitPerfectFold(r), VibeBitPerfectStatusSwitchFailed);
    r.hasTrack = NO;
    XCTAssertEqual(VibeBitPerfectFold(r), VibeBitPerfectStatusIdle);
    r.eligibleDevice = NO;
    XCTAssertEqual(VibeBitPerfectFold(r), VibeBitPerfectStatusOff);
    VibeBitPerfectReport off = Perfect();
    off.enabled = NO;
    XCTAssertEqual(VibeBitPerfectFold(off), VibeBitPerfectStatusOff);
}

- (void)testBalanceAwayFromCenterPreventsActiveAtFullVolume {
    VibeBitPerfectReport r = Perfect();
    for (NSNumber *balance in @[@0.0f, @0.25f, @0.75f, @1.0f]) {
        r.balance = balance.floatValue;
        XCTAssertEqual(VibeBitPerfectFold(r), VibeBitPerfectStatusVolumeScaled);
    }
    r.balance = 0.5f;
    XCTAssertEqual(VibeBitPerfectFold(r), VibeBitPerfectStatusActive);
}

- (void)testSharedOutputCanStillBeActive {
    VibeBitPerfectReport r = Perfect();
    r.hogWanted = NO;
    r.exclusive = NO;
    XCTAssertEqual(VibeBitPerfectFold(r), VibeBitPerfectStatusActive);
}

#pragma mark - Deferred saved-device bind races

// Arguments: stopped, loading, paused, outputRunning, audioActive.
- (void)testSavedDeviceMayBindAtIdleOrSilentLaunchButNotUnderAnOutgoingFade {
    XCTAssertTrue(VibeCanBindSavedOutputDevice(YES, NO, NO, NO, NO));
    XCTAssertTrue(VibeCanBindSavedOutputDevice(YES, NO, NO, YES, NO));
    XCTAssertTrue(VibeCanBindSavedOutputDevice(NO, YES, NO, NO, NO));
    XCTAssertFalse(VibeCanBindSavedOutputDevice(NO, YES, NO, YES, YES)); // under an outgoing fade
}

- (void)testSavedDeviceNeverBindsUnderPlayback {
    XCTAssertFalse(VibeCanBindSavedOutputDevice(NO, NO, NO, YES, YES));
}

// A vanished device parks playback as Paused, so this is the case that decides
// whether it can be re-adopted when it comes back without waiting for a stop.
- (void)testSavedDeviceBindsOnceAPauseHasSettledButNotDuringItsFade {
    XCTAssertTrue(VibeCanBindSavedOutputDevice(NO, NO, YES, NO, NO));  // idle-stopped
    XCTAssertTrue(VibeCanBindSavedOutputDevice(NO, NO, YES, YES, NO)); // output running, fade done
    XCTAssertFalse(VibeCanBindSavedOutputDevice(NO, NO, YES, YES, YES)); // pause fade still audible
}

@end

#pragma mark - Channel map publication

// The pump plays the file. Only the report sees this device.
@interface VibeDelayedMapUnit : AudioOutputUnit
@property (nonatomic) dispatch_semaphore_t releaseMap;
@property (atomic, copy) NSArray *confirmedMap;
@end

@implementation VibeDelayedMapUnit
- (AudioDeviceID)deviceID { return 123; }
- (NSArray *)channelMap { return self.confirmedMap; }
- (void)halConfigureFormat:(AVAudioFormat *)format renderProc:(VibeOutputRenderProc)proc refCon:(void *)refCon {
    dispatch_semaphore_wait(_releaseMap, dispatch_time(DISPATCH_TIME_NOW, VIBE_TEST_GATE_TIMEOUT * NSEC_PER_SEC));
    self.confirmedMap = self.requestedChannelMap;
}
@end

@interface VibeMapPlayer : AudioPlayer
@property (nonatomic) AudioDevice *testDevice;
@end

@implementation VibeMapPlayer
- (AudioDevice *)eligibleRequestedDeviceOnQueue {
    return self.testDevice;
}
@end

@implementation AudioPlayer (VibeMapTest)
- (void)prepareTestOutput:(VibeDelayedMapUnit *)unit {
    [self attachOutputUnitOnQueue:unit];
    _surroundMap = @[@0, @1, @2, @3, @4, @5];
    _preparedDeviceID = _outputControlsDeviceID = unit.deviceID;
    _preparedStreamID = _outputControlsStreamID = 124;
    _preparedFormat = *_masterFormat.streamDescription;
    _outputLevelListener = ^(UInt32 count, const AudioObjectPropertyAddress *addresses) {};
    _outputControlsChannels = 6;
    _outputControlsVolume = 1;
    _outputControlsBalance = 0.5f;
}

- (void)configureTestMap:(NSArray *)map onUnit:(VibeDelayedMapUnit *)unit {
    unit.requestedChannelMap = map;
    [unit configureFormat:_masterFormat renderProc:VibeMasterBusRender refCon:_masterBus];
    [self publishBitPerfectReportOnQueue];
}

- (void)detachTestOutput {
    _outputUnit = nil;
    _outputLevelListener = nil;
    _preparedDeviceID = kAudioObjectUnknown;
    _preparedStreamID = kAudioObjectUnknown;
}
@end

@interface VibeChannelMapStartupTests : AudioPlayerCodedTestCase
@end

@implementation VibeChannelMapStartupTests
- (void)testTheConfirmedMapUpdatesThePlayingReportWithoutAnotherTransportEvent {
    AVAudioFormat *format = [[AVAudioFormat alloc] initStandardFormatWithSampleRate:kCodedRate
            channelLayout:[AVAudioChannelLayout layoutWithLayoutTag:kAudioChannelLayoutTag_MPEG_5_1_A]];
    VibeMapPlayer *player = [[VibeMapPlayer alloc] initForManualRendering:format enableFX:NO automatic:NO delegate:self];
    _player = player;
    [self settleUntil:^BOOL { return [self count:@"init"] == 1; }];
    [_player setBitPerfectOutput:YES exclusiveOutput:NO enableFX:NO allowAnyDevice:YES];
    AVAudioPCMBuffer *samples = [[AVAudioPCMBuffer alloc] initWithPCMFormat:format frameCapacity:48000];
    samples.frameLength = samples.frameCapacity;
    NSURL *url = [_temporary URLByAppendingPathComponent:@"startup.aif"];
    XCTAssertNotNil(VibeWriteFixture(url, samples, NULL));
    [self playTrack:[VibeTestTrack withURL:url]];

    VibeDelayedMapUnit *unit = [VibeDelayedMapUnit new];
    unit.releaseMap = dispatch_semaphore_create(0);
    Method physical = class_getClassMethod(CoreAudioUtil.class, @selector(readPhysicalFormat:forStream:));
    Method route = class_getClassMethod(CoreAudioUtil.class,
            @selector(channelMap:preservesChannels:inStream:physicalChannelCount:speakerMap:));
    IMP read = imp_implementationWithBlock(^BOOL(id cls, AudioStreamBasicDescription *out, AudioStreamID stream) {
        *out = *format.streamDescription;
        return YES;
    });
    IMP check = imp_implementationWithBlock(^BOOL(id cls, NSArray *map, UInt32 channels, AudioStreamID stream,
                                                 UInt32 width, NSArray *expected) {
        return channels == 6 && width == 6 && [map isEqual:expected];
    });
    IMP oldRead = method_setImplementation(physical, read);
    IMP oldCheck = method_setImplementation(route, check);
    @try {
        [player runSyncOnQueue:^{
            player.testDevice = [[AudioDevice alloc] initWithName:@"Test" uid:@"Test" deviceId:unit.deviceID
                    isSystemDefault:NO transportType:kAudioDeviceTransportTypeUSB];
            [player prepareTestOutput:unit];
            [player configureTestMap:@[@0, @1, @2, @3, @4, @5] onUnit:unit];
        }];
        VibeBitPerfectStatus pending = _player.bitPerfectReport.status;
        dispatch_semaphore_signal(unit.releaseMap);
        [unit waitUntilIdle];
        [_player runSyncOnQueue:^{}];
        XCTAssertEqual(_player.bitPerfectReport.status, VibeBitPerfectStatusActive);
        XCTAssertEqual(pending, VibeBitPerfectStatusIdle);

        // A replacement must not inherit the previous map's active status.
        [player runSyncOnQueue:^{ [player configureTestMap:@[@1, @0, @2, @3, @4, @5] onUnit:unit]; }];
        pending = player.bitPerfectReport.status;
        dispatch_semaphore_signal(unit.releaseMap);
        [unit waitUntilIdle];
        [player runSyncOnQueue:^{}];
        XCTAssertEqual(pending, VibeBitPerfectStatusIdle);
        XCTAssertEqual(player.bitPerfectReport.status, VibeBitPerfectStatusChannelConversion);
    } @finally {
        dispatch_semaphore_signal(unit.releaseMap);
        [unit waitUntilIdle];
        [player runSyncOnQueue:^{ [player detachTestOutput]; }];
        method_setImplementation(physical, oldRead);
        method_setImplementation(route, oldCheck);
        imp_removeBlock(read);
        imp_removeBlock(check);
    }
}
@end
