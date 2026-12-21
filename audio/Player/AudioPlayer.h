//
//  AudioPlayer.h
//  vibe-libs
//
//  The playback engine's public surface, shared by both platforms: a
//  transport over its own voice bus and render pipeline. State changes run on
//  the player queue without waiting for fades. Delegate events are delivered
//  on main. The platform halves are Mac/AudioPlayer+Devices.h,
//  Mac/AudioPlayer+BitPerfect.h, and iOS/AudioPlayer+Recovery.h.
//

#import <Foundation/Foundation.h>

#import "AudioError.h"     // domain, userInfo key and codes; re-exported here
#import "PlaybackGainRules.h"
#import "PlaybackIntent.h"
#import "VibeAudioOverlay.h"
#import "VibeListeningSettings.h"
#import "VibePlayableItem.h"

NS_ASSUME_NONNULL_BEGIN

@protocol AudioPlayerDelegate;
@class AudioFX;
@class AudioLoadingConfiguration;

// An audio path stage's speakerLayout when it plays to 5.1 speakers
// (audioPathSnapshot). A stage with no named layout has no speakerLayout.
extern NSString *const kVibeSpeakerLayoutSurround51;

@interface AudioPlayer : NSObject

@property (nullable, weak) id <AudioPlayerDelegate> delegate;

// The player is the single writer of both.
@property (nullable, strong, readonly) id<VibePlayableItem> currentTrack;
@property (atomic, readonly)    NSInteger currentlyRequestedAudioDeviceId;

// Turntable pitch in percent, clamped to ±maxPitch: speed and pitch move
// together; 0 is normal speed. Persists across tracks.
@property (nonatomic) float pitch;

// Fader range in percent, 8 by default. Shrinking it re-clamps pitch.
@property (nonatomic) float maxPitch;

// Loudness equalization (audio/LoudnessEqualizer): a slow gain that evens out
// quiet and loud passages, with a limiter. NO by default. A change crossfades
// over 10 ms. Under bit-perfect output it is out of the path, as pitch is,
// and the setting is kept for later.
@property (nonatomic) BOOL loudnessEqualization;

// Loudness compensation (audio/LoudnessCompensation): bass and treble added
// back as the volume falls, by ISO 226:2003. NO by default. The level is the
// volume's fader in dB plus the device's volume when it has a control. At
// full volume it touches no sample, and a volume change crossfades over
// 10 ms. Under bit-perfect output it is out of the path, as pitch is, and the
// setting is kept for later.
@property (nonatomic) BOOL loudnessCompensation;

// TPDF dither (audio/Dither) to the bound output's 16- or 24-bit depth, as
// the last stage. NO by default. macOS only: iOS passes through. A float or
// other depth passes through, and so does a slice that nothing changed since
// the file, so the file still reaches the device bit for bit. A volume below
// full under bit-perfect output is dithered.
@property (nonatomic) BOOL dither;

// The listening settings (audio/Listening): an EQ, a preamp, crossfeed, and
// the channel tools. Neutral by default, and a neutral setting touches no
// sample. A change crossfades over 10 ms. Under bit-perfect output the stage
// is out of the path, as pitch is, and the setting is kept for later.
@property (copy) VibeListeningSettings *listening;
// The listening stage's output passed full scale within the last second it
// played. The delegate hears of a change.
@property (readonly) BOOL listeningClipping;
// Enable while showing the post-volume meter. Off by default.
@property (nonatomic) BOOL outputMeterEnabled;
@property (readonly) VibeOutputLevels outputLevels;

// A playing or fading voice's latest render used pitch or a sound effect.
// Output volume, format conversion, and dither are separate output stages.
@property (nonatomic, readonly) BOOL soundEffectsProcessing;
// The sample rate the listening stage plays at, which is the master bus's, or
// 0 before the bus has a format. The delegate hears of a change.
@property (readonly) double listeningSampleRate;
// The master bus has more than two channels, so the stereo FX and the stereo
// channel tools (crossfeed, mono, swap, balance) are out of the path. The
// delegate hears of a change.
@property (readonly) BOOL stereoToolsUnavailable;

