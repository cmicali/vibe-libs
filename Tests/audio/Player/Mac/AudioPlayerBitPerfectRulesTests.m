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
#import "DSFFixtures.h"
#import "../AudioPlayerCodedTestCase.h"
#import "AudioOutputUnitInternal.h"
#import "AudioDevice.h"
#import "CoreAudioUtil.h"
#import <objc/runtime.h>
#include <stdatomic.h>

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
        XCTAssertTrue(VibeBitPerfectChooseFormat(source, 0, 48000, offers, 2, &chosen));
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
@property (nonatomic) BOOL refuse;
@property (nonatomic) NSUInteger configurations;
@property (nonatomic) NSArray *resetMap;
@property (atomic, copy) NSArray *confirmedMap;
@end

@implementation VibeDelayedMapUnit
- (AudioDeviceID)deviceID { return 123; }
- (NSArray *)channelMap { return self.confirmedMap; }
- (void)halConfigureFormat:(AVAudioFormat *)format renderProc:(VibeOutputRenderProc)proc refCon:(void *)refCon speakerMap:(NSArray *)map {
    if (_releaseMap) dispatch_semaphore_wait(_releaseMap, dispatch_time(DISPATCH_TIME_NOW, VIBE_TEST_GATE_TIMEOUT * NSEC_PER_SEC));
    _configurations++;
    BOOL rejected = map && self.refuse;
    [self setValue:@(rejected ? kAudioUnitErr_InvalidPropertyValue : noErr) forKey:@"configureStatus"];
    self.confirmedMap = rejected ? nil : map;
}
- (OSStatus)halStartUnit { return noErr; }
- (void)halReadChannelMap {
    self.confirmedMap = self.resetMap;
}
@end

@interface AudioPlayer (MapTestEdges)
- (BOOL)setOutputFormatOnQueue:(AudioStreamBasicDescription)format stream:(AudioStreamID)stream device:(AudioDeviceID)deviceID;
- (BOOL)setPreparedDeviceOnQueue:(AudioDeviceID)deviceID;
- (BOOL)outputCarriesDoPOnQueueForFile:(AudioFileHandle *)file;
- (void)followOutputDeviceRateOnQueue;
- (void)watchBoundDeviceOnQueue:(AudioDeviceID)deviceID;
- (void)stopWatchingBoundDeviceOnQueue;
- (void)adoptSpeakerMapOnQueue:(nullable NSArray *)map rate:(double)rate;
- (void)followBoundDevice:(AudioDeviceID)deviceID toRate:(Float64)rate heldElsewhere:(BOOL)held speakers:(NSArray *)map;
@end

@interface VibeMapPlayer : AudioPlayer
@property (nonatomic) NSArray *speakers;
@property (nonatomic) NSUInteger reads;
@property (nonatomic) NSUInteger writes;
@property (nonatomic) AudioDevice *testDevice;
@end

@implementation VibeMapPlayer
// Stand in for the hardware write, leaving the player's follow-up work intact.
- (BOOL)confirmOutputFormatOnQueue:(AudioStreamBasicDescription)format stream:(AudioStreamID)stream device:(AudioDeviceID)deviceID {
    self.writes++;
    return YES;
}
- (void)readDevice { [super followOutputDeviceRateOnQueue]; }
- (void)followOutputDeviceRateOnQueue {
    self.reads++;
    NSNumber *surround = [self valueForKey:@"surroundSong"];
    [self adoptSpeakerMapOnQueue:surround.boolValue ? self.speakers : nil rate:kCodedRate];
}
- (AudioDevice *)eligibleRequestedDeviceOnQueue {
    return self.testDevice;
}
@end

@implementation AudioPlayer (VibeMapTest)
- (void)prepareTestOutput:(VibeDelayedMapUnit *)unit channels:(NSUInteger)channels {
    [self attachOutputUnitOnQueue:unit];
    _surroundMap = _masterFormat.channelCount == 6 ? @[@0, @1, @2, @3, @4, @5] : nil;
    _preparedDeviceID = _outputControlsDeviceID = unit.deviceID;
    _preparedStreamID = _outputControlsStreamID = 124;
    _preparedFormat = *_masterFormat.streamDescription;
    _outputLevelListener = ^(UInt32 count, const AudioObjectPropertyAddress *addresses) {};
    _outputControlsChannels = (UInt32)channels;
    _outputControlElements = _masterFormat.channelCount == 6
            ? [NSIndexSet indexSetWithIndexesInRange:NSMakeRange(1, MAX(channels, 2))] : nil;
    _outputControlsVolume = 1;
    _outputControlsBalance = 0.5f;
}

- (void)configureTestMap:(NSArray *)map onUnit:(VibeDelayedMapUnit *)unit {
    unit.requestedChannelMap = map;
    [unit configureFormat:_masterFormat renderProc:VibeMasterBusRender refCon:_masterBus];
    [self publishBitPerfectReportOnQueue];
}

// As a prepare that changed the device's format and an exclusive start leave it.
- (void)oweTestDevice:(AudioDeviceID)deviceID {
    _changedFormatDeviceID = _hoggedDeviceID = deviceID;
    _changedFormatStreamID = _preparedStreamID;
    _formatBeforeChange = _preparedFormat;
}

- (NSArray *)testObligations {
    return @[@(_preparedDeviceID), @(_changedFormatDeviceID), @(_hoggedDeviceID)];
}

