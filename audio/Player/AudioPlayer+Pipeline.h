//
//  AudioPlayer+Pipeline.h
//  vibe-libs
//
//  voice bus -> [varispeed] -> [FX] -> [meter] -> [volume] -> the output
//  unit's buffers.
//
//  The player queue owns mutations. The render reads plain memory and atomics,
//  admits one callback at a time and renders an output unit's larger cycle in
//  bounded slices. Withdrawn storage survives until afterRenderLeavesOnQueue:
//  sees the render outside; the output unit's bounded stop alone cannot free
//  it. The platform categories make the output unit and own device and
//  session work. This piece's AGENTS.md is the reading guide.
//

#import "AudioPlayer.h"
#import "AudioMasterBus.h"
#import "AudioVoiceBus.h"
#import <AVFAudio/AVFAudio.h>

@class AudioFileHandle, AudioOutputUnit;

NS_ASSUME_NONNULL_BEGIN

@interface AudioPlayer (Pipeline)

// Creates the output — the hosted unit on the system default at that
// device's rate on macOS; on iOS the pipeline at the route's rate, the unit
// itself made at the first start; the debug pump with no hardware output.
// Configures the existing master bus. Init and the iOS media-services rebuild
// must configure them identically.
- (void)createOutputOnQueue;
// Makes `unit` the output unit and routes its later failures back to the queue:
// one a later start or stop has not superseded stops the output, and a
// refused start also parks the current voice Paused and tells the owning play.
- (void)attachOutputUnitOnQueue:(AudioOutputUnit *)unit;
// The unit's IO-cycle counters, for the reports.
- (NSDictionary<NSString *, NSNumber *> *)outputUnitCountersOnQueue;
// Whether the FX segment belongs in the chain: the setting, unless
// bit-perfect output outranks it. The one home of the rule.
- (BOOL)fxWantedOnQueue;
// Connects or disconnects the FX segment per fxWantedOnQueue, with the
// output stopped. Idempotent.
- (void)reconcileFXOnQueue;
// Clears every stage's intent at submission, so a queued bypass cannot erase
// a newer FX action.
- (void)clearFXIntent;
// After an output stop for a pipeline edit (a format follow, an FX toggle):
// a playing voice restarts the output and re-arms the signal probe, a paused
// one re-arms the idle stop. NO when the output refuses to start; the voice
// is then parked Paused and the error sent.
- (BOOL)resumeOutputAfterEditOnQueue:(BOOL)wasPlaying reason:(NSString *)reason;
// The meter is created at the first demand and kept; a demand toggle is the
// render's pointer and a publisher session. dropLevelMeterOnQueue frees it
// for a replacement (rate or normalization mode) once the render is outside.
- (void)applyLevelMeterOnQueue;
- (void)dropLevelMeterOnQueue;
// Runs `work` once no render is inside the pipeline; the caller has already
// withdrawn what it frees. Usually at once; a render stuck past the bounded
// wait parks `work` until a later wait or drain sees it outside. A block that
// only captures an object keeps it alive exactly as long as a render could be
// inside it. `work` must not capture the player.
- (void)afterRenderLeavesOnQueue:(dispatch_block_t)work;
#if !TARGET_OS_OSX
// Forgets every reference bound to the dead media server without messaging
// it (the unit's own dealloc, finding it dead, only disposes it) — the
// media-services-reset rebuild's first half.
- (void)dropOutputBoundStateOnQueue;
#endif

// Follows a format change under the pipeline (the iOS route's rate, the debug
// pump's): stops the output, adopts the format, rebuilds the bus keeping the
// current track, and restarts a playing output. NO when refused. A bus rebuild
// failure stops playback; a restart failure parks it Paused. Both send an error.
// A format-adoption refusal returns NO directly. macOS device changes
// go through AudioPlayer+Devices instead.
- (BOOL)followOutputFormatOnQueue:(AVAudioFormat *)format;