// Track-change crossfade in milliseconds, default the 10 ms declick minimum.
// Applies only when a play replaces an audibly playing track. Raising it past
// the minimum unqueues a gapless successor unless it is a contiguous CUE
// window. Lowering it re-queues the park.
@property (atomic) NSInteger crossfadeMilliseconds;
// What a transport edge does. YES (default): a ≤10 ms declick touching only
// those frames. NO: a cut, every sample untouched. A longer crossfade fades
// either way; under bit-perfect output the crossfade is held at the declick,
// so NO applies no gain at all.
@property (atomic) BOOL declick;

// The output volume, 0..1, the fader's position: the render's last stage,
// after the meter, whose gain is its cube so the travel reads as loudness.
// 1, the default, leaves every sample untouched; 0 is silence.
@property (atomic) float volume;

// One optional layer on a particular item, before pitch, effects and
// volume. Follows seeks. Bit-perfect output bypasses it. Pass NULL to
// remove it. The player copies data and releases it off the render thread.
- (void)setOverlay:(nullable VibeAudioOverlay)overlay data:(nullable NSData *)data forTrack:(id<VibePlayableItem>)track;

// Whether the meter publishes band levels. An app enables it only while a
// visible indicator wants levels and the output is sounding. Main thread
// only.
@property (nonatomic) BOOL levelsEnabled;

// The newest coherent band-level snapshot, 0..1. NO, `out` untouched, when no
// meter session is publishing: "nothing to show", not silence. `sequence`
// advances with every publication for the player's lifetime. Lock-free.
- (BOOL)copyBandLevels:(float *)out count:(NSUInteger)count sequence:(uint64_t *)sequence;

// Exists from init on both platforms so intent and tempo survive toggles;
// its units are hosted at the first connect, and the segment is in the
// render only while wanted.
@property (nonatomic, readonly) AudioFX *fx;

// The setting's live effect on iOS: off clears every stage's intent at
// submission, then reconnects the pipeline with the output stopped and puts
// a playing track back. The mac applies the same setting through its device
// rebuild (setBitPerfectOutput:exclusiveOutput:enableFX:allowAnyDevice:).
// Any thread.
- (void)setFXEnabled:(BOOL)enabled;

// The render chain stage by stage (audioPathOnQueue). One queue round trip;
// the caller reads the physical format after the player queue returns. Call off the player queue.
- (NSArray<NSDictionary<NSString *, id> *> *)audioPathSnapshot;

// deviceUID and deviceName name the persisted output device; empty follows
// the system default, and an unmatched one stays pending. Discovery never
// blocks the player queue; a match binds only where
// VibeCanBindSavedOutputDevice (AudioPlayer+DevicesInternal.h) allows, commits only
// once the synchronous rebuild accepts the selection, and later eligible
// transitions retry it.
- (instancetype)initWithDeviceUID:(NSString *)deviceUID name:(NSString *)deviceName
                         enableFX:(BOOL)enableFX delegate:(id <AudioPlayerDelegate>)delegate;

// With the saved device's model UID, so an interface moved to another USB
// port (a new device UID) is still found. macOS only.
- (instancetype)initWithDeviceUID:(NSString *)deviceUID modelUID:(NSString *)modelUID
                             name:(NSString *)deviceName enableFX:(BOOL)enableFX
                         delegate:(id <AudioPlayerDelegate>)delegate;

- (instancetype)init NS_UNAVAILABLE;
+ (instancetype)new NS_UNAVAILABLE;

// For future opens and prefetch decisions; an open in flight keeps its
// timeout snapshot.
- (void)applyLoadingConfiguration:(AudioLoadingConfiguration *)loadingConfiguration;

#pragma mark - Transport