// As on hardware: the pump answers for no device.
- (BOOL)testDeviceCarriesDoPOfFile:(AudioFileHandle *)file {
    id pump = _manualPump;
    _manualPump = nil;
    BOOL carries = [self outputCarriesDoPOnQueueForFile:file];
    _manualPump = pump;
    return carries;
}

- (void)detachTestOutput {
    _outputUnit = nil;
    _changedFormatDeviceID = _hoggedDeviceID = kAudioObjectUnknown;
    _outputLevelListener = nil;
    _preparedDeviceID = kAudioObjectUnknown;
    _preparedStreamID = kAudioObjectUnknown;
}
@end

@interface VibeChannelMapStartupTests : AudioPlayerCodedTestCase
@end

@implementation VibeChannelMapStartupTests {
    _Atomic int _speakerReads;
}

// Six channels in the bus's order: `file`'s code on the front pair, and
// silence on the rest.
- (VibeTestTrack *)surroundTrack:(uint32_t)file {
    AVAudioFormat *format = VibeSurroundFormat(kCodedRate);
    AVAudioPCMBuffer *buffer = [[AVAudioPCMBuffer alloc] initWithPCMFormat:format frameCapacity:kCodedFrames];
    buffer.frameLength = kCodedFrames;
    for (uint32_t frame = 0; frame < kCodedFrames; frame++) {
        for (NSUInteger c = 0; c < 6; c++) {
            buffer.floatChannelData[c][frame] = c == 0 ? VibeCodedSample(file, frame) : c == 1 ? -VibeCodedSample(file, frame) : 0;
        }
    }
    NSURL *url = [_temporary URLByAppendingPathComponent:[NSString stringWithFormat:@"surround-%u.wav", file]];
    NSError *error = nil;
    XCTAssertNotNil(VibeWriteFixture(url, buffer, &error), @"%@", error);
    return [VibeTestTrack withURL:url];
}

- (VibeMapPlayer *)makeMapPlayerWithUnit:(VibeDelayedMapUnit *)unit {
    AVAudioFormat *pair = [[AVAudioFormat alloc] initStandardFormatWithSampleRate:kCodedRate channels:2];
    VibeMapPlayer *player = [[VibeMapPlayer alloc] initForManualRendering:pair enableFX:YES automatic:NO delegate:self];
    _player = player;
    _capture = [NSMutableData data];
    [self settleUntil:^BOOL { return [self count:@"init"] == 1; }];
    [player runSyncOnQueue:^{
        [player attachOutputUnitOnQueue:unit];
        [player configureTestMap:nil onUnit:unit];
    }];
    [unit waitUntilIdle];
    return player;
}

// The device has 5.1 speakers throughout. Only the song moves the bus.
- (void)testOnlyASurroundSongMovesTheBus {
    VibeDelayedMapUnit *unit = [VibeDelayedMapUnit new];
    VibeMapPlayer *player = [self makeMapPlayerWithUnit:unit];
    NSArray *map = @[@0,@1,@4,@5,@2,@3];
    [player runSyncOnQueue:^{ player.speakers = map; }];
    @try {
        NSUInteger configured = unit.configurations;
        VibeTestTrack *stereo = [VibeTestTrack withURL:_files[1]], *surround = [self surroundTrack:2];
        void (^expect)(BOOL, NSString *) = ^(BOOL wide, NSString *when) {
            [unit waitUntilIdle];
            [player runSyncOnQueue:^{
                XCTAssertEqual(unit.format.channelCount, wide ? 6u : 2u, @"%@", when);
                XCTAssertEqualObjects(unit.requestedChannelMap, wide ? map : nil, @"%@", when);
                XCTAssertEqual(player.stereoToolsUnavailable, wide, @"%@", when);
                XCTAssertEqual([player fxWantedOnQueue], !wide, @"%@", when);
            }];
        };
        [self playTrack:stereo];
        expect(NO, @"a stereo song");
        [player followBoundDevice:unit.deviceID toRate:kCodedRate heldElsewhere:NO speakers:map];
        [player runSyncOnQueue:^{}];
        expect(NO, @"a speaker change under a stereo song");
        XCTAssertEqual(player.reads, 0u, @"a stereo song never asks for the speakers");
        XCTAssertEqual(unit.configurations, configured);

        [self playTrack:surround];
        expect(YES, @"a surround song");
        XCTAssertEqual(player.reads, 1u);
        XCTAssertEqual(unit.configurations, configured + 1);

        [self playTrack:stereo];
        expect(NO, @"a stereo song after it");
        XCTAssertEqual(player.reads, 1u);
        XCTAssertEqual(unit.configurations, configured + 2);
        [self settleUntil:^BOOL { return [self count:@"stereoTools"] == 2; }];
        [self render:2048];
        NSUInteger start = [self indexOfFile:1 frame:kCodedDeclickFrames gain:1];
        XCTAssertNotEqual(start, NSNotFound);
        [self assertFile:1 gain:1 from:kCodedDeclickFrames count:1024 atIndex:start in:@"stereo after surround"];
    } @finally {
        [unit waitUntilIdle];
        [player runSyncOnQueue:^{ [player detachTestOutput]; }];
    }
}

// How often the player asked is left in _speakerReads.
- (void)withDeviceSpeakers:(NSArray *)map run:(dispatch_block_t)run {
    atomic_store(&_speakerReads, 0);
    Method method = class_getClassMethod(CoreAudioUtil.class, @selector(surroundMapForDevice:));
    IMP fake = imp_implementationWithBlock(^NSArray *(id cls, AudioDeviceID device) {
        atomic_fetch_add(&self->_speakerReads, 1);
        return map;
    });
    IMP original = method_setImplementation(method, fake);
    @try {
        run();
    } @finally {
        method_setImplementation(method, original);
        imp_removeBlock(fake);
    }
}

