//
//  AudioPlayer+Pipeline.m
//  vibe-libs
//

#import "AudioPlayer+Pipeline.h"
#import "AudioPlayerInternal.h"
#import "AudioMasterBusInternal.h"
#import "AudioFX+Pipeline.h"
#import "AudioVarispeed.h"
#import "VibeMacros.h"
#if TARGET_OS_OSX
#import "OutputFormatRules.h"
#endif
#if DEBUG
#import "VibeManualRenderPump.h"
#import "AudioPlayer+Debug.h"
#endif
#include <mach/mach_time.h>
#include <stdatomic.h>
#include <unistd.h>

// Give the next track time to open before releasing the idle output.
static const NSTimeInterval kOutputIdleStopDelaySeconds = 6.0;
// Long enough for the last fade, and for the next song of an album to start
// loading, which keeps the 5.1 bus.
static const NSTimeInterval kSurroundIdleStopDelaySeconds = 0.25;
// A send's tail still ringing at the delay keeps the output, re-checked at
// this interval for at most the chain's longest tail past the delay: a
// released send rests on its own before that, and one held through the
// pause has nothing left to ring by then.
static const NSTimeInterval kOutputIdleStopTailIntervalSeconds = 1.0;
// A system stop's verdict (an interruption's pause, a route's recovery) lands
// within milliseconds of it; past this, none is coming.
static const NSTimeInterval kSystemStopVerdictSeconds = 1.0;
// An output start holding the player queue longer than this is worth a line
// even in stable builds.
static const NSTimeInterval kSlowOutputStartLogThresholdSeconds = 0.25;

@implementation AudioPlayer (Pipeline)

#pragma mark - The output unit

- (void)createOutputOnQueue {
#if DEBUG
    // With no hardware output, the pump stands in for the IO thread, at
    // real-time pace or frame-driven by a test. Even muted, hardware IO counts
    // as playing, which lets macOS pull auto-switching AirPods mid-test. With
    // silent output, the device is driven, and the buffers are zeroed after
    // the meter. The app sets both through the seam.
    VibeManualRenderPump *pump = _manualPump;
    BOOL noAudioHW = pump != nil || AudioPlayer.debugNoHardwareOutput;
    atomic_store_explicit(&_masterBus->silent, AudioPlayer.debugSilentOutput ? 1 : 0, memory_order_relaxed);
    if (noAudioHW) {
        AVAudioFormat *format = pump.format ?: [[AVAudioFormat alloc] initStandardFormatWithSampleRate:44100.0 channels:2];
        if (!pump) {
            pump = [[VibeManualRenderPump alloc] initWithFormat:format automatic:YES];
            _manualPump = pump;
        }
        // The pump is attached before the format lands: the format's FX
        // reconcile schedules its ramps through the pump, which needs its
        // queue by then. The gate is closed, so the paced pump renders
        // silence until a start.
        VibeMasterBus *master = _masterBus; // the blocks capture the pointer, never self
        [self attachPumpOnQueue:pump render:^OSStatus(AVAudioPCMBuffer *chunk, AVAudioFrameCount count) {
            chunk.frameLength = count;
            return VibeMasterBusRender(master, NULL, count, chunk.mutableAudioBufferList);
        } running:^BOOL{
            return atomic_load_explicit(&master->gate, memory_order_relaxed) != 0;
        }];
        [self setMasterBusFormatOnQueue:format];
        LogInfo(@"AudioPlayer: no hardware output, the pump renders");
        return;
    }
#endif
    [self prepareOutputOnQueue];
}

- (void)attachOutputUnitOnQueue:(AudioOutputUnit *)unit {
    _outputUnit = unit;
    __weak AudioPlayer *weakSelf = self;
    dispatch_queue_t queue = _queue;
#if TARGET_OS_OSX
    __weak AudioOutputUnit *weakUnit = unit;
    unit.channelMapReadyHandler = ^{
        dispatch_async(queue, ^{
            AudioPlayer *player = weakSelf;
            AudioOutputUnit *current = weakUnit;
            if (!player || player->_terminating || !current || player->_outputUnit != current || current.channelMapPending) return;
            NSArray *map = player->_surroundMap;
            if (map && [current.requestedChannelMap isEqual:map] && ![current.channelMap isEqual:map]) {
                // Reuse the rebind path to retain the current play intent and position.
                LogWarn(@"AudioPlayer: device %u refused its speaker map, using stereo", current.deviceID);
                player->_refusedSurroundMap = map;
                [player configureOutputDeviceOnQueue:kAudioObjectUnknown];
            }
            [player publishBitPerfectReportOnQueue];
        });
    };
#endif
    unit.failureHandler = ^(NSError *error, uint64_t runGeneration, BOOL bindRefused) {
        dispatch_async(queue, ^{
            [weakSelf outputUnitFailedOnQueue:error runGeneration:runGeneration bindRefused:bindRefused];
        });
    };
}