// Request identifiers. Every play gets one at submission, and so does every
// prefetch. They come from one sequence, never repeat, and only grow, so a
// later submission always has a larger one. A callback about a play carries
// its identifier: didBeginLoading:, didStartPlaying:, didFinishPlaying:, and
// error: (kVibeAudioErrorRequestIdentifierKey). A gapless or crossfaded
// advance carries both: the finished play's and the identifier its
// prefetchTrack: returned for the started one, which then names that play.
// A stalled play's replay keeps its identifier.
//
// A newer play supersedes every older one the moment it is submitted. A
// superseded play gets no further callback: its open, its start, its finish,
// its advance, and its errors are all dropped, so an open it left in flight
// ends with nothing. Only an output error raised before the newer play
// reached the queue may still name it. So an app keeps the identifier of its
// newest play, moves it to the started one at an advance, and treats a
// callback that names any other as stale.
//
// Each form below is the plain verb of its name, returning the identifier.
- (uint64_t)requestPlay:(id<VibePlayableItem>)track;
- (uint64_t)requestPlay:(id<VibePlayableItem>)track atPosition:(NSTimeInterval)position startPaused:(BOOL)startPaused;
// 0 for nil. The identifier names the track only if the park is the one
// that starts it: a later prefetch, or a play, takes its place.
- (uint64_t)requestPrefetchTrack:(nullable id<VibePlayableItem>)track;

- (void)play:(id<VibePlayableItem>)track;
// The user's toggle, of the state when it reaches the player queue,
// including an in-flight open's landing intent. Stopped, it answers error:
// with VibeAudioErrorNotPlaying, which names the newest request submitted
// before it (kVibeAudioErrorPrecedingRequestIdentifierKey).
- (void)playPause;
// The system's verdicts: idempotent, so a duplicate notification cannot
// toggle playback back.
- (void)pause;
- (void)resume;

// A queue barrier for a structural replacement: the position and pause state
// the player would land in, Loading's pending intent included. NO, intent
// untouched, if stopped or a non-nil `track` is no longer current. Never
// poll it.
- (BOOL)getPlaybackIntent:(VibePendingPlaybackIntent *)intent forTrack:(nullable id<VibePlayableItem>)track;

// Starts a track at position (track seconds — into its window, which is its
// whole file but for a cue row — clamped), optionally parked. It is for a
// swap to the same audio in another file, such as a converted copy, and for a
// replacement that must land parked. It always declicks and never
// crossfades, and it cuts an older crossfade still fading out to the
// declick too. Otherwise it is an ordinary play:.
- (void)play:(id<VibePlayableItem>)track atPosition:(NSTimeInterval)position startPaused:(BOOL)startPaused;

// Track seconds, clamped, playing or paused. didFinishSeeking: settles every
// seek, one dropped because the track changed or nothing was loaded included.
// A seek that lands cuts an older crossfade still fading out to the declick.
- (void)seekToPosition:(NSTimeInterval)position;

// The same, aimed only at track: the play the app's control showed. It is
// dropped, and still settled, unless track is the play the seek lands on.
// seekToPosition: aims at the play the player holds when it is called, and a
// gapless splice changes that on the player's queue before
// didAutoAdvanceFromTrack:toTrack: reaches main. An app whose queue moves only
// at that callback names its track here, so a seek made for the outgoing
// track never moves the incoming one.
- (void)seekToPosition:(NSTimeInterval)position ofTrack:(id<VibePlayableItem>)track;

// Unloads the current track, superseding any in-flight open. Fires no
// transport or track-end callback, so it never drives auto-advance; the
// caller owns the UI reset.
- (void)stop;

// Ends the current track as if it had played out, through didFinishPlaying:,
// which decides advance or stop. For a forward skip past the end; a no-op
// unless a track is playing or paused.
- (void)finishCurrentTrack;