- (void)testTheSpeakersAreWatchedOnlyUnderASurroundSong {
    VibeDelayedMapUnit *unit = [VibeDelayedMapUnit new];
    VibeMapPlayer *player = [self makeMapPlayerWithUnit:unit];
    NSMutableArray<NSNumber *> *changes = [NSMutableArray array];
    NSArray<NSString *> *names = @[@"addBoundDeviceListener:queue:forDeviceID:", @"removeBoundDeviceListener:queue:forDeviceID:",
                                   @"listenToSpeakers:listener:queue:forDeviceID:"];
    IMP yes = imp_implementationWithBlock(^BOOL(id cls, id listener, dispatch_queue_t queue, AudioDeviceID device) { return YES; });
    IMP record = imp_implementationWithBlock(^(id cls, BOOL listen, id listener, dispatch_queue_t queue, AudioDeviceID device) {
        [changes addObject:@(listen)];
    });
    IMP originals[3];
    for (int i = 0; i < 3; i++) {
        originals[i] = method_setImplementation(class_getClassMethod(CoreAudioUtil.class, NSSelectorFromString(names[i])), i < 2 ? yes : record);
    }
    @try {
        [player runSyncOnQueue:^{ [player watchBoundDeviceOnQueue:unit.deviceID]; }];
        [self playTrack:[VibeTestTrack withURL:_files[1]]];
        XCTAssertEqualObjects(changes, @[]);
        [self playTrack:[self surroundTrack:2]];
        XCTAssertEqualObjects(changes, @[@YES]);
        [player runSyncOnQueue:^{ [player stopWatchingBoundDeviceOnQueue]; [player watchBoundDeviceOnQueue:unit.deviceID]; }];
        XCTAssertEqualObjects(changes, (@[@YES, @NO, @YES]), @"a rebind moves the watch");
        [self playTrack:[VibeTestTrack withURL:_files[1]]];
        XCTAssertEqualObjects(changes, (@[@YES, @NO, @YES, @NO]));
    } @finally {
        [unit waitUntilIdle];
        [player runSyncOnQueue:^{ [player stopWatchingBoundDeviceOnQueue]; [player detachTestOutput]; }];
        for (int i = 0; i < 3; i++) {
            method_setImplementation(class_getClassMethod(CoreAudioUtil.class, NSSelectorFromString(names[i])), originals[i]);
        }
        imp_removeBlock(yes);
        imp_removeBlock(record);
    }
}

// The unit is simulated, so what the player reads from its device is too.
- (void)withLiveDevice:(dispatch_block_t)run {
    NSDictionary<NSString *, id> *answers = @{
        @"addBoundDeviceListener:queue:forDeviceID:": ^BOOL(id cls, id listener, dispatch_queue_t queue, AudioDeviceID device) { return YES; },
        @"removeBoundDeviceListener:queue:forDeviceID:": ^BOOL(id cls, id listener, dispatch_queue_t queue, AudioDeviceID device) { return YES; },
        @"listenToSpeakers:listener:queue:forDeviceID:": ^(id cls, BOOL listen, id listener, dispatch_queue_t queue, AudioDeviceID device) {},
        @"readNominalSampleRate:forDeviceID:": ^BOOL(id cls, Float64 *rate, AudioDeviceID device) { *rate = kCodedRate; return YES; },
        @"deviceIsConfirmedDead:": ^BOOL(id cls, AudioDeviceID device) { return NO; },
        @"deviceIsHeldByAnotherProcess:": ^BOOL(id cls, AudioDeviceID device) { return NO; },
    };
    NSMutableDictionary<NSString *, NSValue *> *originals = [NSMutableDictionary dictionary];
    for (NSString *name in answers) {
        Method method = class_getClassMethod(CoreAudioUtil.class, NSSelectorFromString(name));
        XCTAssertTrue(method != NULL, @"%@", name);
        originals[name] = [NSValue valueWithPointer:method_setImplementation(method, imp_implementationWithBlock(answers[name]))];
    }
    @try {
        run();
    } @finally {
        for (NSString *name in originals) {
            Method method = class_getClassMethod(CoreAudioUtil.class, NSSelectorFromString(name));
            imp_removeBlock(method_setImplementation(method, (IMP)originals[name].pointerValue));
        }
    }
}

// The device did not answer while the surround song waited, or its layout
// changed before the song joined. Neither may leave surround songs in stereo.
- (void)testASurroundSongThatJoinedInStereoFindsTheSpeakers {
    NSArray *map = @[@0,@1,@4,@5,@2,@3];
    for (NSArray *waiting in @[NSNull.null, @[]]) {
        VibeDelayedMapUnit *unit = [VibeDelayedMapUnit new];
        [_player debugShutdown];
        [_events removeAllObjects];
        VibeMapPlayer *player = [self makeMapPlayerWithUnit:unit];
        [player runSyncOnQueue:^{ player.speakers = map; }];
        [self withLiveDevice:^{
            [player runSyncOnQueue:^{ [player watchBoundDeviceOnQueue:unit.deviceID]; }];
            [self withDeviceSpeakers:(id)waiting == NSNull.null ? nil : waiting run:^{
                [self playTrack:[VibeTestTrack withURL:self->_files[1]]];
                [self queueTrack:[self surroundTrack:2]];
            }];
            [self withDeviceSpeakers:map run:^{
                // A fixed length: the move restarts the voice's own count.
                [self render:kCodedFrames + 256];
                [self settleUntil:^BOOL { return [self count:@"advance"] == 1; }];
                [self settleUntil:^BOOL { return player.stereoToolsUnavailable; }];
                [unit waitUntilIdle];
                XCTAssertEqual(unit.format.channelCount, 6u, @"%@", waiting);
                XCTAssertEqualObjects(unit.requestedChannelMap, map, @"%@", waiting);
                XCTAssertTrue(player.isPlaying, @"%@", waiting);
                XCTAssertEqual(atomic_load(&self->_speakerReads), 1, @"the song asks once as it joins");
            }];
            [player runSyncOnQueue:^{ [player stopWatchingBoundDeviceOnQueue]; [player detachTestOutput]; }];
        }];
    }
}