// Moot when a later start or stop, or another unit, owns the output. A system
// stop (iOS, no error) only stops the output: the session's verdict decides
// the transport. A refusal also parks the current voice Paused and tells the
// owning play.
- (void)outputUnitFailedOnQueue:(NSError *)error runGeneration:(uint64_t)runGeneration bindRefused:(BOOL)bindRefused {
    if (_terminating || !_outputUnit || runGeneration != _outputUnit.runGeneration) {
        return;
    }
#if TARGET_OS_OSX
    if (error && bindRefused) {
        // Before the stop, whose liveness edge republishes the bit-perfect
        // report: it must not name the refused device. The next default or
        // selection binds again rather than reading a no-op.
        [_outputUnit forgetDevice];
    }
#endif
    [self stopOutputOnQueue];
    if (!error) {
        LogInfo(@"AudioPlayer: output stopped by the system while %@; the session's verdict decides the transport",
                _state == VibePlayerStatePlaying && _voice ? @"playing" : @"not playing");
        // TRAP: never paused here. The stop can land a millisecond before its
        // interruption's Began, whose was-playing the Ended resume depends on.
        // A stop no verdict follows (iOS stops the unit seconds before it
        // delivers a media-services reset) would leave Playing published
        // over a dead output, so the pause is what is left once the verdicts
        // have had their time.
        __weak AudioPlayer *weakSelf = self;
        [self scheduleAfterSeconds:kSystemStopVerdictSeconds block:^{
            AudioPlayer *strongSelf = weakSelf;
            if (!strongSelf || strongSelf->_terminating || strongSelf->_state != VibePlayerStatePlaying
                    || !strongSelf->_voice || [strongSelf renderingOnQueue]) {
                return;
            }
            LogWarn(@"AudioPlayer: no verdict followed the system's stop; pausing");
            [strongSelf pauseCurrentVoiceOnQueue];
        }];
        return;
    }
    if (_state == VibePlayerStatePlaying && _voice) {
        [self pauseCurrentVoiceOnQueue];
    }
    [self sendDelegateError:VibeAudioError(bindRefused ? VibeAudioErrorDeviceUnavailable : VibeAudioErrorEngineStartFailed,
                                           @"Could not start the audio output", error)
           forSubmittedPlay:_activeSubmittedPlayIdentifier];
}

- (NSDictionary<NSString *, NSNumber *> *)outputUnitCountersOnQueue {
    return @{@"dropouts": @(_outputUnit.dropouts), @"renderCycles": @(_outputUnit.renderCycles),
             @"renderMeanMicros": @(_outputUnit.renderMeanMicroseconds),
             @"renderMaxMicros": @(_outputUnit.renderMaxMicroseconds)};
}

// The pipeline's format changed: the master bus follows, the FX chain is
// re-hosted at it, and the meter, which analyzes at one rate for its life,
// is replaced. The bus is the source segment's to rebuild.
- (void)setMasterBusFormatOnQueue:(AVAudioFormat *)format {
    os_unfair_lock_lock(&_stateLock);
    AVAudioFormat *old = _masterFormat;
    _masterFormat = format;
    os_unfair_lock_unlock(&_stateLock);
    // Read after the unlock, so the old format is released outside the lock.
    if (old.sampleRate != format.sampleRate) {
        run_on_main_thread({
            id<AudioPlayerDelegate> delegate = self.delegate;
            if ([delegate respondsToSelector:@selector(audioPlayerDidChangeListeningSampleRate:)]) {
                [delegate audioPlayerDidChangeListeningSampleRate:self];
            }
        });
    }
    atomic_store_explicit(&_masterBus->channels, format.channelCount, memory_order_relaxed);
    mach_timebase_info_data_t timebase = {0};
    mach_timebase_info(&timebase);
    atomic_store_explicit(&_masterBus->hostTicksPerFrame, 1e9 * timebase.denom / ((double)timebase.numer * format.sampleRate),
                          memory_order_relaxed);
    [self reconcileFXOnQueue];
    if (VibeFormatIsSurround(old) != VibeFormatIsSurround(format)) {
        run_on_main_thread({
            id<AudioPlayerDelegate> delegate = self.delegate;
            if ([delegate respondsToSelector:@selector(audioPlayerDidChangeStereoToolsUnavailable:)]) {
                [delegate audioPlayerDidChangeStereoToolsUnavailable:self];
            }
        });
    }
    if (_levelMeter && _levelMeter.sampleRate != format.sampleRate) {
        [self dropLevelMeterOnQueue];
        [self applyLevelMeterOnQueue];
    }
}

- (AVAudioFormat *)masterBusFormatOnQueue {
    return _masterFormat;
}

- (BOOL)fxWantedOnQueue {
    return _fxEnabled && !VibeFormatIsSurround(_masterFormat) && ![self bitPerfectOnQueue];
}

// The chain is in the render only while it is connected: the pointer is
// withdrawn before the segment is reset or re-hosted — the disconnect waits
// the render out — and published once the units are up, so a disconnected
// segment costs the render nothing, not even its stages' flags.
- (void)reconcileFXOnQueue {
    if (!_masterFormat) {
        return;
    }
    atomic_store_explicit(&_masterBus->chain, NULL, memory_order_seq_cst);
    [self.fx setConnected:[self fxWantedOnQueue] format:_masterFormat maximumFrameCount:kVibeMasterBusMaxFrames];
    if (self.fx.connected) {
        atomic_store_explicit(&_masterBus->chain, self.fx.chain, memory_order_release);
    }
}

- (BOOL)resumeOutputAfterEditOnQueue:(BOOL)wasPlaying reason:(NSString *)reason {
    if (wasPlaying) {
        NSError *startError = nil;
        if (![self startOutputOnQueue:&startError]) {
            [self pauseCurrentVoiceOnQueue];
            [self sendDelegateError:VibeAudioError(VibeAudioErrorEngineStartFailed,
                    [NSString stringWithFormat:@"Could not restart playback (%@)", reason], startError)];
            return NO;
        }
        [self armSignalProbeOnQueue:reason];
    }
    else if (_state == VibePlayerStatePaused) {
        [self scheduleOutputIdleStopOnQueue];
    }
    return YES;
}

- (void)applyLevelMeterOnQueue {
    BOOL wanted = _levelsWanted || self.signalProbeWanted;
    if (wanted) {
        if (!_levelMeter && _levelPublisher && _masterFormat) {
            _levelMeter = [[AudioLevelMeter alloc] initWithFormat:_masterFormat publisher:_levelPublisher
                                            normalizationMode:_levelNormalizationMode];
        }
        if (!_levelMeter || _levelMeter.installed) {
            return;
        }
        [_levelMeter install];
        atomic_store_explicit(&_masterBus->meter, _levelMeter.meter, memory_order_seq_cst);
        if (_state == VibePlayerStatePlaying && _voice) {
            [self armSignalProbeOnQueue:@"meter installed during playback"];
        }
    }
    else if (_levelMeter.installed) {
        // The pointer goes first; a render already inside publishes once
        // more into the session this ends, which the publisher drops.
        atomic_store_explicit(&_masterBus->meter, NULL, memory_order_seq_cst);
        [_levelMeter remove];
    }
}