// Pre-opens the track that follows the current one at its end so a later
// play: of the same source (sourceKey: another cue row of the file
// opens its own) skips the open and starts a cloud download early; nil drops
// the park. Single-use. It is also the gapless point: when gapless is allowed
// the parked file is queued on the current voice. The promote delivers this
// very object, so it must be the playlist's trackEndSuccessor — under Repeat
// One the playing track itself.
- (void)prefetchTrack:(nullable id<VibePlayableItem>)track;

// The pending open's transfer moved: extends its abandon deadline, matched by
// open identifier, never path, so an old monitor cannot extend a later open.
// Call only from the monitor's uncoalesced movement feed, never its UI handler.
- (void)noteOpenProgressForOpenRequestIdentifier:(uint64_t)openRequestIdentifier;

#pragma mark - Beta diagnostics

// Beta builds only (VIBE_VERBOSE_LOGGING); a no-op otherwise. Main thread.
- (void)noteDisplayedPosition:(NSTimeInterval)position forTrack:(nullable id<VibePlayableItem>)track;

@end

// None of these makes a player-queue round trip: each is a short snapshot
// under the state lock, which can briefly wait.
@interface AudioPlayer (State)

// Track seconds the current voice has rendered, so it holds across an output
// stop. 0 while Stopped or Loading. duration is the track's window.
@property (readonly) NSTimeInterval position;

// How long the listener hears the render after it, in seconds. position is
// what the voice has rendered, so while Playing the listener hears about
// position minus this. It adds the output's delay to the delay of the
// varispeed, loudness and listening stages while each is engaged. On macOS
// the output's delay is the device's latency, safety offset and stream
// latency, plus its IO buffer. On iOS it is the session's outputLatency plus
// its IOBufferDuration. The FX units declare no delay, so none is counted.
// It is 0 before the first start and after the idle stop. A stop that a
// restart follows, as a format change or an FX toggle makes, keeps the last
// value. It has no callback: read it with position. It settles within a
// drain (100 ms) of an output start, a bind, or a stage's change. On macOS
// it also follows the bound device changing its latency, safety offset or
// buffer size. On iOS it follows a route change once the app calls
// recoverOutput. A Bluetooth route often reports its delay after the route
// change, so on iOS the value can lag until the next start. Just after a track change, position restarts at the new
// track's start while the listener still hears the old track's tail. So
// position minus this is negative for one delay: clamp it at 0.
@property (readonly) NSTimeInterval outputLatency;

// Whether a gapless successor is queued on the current voice.
@property (readonly, getter=isGaplessArmed) BOOL gaplessArmed;

// The gain per file: each item's optional fileGain, linear, read at each
// request (PlaybackGainRules.h). 1 leaves every sample untouched, and output
// is bit-perfect only at 1. This is the gain the current voice's file plays
// at, 1 with none. The piece's AGENTS.md, Gain per file, has the rest.
@property (readonly) float currentFileGain;

// Modeled output liveness, unlike isPlaying's intent: a playing voice or one
// still fading out. An FX tail after the last voice is not modeled.
@property (readonly) BOOL outputAudioActive;

// No output start has followed the last idle stop or iOS media-services reset.
// NO from every start attempt, including a failed one, until either settles.
@property (readonly) BOOL outputIdle;

// The current track is Playing but held silent in place, waiting for its
// file's bytes: a download or a network share's read-ahead that fell behind.
// Never on a file read directly.
@property (readonly, getter=isBuffering) BOOL buffering;
// An app shows its buffering notice now. A hold has lasted
// kWaitIndicatorDelaySeconds.
// A seek during it keeps it up until the new voice plays.
@property (readonly) BOOL bufferingNoticeShown;

// Exactly one is true. During Loading, whether the open will land playing or
// parked. A pause reports paused the moment it is requested.
- (BOOL)isPlaying;
- (BOOL)isPaused;
- (BOOL)isStopped;
// Orthogonal to the three above. Position and duration read 0 (unknown)
// during Loading.
- (BOOL)isLoading;