// Nothing surround is loaded once the song has stopped, ended, or failed to
// open, so the stereo tools come back then, not at the next stereo song.
- (void)testTheStereoToolsReturnOnceASurroundSongIsOver {
    NSArray *map = @[@0,@1,@4,@5,@2,@3];
    NSDictionary<NSString *, dispatch_block_t> *endings = @{
        @"stopped": ^{ [self->_player stop]; },
        @"played to its end": ^{
            [self->_player finishCurrentTrack];
            [self settleUntil:^BOOL { return [self count:@"finish"] == 1; }];
        },
        @"followed by a file that does not open": ^{
            [self->_player play:[VibeTestTrack withURL:[self->_temporary URLByAppendingPathComponent:@"missing.wav"]]
                     atPosition:0 startPaused:NO];
            [self settleUntil:^BOOL { return self->_error != nil; }];
            self->_error = nil;
        },
    };
    for (NSString *ending in endings) {
        VibeDelayedMapUnit *unit = [VibeDelayedMapUnit new];
        [_player debugShutdown];
        [_events removeAllObjects];
        VibeMapPlayer *player = [self makeMapPlayerWithUnit:unit];
        [player runSyncOnQueue:^{ player.speakers = map; }];
        [self playTrack:[self surroundTrack:2]];
        [unit waitUntilIdle];
        XCTAssertTrue(player.stereoToolsUnavailable, @"%@", ending);
        endings[ending]();
        [player runSyncOnQueue:^{}];
        [self render:(NSUInteger)(kCodedRate / 2)];
        [unit waitUntilIdle];
        [player runSyncOnQueue:^{
            XCTAssertFalse(player.stereoToolsUnavailable, @"%@", ending);
            XCTAssertTrue([player fxWantedOnQueue], @"%@", ending);
            XCTAssertEqual(unit.format.channelCount, 2u, @"%@", ending);
            XCTAssertNil(unit.requestedChannelMap, @"%@", ending);
        }];
        [self settleUntil:^BOOL { return [self count:@"stereoTools"] == 2; }];

        [self playTrack:[self surroundTrack:4]];
        [unit waitUntilIdle];
        XCTAssertEqual(unit.format.channelCount, 6u, @"the next surround song after one %@", ending);
        [player runSyncOnQueue:^{ [player detachTestOutput]; }];
    }
}

// A paused surround song is still loaded, and one that follows another at
// once keeps the speakers.
- (void)testAPausedOrFollowedSurroundSongKeepsTheSpeakers {
    VibeDelayedMapUnit *unit = [VibeDelayedMapUnit new];
    VibeMapPlayer *player = [self makeMapPlayerWithUnit:unit];
    [player runSyncOnQueue:^{ player.speakers = @[@0,@1,@4,@5,@2,@3]; }];
    @try {
        [self playTrack:[self surroundTrack:2]];
        [unit waitUntilIdle];
        NSUInteger configured = unit.configurations;
        [player finishCurrentTrack];
        [self settleUntil:^BOOL { return [self count:@"finish"] == 1; }];
        [self playTrack:[self surroundTrack:4]];
        [self render:(NSUInteger)(kCodedRate / 2)];
        [player pause];
        [self settleUntil:^BOOL { return [self count:@"pause"] == 1; }];
        [self render:(NSUInteger)(kCodedRate * 7) block:4096];
        XCTAssertEqualObjects(player.debugRenderCounts[@"running"], @NO, @"the output is idle");
        [unit waitUntilIdle];
        XCTAssertEqual(unit.configurations, configured);
        XCTAssertTrue(player.stereoToolsUnavailable);
    } @finally {
        [unit waitUntilIdle];
        [player runSyncOnQueue:^{ [player detachTestOutput]; }];
    }
}

// The path names a 5.1 song's speakers only while they are what plays it.
- (void)testTheSourceIsNamedSurroundOnlyOnSurroundSpeakers {
    for (NSArray *speakers in @[@[@0,@1,@2,@3,@4,@5], @[]]) {
        VibeDelayedMapUnit *unit = [VibeDelayedMapUnit new];
        [_player debugShutdown];
        [_events removeAllObjects];
        VibeMapPlayer *player = [self makeMapPlayerWithUnit:unit];
        [player runSyncOnQueue:^{ player.speakers = speakers; }];
        [self playTrack:[self surroundTrack:2]];
        [unit waitUntilIdle];
        [player runSyncOnQueue:^{
            NSDictionary *source = [player audioPathOnQueue].firstObject;
            XCTAssertEqualObjects(source[@"stage"], @"source");
            XCTAssertEqualObjects(source[@"channels"], @6);
            XCTAssertEqualObjects(source[@"speakerLayout"], speakers.count ? kVibeSpeakerLayoutSurround51 : nil);
            [player detachTestOutput];
        }];
    }
}