- (void)dropLevelMeterOnQueue {
    AudioLevelMeter *meter = _levelMeter;
    if (!meter) {
        return;
    }
    atomic_store_explicit(&_masterBus->meter, NULL, memory_order_seq_cst);
    [meter remove];
    _levelMeter = nil;
    // The render may still be using the meter's storage.
    [self afterRenderLeavesOnQueue:^{ (void)meter; }];
}

// Called after the withdrawal is published, so a render seen outside is
// outside for good. TRAP: NO means a render is still inside; the caller must
// not free or reset anything it could be inside — the timeout is never
// permission. Teardowns go through afterRenderLeavesOnQueue:.
- (BOOL)waitForRenderToLeaveOnQueue {
    VibeMasterBus *master = _masterBus;
    uint64_t frames = atomic_load_explicit(&master->frames, memory_order_relaxed);
    // One bound per stuck render: still inside, with no slice finished since
    // the last timeout, it is the same render, and this teardown parks at once.
    if (_renderStuck && frames == _renderStuckFrames && VibeMasterBusRenderInside(master)) {
        return NO;
    }
    for (int spin = 0; spin < kRenderLeaveSpinLimit; spin++) {
        if (!VibeMasterBusRenderInside(master)) {
            _renderStuck = NO;
            [self runRenderLeaveWorkOnQueue];
            return YES;
        }
        usleep(kRenderLeaveSpinMicroseconds);
    }
    _renderStuck = YES;
    _renderStuckFrames = frames;
    LogError(@"AudioPlayer: a render did not leave the pipeline within %d ms; its teardowns wait for it",
             (int)(kRenderLeaveSpinLimit * kRenderLeaveSpinMicroseconds / 1000));
    return NO;
}

- (void)afterRenderLeavesOnQueue:(dispatch_block_t)work {
    if ([self waitForRenderToLeaveOnQueue]) {
        work();
        return;
    }
    [_renderLeaveWork addObject:[work copy]];
}

// The parked teardowns, in order; the caller has just seen the render
// outside the pipeline.
- (void)runRenderLeaveWorkOnQueue {
    if (_renderLeaveWork.count == 0) {
        return;
    }
    NSArray<dispatch_block_t> *work = [_renderLeaveWork copy];
    [_renderLeaveWork removeAllObjects];
    for (dispatch_block_t block in work) {
        block();
    }
}

// The bus leaves the render and dies with every voice; the caller decided
// nothing was audible.
- (void)dropVoiceBusOnQueue {
    AudioVoiceBus *old = _voiceBus;
    if (!old) {
        return;
    }
    atomic_store_explicit(&_masterBus->mix, NULL, memory_order_seq_cst);
    // TRAP: the new voice takes the same AudioFileHandle, and the old bus's
    // decoder may be inside a read of it (its queued turns retain the bus).
    // Its files are withheld from the new bus until it leaves them
    // (retiredDecoderLeftOnQueue:), so two decoders never move one cursor.
    // Never joined: a read on a stalled mount would hold the player queue for
    // the whole stall.
    NSSet<AudioFileHandle *> *files = old.filesInUse;
    for (AudioFileHandle *file in files) {
        [_retiredDecoderFiles addObject:file];
    }
    os_unfair_lock_lock(&_stateLock);
    _voiceBus = nil;
    os_unfair_lock_unlock(&_stateLock);
    __weak AudioPlayer *weakSelf = self;
    [old stopReadingThen:^{ [weakSelf retiredDecoderLeftOnQueue:files]; }];
    [_retiringVoices removeAllObjects];
    [self unpublishVoiceOnQueue];
    // The slots' rings are freed with the bus, which a render may still be inside.
    [self afterRenderLeavesOnQueue:^{ (void)old; }];
}

// A retired bus's decoder has left its files: the current bus may read the
// ones no other retired decoder is still inside, and a successor refused
// while its file was withheld may queue now.
- (void)retiredDecoderLeftOnQueue:(NSSet<AudioFileHandle *> *)files {
    for (AudioFileHandle *file in files) {
        [_retiredDecoderFiles removeObject:file];
        if ([_retiredDecoderFiles countForObject:file] == 0) {
            [_voiceBus allowReadsOfFile:file];
        }
    }
    [self maybeArmSuccessorOnQueue];
}

#if !TARGET_OS_OSX
// The iOS media-services reset: every audio object is dead and must not be
// messaged. The unit is told so, and released: its end only disposes it, as
// the reset contract asks. The park and pending open go too, since their
// handles would be dead. createOutputOnQueue rebuilds.
- (void)dropOutputBoundStateOnQueue {
    if (_drainTimer) {
        dispatch_source_cancel(_drainTimer);
        _drainTimer = nil;
    }
    atomic_store_explicit(&_masterBus->gate, 0, memory_order_seq_cst);
    atomic_store_explicit(&_masterBus->chain, NULL, memory_order_seq_cst);
    [self.fx markDead];
    [self dropVoiceBusOnQueue];
    [self dropLevelMeterOnQueue];
    [_outputUnit markDead];
    _outputUnit = nil;
    [self publishOutputIdleOnQueue:YES];
    [self refreshOutputAudioActiveOnQueue];
    [self cancelPlayOpenOnQueue];
    [self clearPrefetchOnQueue];
    [_pendingRequest invalidate];
    [self clearSuccessorOnQueue];
}
#endif


- (BOOL)renderingOnQueue {
    return atomic_load_explicit(&_masterBus->gate, memory_order_relaxed) != 0
            && (![self drivesOutputDeviceOnQueue] || _outputUnit.running);
}

// TRAP: the gate is read before the door. A render that takes the door after
// the door reads empty reads the gate after it, and finds it shut.
- (BOOL)renderStoppedOnQueue {
    return atomic_load_explicit(&_masterBus->gate, memory_order_seq_cst) == 0
            && !VibeMasterBusRenderInside(_masterBus);
}