// The pipeline's format: float32 at the output's rate and speaker layout.
- (AVAudioFormat *)masterBusFormatOnQueue;
- (void)setMasterBusFormatOnQueue:(AVAudioFormat *)format;
- (NSDictionary<NSString *, id> *)pipelineRenderSnapshotOnQueueIncludingCurves:(BOOL)includeCurves;
// The shared gate and output unit state; under the pump, the gate alone.
- (BOOL)renderingOnQueue;
// The gate is shut and no render is inside. Only this queue opens the gate,
// and a render reads it inside the door, so none can reach a voice until the
// queue opens it again. The voice bus's renderStopped.
- (BOOL)renderStoppedOnQueue;
// Frames rendered plus the block in flight: the signal probe's clock and the
// render-clock check's count.
- (uint64_t)renderedFramesOnQueue;
// As a timestamp: sample time only, in the pipeline's frames; no flag set
// before the pipeline has a format.
- (AudioTimeStamp)outputRenderTimeOnQueue;
// The varispeed, in ordinary playback on macOS: whether it is hosted, and
// how late it plays the bus while the pitch is off zero, 0 otherwise. The
// render snapshot carries the rest of its state.
- (BOOL)varispeedPresentOnQueue;
- (NSTimeInterval)varispeedLatencyOnQueue;
// The loudness stage: how late it plays while engaged, 0 otherwise.
- (NSTimeInterval)listeningLatencyOnQueue;
- (NSTimeInterval)loudnessLatencyOnQueue;
// Renders the pipeline turned away because another was inside; cumulative,
// zero through every soak.
- (uint64_t)renderRefusalsOnQueue;
- (void)clearRenderRefusalsOnQueue;

// Makes the source segment what the mode wants — the bus at the output's
// format, with a varispeed for ordinary macOS playback — building or
// rebuilding it with the output stopped. `rebuilt` reports whether every
// voice died with the old segment, so the caller re-voices. NO when it
// cannot be built.
- (BOOL)ensureSourceSegmentOnQueueRebuilt:(nullable BOOL *)rebuilt;
// ensureSourceSegmentOnQueueRebuilt: keeping the track: the intent is read
// before the rebuild kills the voice, and a killed current voice is started
// again at it. The caller restarts the output for a playing one.
- (BOOL)reconcileSourceSegmentOnQueue;
// Pitch in percent onto the varispeed's ratio and kernel, and whether it is
// in the chain at all (off zero); a no-op without one.
- (void)applyPitchOnQueue:(float)pitch;
// Hosts the loudness stage where the mode allows it, at the bus's rate and
// channels, from its first turn on, and pushes the switch onto it. A stage it
// replaces is freed once the render leaves. Hosting needs no output stop:
// the render reads the pointer once a slice.
- (void)applyLoudnessOnQueue;
// Hosts the listening stage as applyLoudnessOnQueue does the loudness stage,
// built at the first settings that aren't neutral, and publishes the settings.
- (void)applyListeningOnQueue;
// Hosts loudness compensation as applyLoudnessOnQueue does loudness, built at
// the first turn on, and publishes the attenuation: the player's volume in dB
// and the device's. Only a change rebuilds the filters.
- (void)applyLoudnessCompensationOnQueue;
// Sets dither's depth: the output's 16 or 24 bits on the Mac with the setting
// on, else 0, which passes through.
- (void)applyDitherOnQueue;
// The bound output's integer depth, 0 for a float or unread format, and its
// volume in dB, 0 without a control. Applies both.
- (void)setOutputBitsOnQueue:(uint32_t)bits deviceVolumeDecibels:(double)decibels;
// Reads the stage's clipping, and tells the delegate on main of a change.
- (void)updateListeningClippingOnQueue;

// Opens the gate and starts the output unit, then the meter. Every start and
// resume goes through here, which is what cancels a pending idle stop.
- (BOOL)startOutputOnQueue:(NSError * _Nullable * _Nullable)outError;
// The one stop site: stops the unit, closes the gate, waits for the render to
// leave and kills every retiring voice, whose fades nothing would land.
- (void)stopOutputOnQueue;
// Arms the deferred idle stop. Call it wherever playback goes idle.
- (void)scheduleOutputIdleStopOnQueue;

// Polls the bus and routes its events to the transport; starts or stops the
// hardware drain timer to match.
- (void)drainVoiceBusOnQueue;
- (void)updateDrainTimerOnQueue;

@end

NS_ASSUME_NONNULL_END