- (void)testASpliceStaysWithinOneSpeakerLayout {
    VibeTestTrack *stereo = [VibeTestTrack withURL:_files[1]], *stereo2 = [VibeTestTrack withURL:_files[3]];
    VibeTestTrack *surround = [self surroundTrack:2], *surround2 = [self surroundTrack:4];
    NSArray *map = @[@0,@1,@2,@3,@4,@5];
    for (NSArray *speakers in @[map, @[]]) {
        VibeDelayedMapUnit *unit = [VibeDelayedMapUnit new];
        [_player debugShutdown];
        [_events removeAllObjects];
        VibeMapPlayer *player = [self makeMapPlayerWithUnit:unit];
        [player runSyncOnQueue:^{ player.speakers = speakers; }];
        BOOL wide = speakers.count > 0;
        [self withDeviceSpeakers:speakers run:^{
            for (NSArray<VibeTestTrack *> *pair in @[@[stereo, stereo2], @[stereo, surround], @[surround, surround2], @[surround, stereo]]) {
                [self playTrack:pair[0]];
                [player prefetchTrack:pair[1]];
                [self settleUntil:^BOOL { return [self onQueue:@"prefetchedFile"] != nil; }];
                BOOL splices = !wide || (pair[0] == stereo) == (pair[1] == stereo || pair[1] == stereo2);
                XCTAssertEqual([self onQueue:@"successorTrack"] != nil, splices, @"%@ to %@ with %@",
                               pair[0].url.lastPathComponent, pair[1].url.lastPathComponent, speakers);
            }
        }];
        // On a stereo device the last pair splices, and the song it reached is stereo.
        if (!wide) {
            [self renderVoiceTo:kCodedFrames + 256];
            [self settleUntil:^BOOL { return [[self onQueue:@"surroundSong"] isEqual:@NO]; }];
        }
        [unit waitUntilIdle];
        [player runSyncOnQueue:^{ [player detachTestOutput]; }];
    }
}

// A long crossfade needs both songs on one bus. When the next song moves the
// speakers, the current one plays to its end instead.
- (void)testATrackEndCrossfadeStaysWithinOneSpeakerLayout {
    for (NSArray *speakers in @[@[@0,@1,@2,@3,@4,@5], @[]]) {
        VibeDelayedMapUnit *unit = [VibeDelayedMapUnit new];
        [_player debugShutdown];
        [_events removeAllObjects];
        VibeMapPlayer *player = [self makeMapPlayerWithUnit:unit];
        [player runSyncOnQueue:^{ player.speakers = speakers; }];
        player.crossfadeMilliseconds = 500;
        [self withDeviceSpeakers:speakers run:^{
            [self playTrack:[VibeTestTrack withURL:self->_files[1]]];
            [player prefetchTrack:[self surroundTrack:2]];
            [self settleUntil:^BOOL { return [self onQueue:@"prefetchedFile"] != nil; }];
            [self render:kCodedFrames + 1024];
            NSString *end = speakers.count ? @"finish" : @"advance";
            [self settleUntil:^BOOL { return [self count:end] == 1; }];
            XCTAssertEqual([self count:speakers.count ? @"advance" : @"finish"], 0u);
            if (speakers.count) XCTAssertEqual(atomic_load(&self->_speakerReads), 1, @"the device answers once, not at every drain");
        }];
        [unit waitUntilIdle];
        [player runSyncOnQueue:^{ [player detachTestOutput]; }];
    }
}

// A same-rate write can reset the map or expose new speakers. Only a surround
// song reads them again.
- (void)testSameRateWriteReadsTheResetMapUnderASurroundSong {
    VibeDelayedMapUnit *unit = [VibeDelayedMapUnit new];
    VibeMapPlayer *player = [self makeMapPlayerWithUnit:unit];
    NSArray *map = @[@0,@1,@4,@5,@2,@3];
    void (^write)(void) = ^{
        [player runSyncOnQueue:^{
            XCTAssertTrue([player setOutputFormatOnQueue:*unit.format.streamDescription stream:124 device:unit.deviceID]);
        }];
        [unit waitUntilIdle];
    };
    @try {
        [self playTrack:[VibeTestTrack withURL:_files[1]]];
        [player runSyncOnQueue:^{ player.speakers = map; }];
        NSUInteger configured = unit.configurations;
        write();
        XCTAssertEqual(player.reads, 0u);
        XCTAssertEqual(unit.configurations, configured);
        XCTAssertFalse(unit.channelMapPending);

        [player runSyncOnQueue:^{ player.speakers = @[]; }];
        [self playTrack:[self surroundTrack:2]];
        [unit waitUntilIdle];
        XCTAssertEqual(unit.format.channelCount, 2u);
        [player runSyncOnQueue:^{ player.speakers = map; }];
        write();
        XCTAssertEqualObjects(unit.channelMap, map);
        XCTAssertEqual(unit.format.channelCount, 6u);

        unit.resetMap = @[@1,@0];
        configured = unit.configurations;
        write();
        XCTAssertEqualObjects(unit.channelMap, map, @"the reset map is written again");
        XCTAssertEqual(unit.configurations, configured + 1);
    } @finally {
        [player runSyncOnQueue:^{ [player detachTestOutput]; }];
    }
}