- (uint64_t)renderedFramesOnQueue {
    return atomic_load_explicit(&_masterBus->frames, memory_order_acquire)
            + atomic_load_explicit(&_masterBus->pendingFrames, memory_order_acquire);
}

- (AudioTimeStamp)outputRenderTimeOnQueue {
    AudioTimeStamp time = {0};
    if (_masterFormat) {
        time.mSampleTime = (Float64)[self renderedFramesOnQueue];
        time.mFlags = kAudioTimeStampSampleTimeValid;
    }
    return time;
}

- (BOOL)varispeedPresentOnQueue {
    return atomic_load_explicit(&_masterBus->varispeed, memory_order_relaxed) != NULL;
}

- (uint64_t)renderRefusalsOnQueue {
    return atomic_load_explicit(&_masterBus->refusedRenders, memory_order_relaxed);
}

- (void)clearRenderRefusalsOnQueue {
    atomic_store_explicit(&_masterBus->refusedRenders, 0, memory_order_relaxed);
}

- (NSTimeInterval)varispeedLatencyOnQueue {
    VibeVarispeed *varispeed = atomic_load_explicit(&_masterBus->varispeed, memory_order_relaxed);
    return varispeed ? VibeVarispeedDelayFrames(varispeed) / _masterFormat.sampleRate : 0;
}

- (NSTimeInterval)listeningLatencyOnQueue {
    VibeListeningStage *stage = atomic_load_explicit(&_masterBus->listening, memory_order_relaxed);
    return stage ? VibeListeningStageLatency(stage) : 0;
}

- (NSTimeInterval)loudnessLatencyOnQueue {
    VibeLoudnessEqualizer *loudness = atomic_load_explicit(&_masterBus->loudness, memory_order_relaxed);
    return loudness ? VibeLoudnessEqualizerLatencyFrames(loudness) / VibeLoudnessEqualizerSampleRate(loudness) : 0;
}

#pragma mark - The source segment

- (BOOL)ensureSourceSegmentOnQueueRebuilt:(BOOL *)rebuilt {
    if (rebuilt) {
        *rebuilt = NO;
    }
    AVAudioFormat *busFormat = _masterFormat;
    if (!busFormat) {
        return NO;
    }
    // The bus always runs at the output's format, so a mode toggle or an
    // output rate change rebuilds it; the varispeed exists only for ordinary
    // playback on macOS, where pitch can leave zero.
#if TARGET_OS_OSX
    BOOL wantVarispeed = ![self bitPerfectOnQueue];
#else
    BOOL wantVarispeed = NO;
#endif
    if (_voiceBus && VibePCMFormatsMatch(_voiceBus.format, busFormat) && [self varispeedPresentOnQueue] == wantVarispeed) {
        [self applyListeningOnQueue];
        [self applyLoudnessOnQueue];
        [self applyLoudnessCompensationOnQueue];
        [self applyDitherOnQueue];
        return YES;
    }
    // Every voice dies with the old segment; the callers made sure none was
    // audible. The bus pointer is written under the lock the position getter
    // reads it under.
    [self stopOutputOnQueue];
    [self dropVoiceBusOnQueue];
    VibeVarispeed *old = atomic_exchange_explicit(&_masterBus->varispeed, NULL, memory_order_seq_cst);
    if (old) {
        [self afterRenderLeavesOnQueue:^{ VibeVarispeedFree(old); }];
    }
#if DEBUG
    BOOL inlineDecoding = _manualPump != nil && ![(VibeManualRenderPump *)_manualPump automatic];
#else
    BOOL inlineDecoding = NO;
#endif
    AudioVoiceBus *bus = [[AudioVoiceBus alloc] initWithFormat:busFormat queue:_queue inlineDecoding:inlineDecoding];
    if (!bus) {
        LogError(@"AudioPlayer: no voice bus for %@", busFormat);
        return NO;
    }
    __weak AudioPlayer *weakSelf = self;
    bus.needsDrain = ^{ [weakSelf drainVoiceBusOnQueue]; };
    for (AudioFileHandle *file in _retiredDecoderFiles) {
        [bus withholdReadsOfFile:file];
    }
    if (wantVarispeed) {
        VibeVarispeed *varispeed = VibeVarispeedCreate(VibeMasterBusChannels(_masterBus), kVibeMasterBusMaxFrames);
        if (!varispeed) {
            return NO;
        }
        atomic_store_explicit(&_masterBus->varispeed, varispeed, memory_order_release);
    }
    os_unfair_lock_lock(&_stateLock);
    _voiceBus = bus;
    _busSampleRate = busFormat.sampleRate;
    float pitch = _pitch;
    os_unfair_lock_unlock(&_stateLock);
    atomic_store_explicit(&_masterBus->mix, bus.mix, memory_order_release);
    [self applyPitchOnQueue:pitch];
    [self applyListeningOnQueue];
    [self applyLoudnessOnQueue];
    [self applyLoudnessCompensationOnQueue];
    [self applyDitherOnQueue];
    if (rebuilt) {
        *rebuilt = YES;
    }
    return YES;
}

// A Loading track's open starts itself; a Stopped one is not resurrected.
- (BOOL)reconcileSourceSegmentOnQueue {
    VibePendingPlaybackIntent intent = VibePendingPlaybackIntentMake(0, NO);
    AudioFileHandle *file = _file;
    BOOL restore = _state != VibePlayerStateLoading && file && [self getPlaybackIntent:&intent forTrack:nil];
    BOOL rebuilt = NO;
    if (![self ensureSourceSegmentOnQueueRebuilt:&rebuilt]) {
        return NO;
    }
    if (!rebuilt || !restore) {
        return YES;
    }
    [self revoiceOnQueueAtPosition:intent.position];
    return YES;
}