- (NSTimeInterval)duration;

@end

// Transport callbacks are required. Optional observation hooks follow them.
// Four transport callbacks come in two forms, plain and with the request
// identifier (Request identifiers, above). A delegate implements one form
// of each. When it implements the identifier form, the player sends that
// form only.
@protocol AudioPlayerDelegate <NSObject>

- (void)audioPlayerDidInitialize:(AudioPlayer *)audioPlayer;

@optional
// A pending open classified as a provider placeholder, or still pending after
// the grace period. Remote streams use the grace period. Followed by
// didStartPlaying: or error:; a superseded load gets no terminal callback.
// openRequestIdentifier is the open's, for
// noteOpenProgressForOpenRequestIdentifier:. A rebind to another row of the
// file keeps it, so it is not the request identifier.
- (void)audioPlayer:(AudioPlayer *)audioPlayer
     didBeginLoading:(id<VibePlayableItem>)track
openRequestIdentifier:(uint64_t)openRequestIdentifier;
- (void)audioPlayer:(AudioPlayer *)audioPlayer
     didBeginLoading:(id<VibePlayableItem>)track
   requestIdentifier:(uint64_t)requestIdentifier
openRequestIdentifier:(uint64_t)openRequestIdentifier;

// Sent once the play's voice is started and the output is running. It does
// not wait for the first decoded frames, so a file whose first read fails
// follows it with error:.
- (void)audioPlayer:(AudioPlayer *)audioPlayer didStartPlaying:(id<VibePlayableItem>)track;
- (void)audioPlayer:(AudioPlayer *)audioPlayer didStartPlaying:(id<VibePlayableItem>)track
  requestIdentifier:(uint64_t)requestIdentifier;
- (void)audioPlayer:(AudioPlayer *)audioPlayer didFinishPlaying:(id<VibePlayableItem>)track;
- (void)audioPlayer:(AudioPlayer *)audioPlayer didFinishPlaying:(id<VibePlayableItem>)track
  requestIdentifier:(uint64_t)requestIdentifier;
// startedTrack, the object handed to prefetchTrack:, is already sounding:
// advance the playlist WITHOUT play:. A track's end fires exactly one of
// didFinishPlaying: or this.
- (void)audioPlayer:(AudioPlayer *)audioPlayer
    didAutoAdvanceFromTrack:(id<VibePlayableItem>)finishedTrack
                    toTrack:(id<VibePlayableItem>)startedTrack;
- (void)audioPlayer:(AudioPlayer *)audioPlayer
    didAutoAdvanceFromTrack:(id<VibePlayableItem>)finishedTrack
  finishedRequestIdentifier:(uint64_t)finishedRequestIdentifier
                    toTrack:(id<VibePlayableItem>)startedTrack
   startedRequestIdentifier:(uint64_t)startedRequestIdentifier;
@required

// Play/pause changed what an in-flight open will land as, or a same-file
// rebind replaced its row. No audio has changed: refresh transport and Now
// Playing only, never playback-time accounting.
- (void)audioPlayer:(AudioPlayer *)audioPlayer
    didChangeLoadingPaused:(BOOL)paused
                  forTrack:(id<VibePlayableItem>)track;

- (void)audioPlayer:(AudioPlayer *)audioPlayer didPausePlaying:(id<VibePlayableItem>)track;
- (void)audioPlayer:(AudioPlayer *)audioPlayer didResumePlaying:(id<VibePlayableItem>)track;
// track is nil for a seek with nothing playable loaded; still delivered so
// the UI can settle.
- (void)audioPlayer:(AudioPlayer *)audioPlayer didFinishSeeking:(nullable id<VibePlayableItem>)track;

// Every error carries its kind (VibeAudioErrorKindOf). One about a play
// carries its item and request identifier (kVibeAudioErrorTrackKey).
- (void)audioPlayer:(AudioPlayer *)audioPlayer error:(NSError *)error;