- (void)testPlayingSpeakerChangeRebindsAndARefusalRestoresStereo {
    AVAudioFormat *pair = [[AVAudioFormat alloc] initStandardFormatWithSampleRate:kCodedRate channels:2];
    VibeMapPlayer *player = [[VibeMapPlayer alloc] initForManualRendering:pair enableFX:YES automatic:NO delegate:self];
    _player = player;
    [self settleUntil:^BOOL { return [self count:@"init"] == 1; }];
    [self playTrack:[self surroundTrack:1]];
    VibeDelayedMapUnit *unit = [VibeDelayedMapUnit new];
    [player runSyncOnQueue:^{
        player.reads = 0; // the start asked once
        [player attachOutputUnitOnQueue:unit];
        XCTAssertTrue([player fxWantedOnQueue]);
    }];
    @try {
        for (NSArray *map in @[@[@0,@1,@2,@3,@4,@5], @[@0,@1,@4,@5,@2,@3], @[@-1,@-1,@0,@1,@2,@3,@4,@5]]) {
            [player runSyncOnQueue:^{ player.speakers = map; }];
            [player followBoundDevice:unit.deviceID toRate:kCodedRate heldElsewhere:NO speakers:map];
            [player runSyncOnQueue:^{}];
            [unit waitUntilIdle];
            [player runSyncOnQueue:^{
                XCTAssertEqualObjects(unit.channelMap, map);
                XCTAssertTrue(player.stereoToolsUnavailable);
                XCTAssertFalse([player fxWantedOnQueue]);
            }];
        }
        [self settleUntil:^BOOL { return [self count:@"stereoTools"] == 1; }];
        NSArray *map = player.speakers;
        NSUInteger configured = unit.configurations;
        unit.resetMap = @[@0, @1];
        [player runSyncOnQueue:^{ [unit refreshChannelMap]; }];
        [unit waitUntilIdle];
        [player runSyncOnQueue:^{
            XCTAssertEqualObjects(unit.channelMap, map);
            XCTAssertEqual(unit.configurations, configured + 1);
            XCTAssertEqual(player.reads, 3u);
        }];

        Method bounded = class_getClassMethod(CoreAudioUtil.class, @selector(performBoundedRead:within:late:));
        IMP timeout = imp_implementationWithBlock(^BOOL(id cls, dispatch_block_t read, double wait, dispatch_block_t late) {
            return NO;
        });
        IMP original = method_setImplementation(bounded, timeout);
        @try {
            [player runSyncOnQueue:^{ [player readDevice]; }];
        } @finally {
            method_setImplementation(bounded, original);
            imp_removeBlock(timeout);
        }
        XCTAssertEqualObjects([self onQueue:@"surroundMap"], map);
        XCTAssertEqualObjects(unit.requestedChannelMap, map);
        XCTAssertEqual(unit.configurations, configured + 1);

        // Hold the player queue until the refusal and the failed start are both queued.
        unit.refuse = YES;
        __block NSUInteger failures = 0;
        void (^forward)(NSError *, uint64_t, BOOL) = unit.failureHandler;
        unit.failureHandler = ^(NSError *error, uint64_t generation, BOOL bind) {
            failures++;
            forward(error, generation, bind);
        };
        [player runSyncOnQueue:^{
            [unit refreshChannelMap];
            [unit start];
            [unit waitUntilIdle];
            XCTAssertEqual(failures, 1u);
        }];
        [player runSyncOnQueue:^{}];
        [unit waitUntilIdle];
        [player runSyncOnQueue:^{ [player adoptSpeakerMapOnQueue:nil rate:kCodedRate]; }];
        [player followBoundDevice:unit.deviceID toRate:kCodedRate heldElsewhere:NO speakers:nil];
        [player followBoundDevice:unit.deviceID toRate:kCodedRate heldElsewhere:NO speakers:map];
        [player runSyncOnQueue:^{
            XCTAssertEqual(unit.format.channelCount, 2u);
            XCTAssertFalse(player.stereoToolsUnavailable);
            XCTAssertTrue([player fxWantedOnQueue]);
            XCTAssertEqual(player.reads, 4u);
        }];
        [self settleUntil:^BOOL { return [self count:@"stereoTools"] >= 2; }];
        [player runSyncOnQueue:^{
            XCTAssertEqual(unit.configurations, configured + 3);
        }];
        XCTAssertNil([self onQueue:@"surroundMap"]);
        XCTAssertEqualObjects([self onQueue:@"refusedSurroundMap"], map);
        _capture = [NSMutableData data];
        [self render:2048];
        XCTAssertNotEqual([self indexOfFile:1 frame:2047 gain:1], NSNotFound);
        XCTAssertTrue(player.isPlaying);
        XCTAssertNil(_error);
        unit.refuse = NO;
        [player runSyncOnQueue:^{ player.speakers = @[@1,@0,@2,@3,@4,@5]; }];
        [player followBoundDevice:unit.deviceID toRate:kCodedRate heldElsewhere:NO speakers:player.speakers];
        [player runSyncOnQueue:^{}];
        [unit waitUntilIdle];
        XCTAssertEqualObjects(unit.channelMap, player.speakers);
        XCTAssertEqual(player.reads, 5u);

        // A device seen without 5.1 speakers may offer the refused layout again.
        unit.refuse = YES;
        map = @[@0,@1,@4,@5,@2,@3];
        [player runSyncOnQueue:^{ player.speakers = map; }];
        [player followBoundDevice:unit.deviceID toRate:kCodedRate heldElsewhere:NO speakers:map];
        [player runSyncOnQueue:^{}];
        [unit waitUntilIdle];
        [player runSyncOnQueue:^{}];
        [unit waitUntilIdle];
        XCTAssertEqualObjects([self onQueue:@"refusedSurroundMap"], map);
        NSUInteger reads = player.reads;
        unit.refuse = NO;
        [player followBoundDevice:unit.deviceID toRate:kCodedRate heldElsewhere:NO speakers:@[]];
        [player runSyncOnQueue:^{ XCTAssertEqual(player.reads, reads, @"already stereo, so nothing rebinds"); }];
        [player followBoundDevice:unit.deviceID toRate:kCodedRate heldElsewhere:NO speakers:map];
        [player runSyncOnQueue:^{}];
        [unit waitUntilIdle];
        XCTAssertEqualObjects(unit.channelMap, map);
        XCTAssertEqual(player.reads, reads + 1);
        XCTAssertTrue(player.isPlaying);
    } @finally {
        [unit waitUntilIdle];
        [player runSyncOnQueue:^{ [player detachTestOutput]; }];
    }
}