- (BOOL)followOutputFormatOnQueue:(AVAudioFormat *)format {
    if (!format || (_masterFormat && VibePCMFormatsMatch(_masterFormat, format))) {
        return YES;
    }
    BOOL wasPlaying = _state == VibePlayerStatePlaying && _voice != 0;
    [self stopOutputOnQueue];
    BOOL followed = NO;
#if DEBUG
    VibeManualRenderPump *pump = _manualPump;
    if (pump) {
        followed = [pump adoptFormat:format];
        if (followed) {
            [self setMasterBusFormatOnQueue:format];
        }
    }
    else
#endif
    {
        followed = [self adoptOutputFormatOnQueue:format];
    }
    if (!followed) {
        return NO;
    }
    if (![self reconcileSourceSegmentOnQueue]) {
        NSError *error = [self errorAboutCurrentPlayOnQueue:VibeAudioError(VibeAudioErrorEngineStartFailed,
                @"Could not restore the track at the output's new format", nil)];
        [self resetToStoppedStateOnQueue];
        [self sendDelegateError:error];
        return NO;
    }
    if (![self resumeOutputAfterEditOnQueue:wasPlaying reason:@"output format change"]) {
        return NO;
    }
    [self maybeArmSuccessorOnQueue];
    LogInfo(@"AudioPlayer: the pipeline follows the output to %.0f Hz", format.sampleRate);
    return YES;
}

// The published pitch onto the varispeed. A table it replaced is freed
// once the render no longer uses it.
- (void)applyPitchOnQueue:(float)pitch {
    VibeVarispeed *varispeed = atomic_load_explicit(&_masterBus->varispeed, memory_order_relaxed);
    if (!varispeed) {
        return;
    }
    VibeVarispeedTable *replaced = NULL;
    if (!VibeVarispeedSetPitch(varispeed, pitch, &replaced)) {
        LogError(@"AudioPlayer: no varispeed kernel for %+.2f%%; the last one stays", pitch);
    }
    if (replaced) {
        [self afterRenderLeavesOnQueue:^{ VibeVarispeedRetire(varispeed, replaced); }];
    }
}

- (void)applyLoudnessOnQueue {
    AVAudioFormat *format = _masterFormat;
#if TARGET_OS_OSX
    BOOL allowed = format != nil && ![self bitPerfectOnQueue];
#else
    BOOL allowed = format != nil;
#endif
    os_unfair_lock_lock(&_stateLock);
    BOOL enabled = _loudnessEqualization;
    os_unfair_lock_unlock(&_stateLock);
    uint32_t channels = VibeMasterBusChannels(_masterBus);
    VibeLoudnessEqualizer *loudness = atomic_load_explicit(&_masterBus->loudness, memory_order_relaxed);
    BOOL fits = loudness && VibeLoudnessEqualizerChannels(loudness) == channels
            && VibeLoudnessEqualizerSampleRate(loudness) == format.sampleRate;
    if (loudness && (!allowed || !fits)) {
        VibeLoudnessEqualizer *old = atomic_exchange_explicit(&_masterBus->loudness, NULL, memory_order_seq_cst);
        [self afterRenderLeavesOnQueue:^{ VibeLoudnessEqualizerFree(old); }];
        loudness = NULL;
    }
    if (!allowed) {
        return;
    }
    // Built at the first turn on, and kept once off, so the switch can fade out.
    if (!loudness) {
        if (!enabled) {
            return;
        }
        loudness = VibeLoudnessEqualizerCreate(channels, format.sampleRate);
        if (!loudness) {
            LogError(@"AudioPlayer: no loudness stage for %u channels at %.0f Hz", channels, format.sampleRate);
            return;
        }
        atomic_store_explicit(&_masterBus->loudness, loudness, memory_order_release);
    }
    VibeLoudnessEqualizerSetEnabled(loudness, enabled);
}

// How far below the reference level the music plays: the fader's cube law in
// dB, and the device's own volume. 0 with the setting off.
- (double)loudnessCompensationAttenuationOnQueue {
    os_unfair_lock_lock(&_stateLock);
    BOOL enabled = _loudnessCompensation;
    os_unfair_lock_unlock(&_stateLock);
    if (!enabled) {
        return 0;
    }
    float volume = self.volume;
    double attenuation = (volume > 0 ? -60.0 * log10(volume) : kVibeLoudnessCompensationMaxAttenuationDB)
            - _deviceVolumeDecibels;
    return MIN(MAX(attenuation, 0), kVibeLoudnessCompensationMaxAttenuationDB);
}

- (void)applyLoudnessCompensationOnQueue {
    AVAudioFormat *format = _masterFormat;
#if TARGET_OS_OSX
    BOOL allowed = format != nil && ![self bitPerfectOnQueue];
#else
    BOOL allowed = format != nil;
#endif
    uint32_t channels = VibeMasterBusChannels(_masterBus);
    VibeLoudnessCompensation *compensation = atomic_load_explicit(&_masterBus->compensation, memory_order_relaxed);
    BOOL fits = compensation && VibeLoudnessCompensationChannels(compensation) == channels
            && VibeLoudnessCompensationSampleRate(compensation) == format.sampleRate;
    if (compensation && (!allowed || !fits)) {
        VibeLoudnessCompensation *old = atomic_exchange_explicit(&_masterBus->compensation, NULL, memory_order_seq_cst);
        [self afterRenderLeavesOnQueue:^{ VibeLoudnessCompensationFree(old); }];
        compensation = NULL;
    }
    if (!allowed) {
        return;
    }
    double attenuation = [self loudnessCompensationAttenuationOnQueue];
    // Built at the first attenuation, and kept at full volume or off, so the
    // change fades out.
    if (!compensation) {
        if (attenuation == 0) {
            return;
        }
        compensation = VibeLoudnessCompensationCreate(channels, format.sampleRate);
        if (!compensation) {
            LogError(@"AudioPlayer: no loudness compensation for %u channels at %.0f Hz", channels, format.sampleRate);
            return;
        }
        atomic_store_explicit(&_masterBus->compensation, compensation, memory_order_release);
    }
    if (attenuation != VibeLoudnessCompensationAttenuationDB(compensation)
            && !VibeLoudnessCompensationSetAttenuation(compensation, attenuation)) {
        LogError(@"AudioPlayer: no loudness compensation filters; the last ones play on");
    }
}