@optional
// Main thread, when the listening filters have a new playback rate.
- (void)audioPlayerDidChangeListeningSampleRate:(AudioPlayer *)audioPlayer;

// Main thread, on a change of stereoToolsUnavailable.
- (void)audioPlayerDidChangeStereoToolsUnavailable:(AudioPlayer *)audioPlayer;

// Main thread, on a change of listeningClipping.
- (void)audioPlayerDidChangeListeningClipping:(AudioPlayer *)audioPlayer;

// Main thread, when the bound output's volume relative to its maximum changes.
- (void)audioPlayer:(AudioPlayer *)audioPlayer didChangeDeviceVolumeDecibels:(double)level;

// macOS only, main thread, sent on EVERY settled device mutation, the id
// moved or not. The app persists the choice and updates its device list. A
// fallback to System Output (-1) the user did NOT choose carries the UID and
// name of the device that vanished or failed. So the app keeps the saved
// preference, and the device is re-adopted when it returns. An explicit
// System Output selection carries nil for both and clears it. carriedModesUID
// names the device whose remembered modes an automatic model-match bind read
// (the same interface on another USB port). The app persists that carry. It
// is nil for every other bind.
- (void)audioPlayer:(AudioPlayer *)audioPlayer
    didChangeOutputDevice:(NSInteger)newDeviceID
   involuntaryFallbackUID:(nullable NSString *)fallbackUID
  involuntaryFallbackName:(nullable NSString *)fallbackName
      carriedModesFromUID:(nullable NSString *)carriedModesUID;

// macOS device settings, read on main at submission and on the player queue
// before a bind or mode edit. The provider must support both threads.
// No UI work. The UID can differ from the app's last settled preference.
// Without this provider the explicit setter arguments remain authoritative.
- (void)audioPlayer:(AudioPlayer *)audioPlayer
    outputModesForDeviceUID:(nullable NSString *)deviceUID
          bitPerfectOutput:(BOOL *)bitPerfectOutput
           exclusiveOutput:(BOOL *)exclusiveOutput;

// Main thread, only when outputAudioActive changes.
- (void)audioPlayer:(AudioPlayer *)audioPlayer
    didChangeOutputAudioActive:(BOOL)outputAudioActive;

// Main thread, when isBuffering changes for the current play, whichever
// source the bytes come from. The transport stays Playing throughout. A hold
// that outlives the stall deadline ends in didPausePlaying: and error: with
// VibeAudioErrorConnectionLost.
- (void)audioPlayer:(AudioPlayer *)audioPlayer
    didChangeBuffering:(BOOL)buffering
              forTrack:(id<VibePlayableItem>)track;

// Main thread, when bufferingNoticeShown changes for the current play. It is
// not a hold edge. It rises during a hold, and after a seek it can fall with
// no hold edge.
- (void)audioPlayer:(AudioPlayer *)audioPlayer
    didChangeBufferingNotice:(BOOL)shown
                    forTrack:(id<VibePlayableItem>)track;

// Main thread, once, when the current play's duration settles: an MP3 that
// streams or is read ahead, opened on an estimated length
// (AudioFileHandle.lengthIsEstimated), has counted its frames. Only the total moved; the position did not.
- (void)audioPlayer:(AudioPlayer *)audioPlayer didSettleDurationOfTrack:(id<VibePlayableItem>)track;

// Main thread, when outputIdle becomes YES after the idle stop or an iOS
// media-services reset. Read outputIdle before acting on it; a newer
// start may already own the output.
- (void)audioPlayerOutputDidBecomeIdle:(AudioPlayer *)audioPlayer;

// macOS, main thread, only when bitPerfectReport changed. The report settles
// asynchronously, so a read right after a setter sees the previous one; redraw
// from this edge.
- (void)audioPlayerDidChangeBitPerfectReport:(AudioPlayer *)audioPlayer;

@end

NS_ASSUME_NONNULL_END