- (void)testASpeakerChangeKeepsThePreparedFormatAndExclusiveAccess {
    AVAudioFormat *format = VibeSurroundFormat(kCodedRate);
    VibeMapPlayer *player = [[VibeMapPlayer alloc] initForManualRendering:format enableFX:NO automatic:NO delegate:self];
    _player = player;
    [self settleUntil:^BOOL { return [self count:@"init"] == 1; }];
    [player setBitPerfectOutput:YES exclusiveOutput:YES enableFX:NO allowAnyDevice:YES];
    [self playTrack:[self surroundTrack:1]];
    VibeDelayedMapUnit *unit = [VibeDelayedMapUnit new];
    __block NSUInteger releases = 0;
    Method hog = class_getClassMethod(CoreAudioUtil.class, @selector(setHogOwnedByThisProcess:forDeviceID:));
    IMP count = imp_implementationWithBlock(^BOOL(id cls, BOOL owned, AudioDeviceID device) {
        if (!owned) releases++;
        return YES;
    });
    Method support = class_getClassMethod(CoreAudioUtil.class, @selector(supportsHogModeForDeviceID:));
    IMP supported = imp_implementationWithBlock(^BOOL(id cls, AudioDeviceID device) { return YES; });
    IMP original = method_setImplementation(hog, count), oldSupport = method_setImplementation(support, supported);
    @try {
        [player runSyncOnQueue:^{
            player.testDevice = [[AudioDevice alloc] initWithName:@"Test" uid:@"Test" deviceId:unit.deviceID
                    isSystemDefault:NO transportType:kAudioDeviceTransportTypeUSB];
            [player prepareTestOutput:unit channels:6];
            [player oweTestDevice:unit.deviceID];
        }];
        NSUInteger reads = player.reads;
        NSArray *held = @[@(unit.deviceID), @(unit.deviceID), @(unit.deviceID)];
        for (NSNumber *refuse in @[@NO, @YES]) {
            unit.refuse = refuse.boolValue;
            NSArray *map = refuse.boolValue ? @[@1,@0,@2,@3,@4,@5] : @[@0,@1,@4,@5,@2,@3];
            [player runSyncOnQueue:^{ player.speakers = map; }];
            [player followBoundDevice:unit.deviceID toRate:kCodedRate heldElsewhere:NO speakers:map];
            [player runSyncOnQueue:^{}];
            [unit waitUntilIdle];
            [player runSyncOnQueue:^{}]; // a refusal's rebind to stereo
            [unit waitUntilIdle];
            [player runSyncOnQueue:^{
                XCTAssertEqual(unit.format.channelCount, refuse.boolValue ? 2u : 6u);
                XCTAssertEqualObjects([player testObligations], held);
            }];
        }
        XCTAssertEqual(player.reads, reads + 3, @"one rebind for each change, and one for the refusal");
        XCTAssertEqual(player.writes, 0u, @"no format was restored or written again");
        XCTAssertEqual(releases, 0u);
        XCTAssertTrue(player.isPlaying);
        XCTAssertNil(_error);
    } @finally {
        [unit waitUntilIdle];
        [player runSyncOnQueue:^{ [player detachTestOutput]; }];
        method_setImplementation(hog, original);
        method_setImplementation(support, oldSupport);
        imp_removeBlock(count);
        imp_removeBlock(supported);
    }
}

- (void)testTheConfirmedMapUpdatesThePlayingReportWithoutAnotherTransportEvent {
    [self checkReportForChannels:6 surround:YES];
}