- (void)applyDitherOnQueue {
    if (!_masterBus->dither) {
        return;
    }
#if TARGET_OS_OSX
    os_unfair_lock_lock(&_stateLock);
    BOOL enabled = _dither;
    os_unfair_lock_unlock(&_stateLock);
    VibeDitherSetBits(_masterBus->dither, enabled ? _outputBits : 0);
#else
    VibeDitherSetBits(_masterBus->dither, 0);
#endif
}

- (void)setOutputBitsOnQueue:(uint32_t)bits deviceVolumeDecibels:(double)decibels {
    _outputBits = bits;
    double level = decibels == -INFINITY ? -kVibeLoudnessCompensationMaxAttenuationDB
            : (isfinite(decibels) ? fmin(0, decibels) : 0);
    BOOL changed = level != _deviceVolumeDecibels;
    _deviceVolumeDecibels = level;
    [self applyDitherOnQueue];
    [self applyLoudnessCompensationOnQueue];
    if (changed) {
        run_on_main_thread({
            id<AudioPlayerDelegate> delegate = self.delegate;
            if ([delegate respondsToSelector:@selector(audioPlayer:didChangeDeviceVolumeDecibels:)]) {
                [delegate audioPlayer:self didChangeDeviceVolumeDecibels:level];
            }
        });
    }
}

- (void)applyListeningOnQueue {
    AVAudioFormat *format = _masterFormat;
#if TARGET_OS_OSX
    BOOL allowed = format != nil && ![self bitPerfectOnQueue];
#else
    BOOL allowed = format != nil;
#endif
    uint32_t channels = VibeMasterBusChannels(_masterBus);
    VibeListeningSettings *settings = VibeFormatIsSurround(format) ? self.listening.settingsWithoutChannelTools : self.listening;
    VibeListeningStage *listening = atomic_load_explicit(&_masterBus->listening, memory_order_relaxed);
    BOOL fits = listening && VibeListeningStageChannels(listening) == channels
            && VibeListeningStageSampleRate(listening) == format.sampleRate;
    // A stage created just for the meter has no program to fade out.
    BOOL needsEffects = !settings.neutral;
    BOOL wanted = needsEffects || _outputMeterWanted;
    if (listening && (!allowed || !fits || (!wanted && !_listeningPublished))) {
        // A UI meter read holds this lock until it has copied the snapshot.
        os_unfair_lock_lock(&_stateLock);
        VibeListeningStage *old = atomic_exchange_explicit(&_masterBus->listening, NULL, memory_order_seq_cst);
        os_unfair_lock_unlock(&_stateLock);
        [self afterRenderLeavesOnQueue:^{ VibeListeningStageFree(old); }];
        listening = NULL;
        _listeningPublished = nil;
    }
    BOOL create = !listening && allowed && wanted;
    if (create) {
        listening = VibeListeningStageCreate(channels, format.sampleRate);
        if (!listening) {
            LogError(@"AudioPlayer: no listening stage for %u channels at %.0f Hz", channels, format.sampleRate);
        }
    }
    if (listening) {
        VibeListeningStageSetMeterEnabled(listening, _outputMeterWanted);
        // Every open re-applies, so only a change builds new filters.
        if ((needsEffects || _listeningPublished) && ![settings isEqual:_listeningPublished]) {
            if (VibeListeningStageSetSettings(listening, settings)) {
                _listeningPublished = settings;
            }
            else {
                LogError(@"AudioPlayer: no listening filters; the last settings play on");
            }
        }
        if (create) atomic_store_explicit(&_masterBus->listening, listening, memory_order_release);
    }
    [self updateListeningClippingOnQueue];
}

- (void)updateListeningClippingOnQueue {
    VibeListeningStage *listening = atomic_load_explicit(&_masterBus->listening, memory_order_relaxed);
    BOOL clipping = listening && VibeListeningStageClipping(listening);
    os_unfair_lock_lock(&_stateLock);
    BOOL changed = _listeningClipping != clipping;
    _listeningClipping = clipping;
    os_unfair_lock_unlock(&_stateLock);
    if (!changed) {
        return;
    }
    run_on_main_thread({
        id<AudioPlayerDelegate> delegate = self.delegate;
        if ([delegate respondsToSelector:@selector(audioPlayerDidChangeListeningClipping:)]) {
            [delegate audioPlayerDidChangeListeningClipping:self];
        }
    });
}

#pragma mark - Starting and stopping

- (BOOL)startOutputOnQueue:(NSError **)outError {
    if (outError) {
        *outError = nil;
    }
    if (_terminating) {
        return NO;
    }
    _outputIdleStopGeneration++; // playback is starting: cancel any pending idle stop
    // Before the unit can run, and kept by a failed start: only the idle
    // stop its caller re-arms answers idle again.
    [self publishOutputIdleOnQueue:NO];
    if (![self renderingOnQueue]) {
        // TRAP: only the manual pump may start without an output unit;
        // otherwise Playing and didStartPlaying: publish with no callback to
        // advance the voice, and the delegate gets neither audio nor an error.
        atomic_store_explicit(&_masterBus->volumeSnap, 1, memory_order_release);
        atomic_store_explicit(&_masterBus->soundEffectsProcessing, false, memory_order_relaxed);
        atomic_store_explicit(&_masterBus->gate, 1, memory_order_seq_cst);
        NSError *error = nil;
        uint64_t startedAt = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
        BOOL started = ![self drivesOutputDeviceOnQueue] || [self startOutputUnitOnQueueWithError:&error];
        NSTimeInterval seconds = (double)(clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - startedAt) / NSEC_PER_SEC;
        BOOL slow = seconds > kSlowOutputStartLogThresholdSeconds;
        LogTiming(slow, @"AudioPlayer: %@output start %.3fs on the player queue",
                  slow ? @"slow " : @"", seconds);
        if (!started) {
            atomic_store_explicit(&_masterBus->gate, 0, memory_order_seq_cst);
            if (outError) {
                *outError = error;
            }
            return NO;
        }
    }
    [self applyLevelMeterOnQueue];
    [self refreshOutputAudioActiveOnQueue];
    [self updateDrainTimerOnQueue];
    [self noteOutputEdgeOnQueue];
    return YES;
}