// A switch that cannot let go of the last device leaves its stream prepared.
// That stream's 24 bits say nothing of the new device, which has 16.
- (void)testTheLastDevicesFormatDoesNotCarryDoP {
    NSURL *url = [_temporary URLByAppendingPathComponent:@"dop.dsf"];
    XCTAssertTrue([VibeDSFFile(2, 1, NO, 44100, VibeDSFSine(1000, 0.5), nil) writeToURL:url atomically:NO]);
    AudioFileHandle *file = [[AudioFileHandle alloc] initForReading:url error:NULL];
    file.deliversDoP = YES;
    XCTAssertEqual(file.processingFormat.sampleRate, 176400);
    VibeMapPlayer *player = [[VibeMapPlayer alloc] initForManualRendering:[[AVAudioFormat alloc] initStandardFormatWithSampleRate:176400 channels:2]
                                                                 enableFX:NO automatic:NO delegate:self];
    _player = player;
    [self settleUntil:^BOOL { return [self count:@"init"] == 1; }];
    [player setBitPerfectOutput:YES exclusiveOutput:NO enableFX:NO allowAnyDevice:YES];

    VibeDelayedMapUnit *unit = [VibeDelayedMapUnit new];
    Method physical = class_getClassMethod(CoreAudioUtil.class, @selector(readPhysicalFormat:forStream:));
    Method release = class_getClassMethod(CoreAudioUtil.class, @selector(releaseDeviceObligation:attempt:isAbsent:));
    IMP read = imp_implementationWithBlock(^BOOL(id cls, AudioStreamBasicDescription *out, AudioStreamID stream) {
        *out = (AudioStreamBasicDescription){.mSampleRate = 176400, .mFormatID = kAudioFormatLinearPCM,
            .mFormatFlags = kAudioFormatFlagIsSignedInteger, .mBitsPerChannel = stream == 124 ? 24 : 16, .mChannelsPerFrame = 2};
        return YES;
    });
    IMP refuse = imp_implementationWithBlock(^BOOL(id cls, AudioDeviceID *deviceID, id attempt, id absent) { return NO; });
    IMP oldRead = method_setImplementation(physical, read);
    IMP oldRelease = method_setImplementation(release, refuse);
    @try {
        [player runSyncOnQueue:^{
            player.testDevice = [[AudioDevice alloc] initWithName:@"Last" uid:@"Last" deviceId:unit.deviceID
                    isSystemDefault:NO transportType:kAudioDeviceTransportTypeUSB];
            [player prepareTestOutput:unit channels:2];
            XCTAssertTrue([player testDeviceCarriesDoPOfFile:file]);
            player.testDevice = [[AudioDevice alloc] initWithName:@"New" uid:@"New" deviceId:456
                    isSystemDefault:NO transportType:kAudioDeviceTransportTypeUSB];
            XCTAssertFalse([player setPreparedDeviceOnQueue:456]);
            XCTAssertFalse([player testDeviceCarriesDoPOfFile:file]);
        }];
    } @finally {
        [player runSyncOnQueue:^{ [player detachTestOutput]; }];
        method_setImplementation(physical, oldRead);
        method_setImplementation(release, oldRelease);
        imp_removeBlock(read);
        imp_removeBlock(refuse);
    }
}

- (void)testMonoOnStereoReportsConversion { [self checkReportForChannels:1 surround:NO]; }

- (void)checkReportForChannels:(UInt32)channels surround:(BOOL)surround {
    AVAudioFormat *format = [[AVAudioFormat alloc] initStandardFormatWithSampleRate:kCodedRate
            channelLayout:[AVAudioChannelLayout layoutWithLayoutTag:surround ? kAudioChannelLayoutTag_MPEG_5_1_A : kAudioChannelLayoutTag_Stereo]];
    VibeMapPlayer *player = [[VibeMapPlayer alloc] initForManualRendering:format enableFX:NO automatic:NO delegate:self];
    _player = player;
    [self settleUntil:^BOOL { return [self count:@"init"] == 1; }];
    [_player setBitPerfectOutput:YES exclusiveOutput:NO enableFX:NO allowAnyDevice:YES];
    AVAudioFormat *source = channels == 1 ? [[AVAudioFormat alloc] initStandardFormatWithSampleRate:kCodedRate channels:1] : format;
    AVAudioPCMBuffer *samples = [[AVAudioPCMBuffer alloc] initWithPCMFormat:source frameCapacity:48000];
    samples.frameLength = samples.frameCapacity;
    NSURL *url = [_temporary URLByAppendingPathComponent:@"startup.aif"];
    XCTAssertNotNil(VibeWriteFixture(url, samples, NULL));
    [self playTrack:[VibeTestTrack withURL:url]];

    VibeDelayedMapUnit *unit = [VibeDelayedMapUnit new];
    unit.releaseMap = dispatch_semaphore_create(0);
    Method physical = class_getClassMethod(CoreAudioUtil.class, @selector(readPhysicalFormat:forStream:));
    Method route = class_getClassMethod(CoreAudioUtil.class,
            @selector(firstChannelOfStream:));
    IMP read = imp_implementationWithBlock(^BOOL(id cls, AudioStreamBasicDescription *out, AudioStreamID stream) {
        *out = *format.streamDescription;
        return YES;
    });
    IMP check = imp_implementationWithBlock(^UInt32(id cls, AudioStreamID stream) {
        return 1;
    });
    IMP oldRead = method_setImplementation(physical, read);
    IMP oldCheck = method_setImplementation(route, check);
    @try {
        [player runSyncOnQueue:^{
            player.testDevice = [[AudioDevice alloc] initWithName:@"Test" uid:@"Test" deviceId:unit.deviceID
                    isSystemDefault:NO transportType:kAudioDeviceTransportTypeUSB];
            [player prepareTestOutput:unit channels:channels];
            [player configureTestMap:surround ? @[@0, @1, @2, @3, @4, @5] : @[@0,@1] onUnit:unit];
        }];
        VibeBitPerfectStatus pending = _player.bitPerfectReport.status;
        dispatch_semaphore_signal(unit.releaseMap);
        [unit waitUntilIdle];
        [_player runSyncOnQueue:^{}];
        if (channels == 1) {
            XCTAssertEqual(player.bitPerfectReport.status, VibeBitPerfectStatusChannelConversion);
            return;
        }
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