- (void)stopOutputOnQueue {
    [_outputUnit stop];
    atomic_store_explicit(&_masterBus->gate, 0, memory_order_seq_cst);
    [self waitForRenderToLeaveOnQueue]; // the join a stop offers its callers; a stuck render's teardowns defer themselves
    BOOL renderStopped = [self renderStoppedOnQueue];
    for (NSNumber *voice in _retiringVoices) {
        [_voiceBus killVoice:voice.unsignedLongLongValue renderStopped:renderStopped];
    }
    [self refreshOutputAudioActiveOnQueue];
    [self updateDrainTimerOnQueue];
    [self noteOutputEdgeOnQueue];
}

- (void)scheduleOutputIdleStopOnQueue {
    if (_terminating) {
        return;
    }
    // The stereo tools are off while the bus is 5.1, so it goes back to stereo
    // once no surround song is loaded.
    BOOL surroundOver = _state == VibePlayerStateStopped && VibeFormatIsSurround(_masterFormat);
    [self armOutputIdleStopOnQueueAfter:surroundOver ? kSurroundIdleStopDelaySeconds : kOutputIdleStopDelaySeconds
                             generation:++_outputIdleStopGeneration waited:0];
}

// `waited` is how long the stop has already held for a tail past the delay.
- (void)armOutputIdleStopOnQueueAfter:(NSTimeInterval)seconds generation:(uint64_t)generation waited:(NSTimeInterval)waited {
    __weak AudioPlayer *weakSelf = self;
    [self scheduleAfterSeconds:seconds block:^{
        AudioPlayer *strongSelf = weakSelf;
        if (!strongSelf || generation != strongSelf->_outputIdleStopGeneration) {
            return;
        }
        os_unfair_lock_lock(&strongSelf->_stateLock);
        VibePlayerState state = strongSelf->_state;
        os_unfair_lock_unlock(&strongSelf->_stateLock);
        // Only a still-idle player stops the output. Loading counts as busy,
        // because the in-flight open's settlement wants a warm output. A
        // paused voice keeps its state; resume restarts the output.
        if (state != VibePlayerStateStopped && state != VibePlayerStatePaused) {
            return;
        }
        // A ringing send tail keeps the output, bounded by the longest
        // declared tail so a send held through the pause cannot hold the
        // device.
        AudioFX *fx = strongSelf.fx;
        if (fx.sendsActive && waited < fx.longestTailSeconds) {
            if (waited == 0) {
                LogInfo(@"AudioPlayer: the idle stop waits for an FX tail, at most %.1f s", fx.longestTailSeconds);
            }
            [strongSelf armOutputIdleStopOnQueueAfter:kOutputIdleStopTailIntervalSeconds generation:generation
                                               waited:waited + kOutputIdleStopTailIntervalSeconds];
            return;
        }
        [strongSelf stopOutputOnQueue];
#if TARGET_OS_OSX
        if (state == VibePlayerStateStopped && VibeFormatIsSurround(strongSelf->_masterFormat)) {
            [strongSelf followSongChannelsOnQueueForFile:nil];
        }
#endif
        // On iOS the release returns with the unit's stop landed. That lets
        // the app release the session on the edge below.
        [strongSelf releaseIdleOutputUnitOnQueue];
        [strongSelf publishOutputIdleOnQueue:YES];
    }];
}

#pragma mark - The drain

- (void)drainVoiceBusOnQueue {
    if (_renderLeaveWork.count && !VibeMasterBusRenderInside(_masterBus)) {
        [self runRenderLeaveWorkOnQueue]; // a render that left late is followed within a drain interval
    }
    AudioVoiceBus *bus = _voiceBus;
    if (!bus) {
        return;
    }
    [self republishEstimatedWindowOnQueue];
    [bus drainWithOutputRunning:[self renderingOnQueue] handler:^(VibeVoiceID voice, VibeVoiceEvent event) {
        [self handleVoiceEventOnQueue:event voice:voice];
    }];
    [self updateBufferingOnQueue];
    [self maybeCrossfadeIntoParkOnQueue];
    [self updateListeningClippingOnQueue];
    [self publishOutputLatencyOnQueue];
    [self noteDrainOnQueue];
    [self updateDrainTimerOnQueue];
}

// Signal path curves share a log axis from 20 Hz to 20 kHz, ending at Nyquist on lower-rate outputs.
static NSArray<NSNumber *> *VibePathResponse(double rate, double (^gainDB)(double hz)) {
    const NSUInteger count = 65;
    NSMutableArray *points = [NSMutableArray arrayWithCapacity:count];
    double octaves = log2(fmin(20000, rate / 2) / 20);
    for (NSUInteger i = 0; i < count; i++) {
        [points addObject:@(gainDB(20 * exp2(octaves * i / (count - 1))))];
    }
    return points;
}

- (NSDictionary<NSString *, id> *)pipelineRenderSnapshotOnQueueIncludingCurves:(BOOL)includeCurves {
    VibeMasterBus *master = _masterBus;
    VibeVarispeed *varispeed = atomic_load_explicit(&master->varispeed, memory_order_relaxed);
    NSDictionary *varispeedStage = @{
        @"stage": @"varispeed", @"present": @(varispeed != NULL),
        @"wanted": @(varispeed && VibeVarispeedWanted(varispeed)),
        @"engaged": @(varispeed && VibeVarispeedEngaged(varispeed)),
        @"pitch": @(self.pitch),
        @"rate": @(varispeed ? VibeVarispeedRatio(varispeed) : 1),
        @"latencySeconds": @([self varispeedLatencyOnQueue]),
        @"latencyFrames": @(varispeed ? VibeVarispeedDelayFrames(varispeed) : 0),
        @"renders": @(varispeed ? VibeVarispeedRenders(varispeed) : 0),
        @"historyWrites": @(varispeed ? VibeVarispeedHistoryWrites(varispeed) : 0),
    };

    VibeLoudnessEqualizer *loudness = atomic_load_explicit(&master->loudness, memory_order_relaxed);
    NSDictionary *loudnessStage = @{
        @"stage": @"loudness", @"present": @(loudness != NULL),
        @"enabled": @(self.loudnessEqualization),
        @"engaged": @(loudness && VibeLoudnessEqualizerEngaged(loudness)),
        @"gain": @(loudness ? VibeLoudnessEqualizerGain(loudness) : 1),
        @"limiterGain": @(loudness ? VibeLoudnessEqualizerLimiterGain(loudness) : 1),
        @"sampleRate": @(loudness ? VibeLoudnessEqualizerSampleRate(loudness) : 0),
        @"latencySeconds": @([self loudnessLatencyOnQueue]),
        @"renders": @(loudness ? VibeLoudnessEqualizerRenders(loudness) : 0),
    };

    VibeListeningStage *listening = atomic_load_explicit(&master->listening, memory_order_relaxed);
    NSDictionary *listeningStage = @{
        @"stage": @"listening", @"present": @(listening != NULL),
        @"neutral": @(self.listening.neutral),
        @"engaged": @(listening && VibeListeningStageEngaged(listening)),
        @"clips": @(listening ? VibeListeningStageClips(listening) : 0),
        @"clipping": @(listening && VibeListeningStageClipping(listening)),
        @"sampleRate": @(listening ? VibeListeningStageSampleRate(listening) : 0),
        @"renders": @(listening ? VibeListeningStageRenders(listening) : 0),
    };

    VibeLoudnessCompensation *compensation = atomic_load_explicit(&master->compensation, memory_order_relaxed);
    // A paused player can publish a new curve with no callback to take it.
    double bass = 0;
    if (compensation) {
        bass = _state == VibePlayerStatePlaying && [self renderingOnQueue]
                ? VibeLoudnessCompensationRenderedBassBoostDB(compensation) : VibeLoudnessCompensationBassBoostDB(compensation);
    }
    NSDictionary *compensationStage = @{
        @"stage": @"loudnessCompensation", @"present": @(compensation != NULL),
        @"enabled": @(self.loudnessCompensation),
        @"engaged": @(compensation && VibeLoudnessCompensationEngaged(compensation)),
        @"attenuationDB": @(compensation ? VibeLoudnessCompensationAttenuationDB(compensation) : 0),
        @"bassBoostDB": @(bass),
        @"deviceVolumeDB": @(_deviceVolumeDecibels),
        @"sampleRate": @(compensation ? VibeLoudnessCompensationSampleRate(compensation) : 0),
        @"renders": @(compensation ? VibeLoudnessCompensationRenders(compensation) : 0),
    };

    if (includeCurves && listening && _listeningPublished.eqEnabled) {
        VibeListeningSettings *settings = _listeningPublished;
        double rate = VibeListeningStageSampleRate(listening);
        NSMutableDictionary *stage = [listeningStage mutableCopy];
        stage[@"responseDB"] = VibePathResponse(rate, ^double(double hz) {
            return VibeListeningResponseDBWithOptions(settings.bands, hz, rate, settings.eqOptions);
        });
        listeningStage = stage;
    }
    if (includeCurves && compensation && bass > 0) {
        NSMutableDictionary *stage = [compensationStage mutableCopy];
        stage[@"responseDB"] = VibePathResponse(VibeLoudnessCompensationSampleRate(compensation), ^double(double hz) {
            return VibeLoudnessCompensationPublishedResponseDB(compensation, hz);
        });
        compensationStage = stage;
    }
    VibeDither *dither = master->dither;
    NSDictionary *ditherStage = @{
        @"stage": @"dither", @"present": @(dither != NULL),
        @"enabled": @(self.dither),
        @"bits": @(dither ? VibeDitherAppliedBits(dither) : 0),
        @"outputBits": @(_outputBits),
        @"renders": @(dither ? VibeDitherRenders(dither) : 0),
    };

    return @{@"varispeed": varispeedStage,
             @"listening": listeningStage,
             @"loudness": loudnessStage,
             @"loudnessCompensation": compensationStage,
             @"dither": ditherStage,
             @"fxInRender": @(atomic_load_explicit(&master->chain, memory_order_relaxed) != NULL),
             @"meterInRender": @(atomic_load_explicit(&master->meter, memory_order_relaxed) != NULL),
             @"silent": @(atomic_load_explicit(&master->silent, memory_order_relaxed) != 0),
             @"framesRendered": @(atomic_load_explicit(&master->frames, memory_order_relaxed))};
}

- (void)updateDrainTimerOnQueue {
#if DEBUG
    if (_manualPump) {
        return; // the pump drains after every slice
    }
#endif
    BOOL wanted = [self renderingOnQueue] && _voiceBus.occupiedSlotCount > 0;
    if (!wanted) {
        if (_drainTimer) {
            dispatch_source_cancel(_drainTimer);
            _drainTimer = nil;
        }
        return;
    }
    uint64_t interval = _retiringVoices.count || _renderLeaveWork.count || _voiceBus.promptDrainDue
            ? kDrainIntervalNanos : kDrainSteadyIntervalNanos;
    if (_drainTimer && interval == _drainTimerInterval) {
        return;
    }
    if (!_drainTimer) {
        _drainTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, _queue);
        __weak AudioPlayer *weakSelf = self;
        dispatch_source_set_event_handler(_drainTimer, ^{ [weakSelf drainVoiceBusOnQueue]; });
        dispatch_resume(_drainTimer);
    }
    _drainTimerInterval = interval;
    dispatch_source_set_timer(_drainTimer, dispatch_time(DISPATCH_TIME_NOW, (int64_t)interval), interval, interval / 4);
}

@end
