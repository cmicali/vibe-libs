//
//  AudioSessionController.h
//  vibe-libs
//
//  The iOS audio session for a player: activation and idle release, and the
//  route, interruption and media-services events, each mapped to a delegate
//  verdict. It never touches the player's output itself — the delegate maps
//  the verdicts onto the player's public transport and recovery API.
//
//  The app submits transport intent on main. System session changes run on
//  the supplied playback queue. UI-facing delegate events return to main.
//

#import <Foundation/Foundation.h>

#import "OutputRouteRules.h"     // VibeOutputRouteKind, published below

NS_ASSUME_NONNULL_BEGIN

@class AudioSessionController;

@protocol AudioSessionControllerDelegate <NSObject>

// The session lost the output or was interrupted (call, Siri, another app's
// exclusive audio, a route's old device vanishing). Pause if playing, and
// return whether playback was playing when the verdict arrived; the
// controller records that at an interruption's Began edge — and only there —
// to decide the matching Ended resume, so the pauses that pile up
// mid-interruption cannot overwrite it.
- (BOOL)audioSessionShouldPause:(AudioSessionController *)controller;

// An interruption ended and the system says resuming is appropriate. Sent
// only when playback was playing at the matching Began edge and the controller
// has reactivated without clearing a newer route-loss or media-reset verdict.
- (void)audioSessionShouldResume:(AudioSessionController *)controller;

// The route moved without output being lost — a device connected, an
// override, a category change. Have the player recover its output.
// External output falling back to built-in is a pause instead, whatever
// reason the change carried. Coalesced: a later route change supersedes an
// undelivered earlier one, and an interruption, route loss or media reset
// received before delivery blocks it.
- (void)audioSessionShouldRecoverOutput:(AudioSessionController *)controller;

// Media services crashed and were relaunched: every live audio object is
// invalid. This is called synchronously on the notification's receiving
// thread, not main. Its only permitted action is to begin the player's
// media-services reset. That reset's completion on main owns UI state and
// re-parking.
- (void)audioSessionDidReceiveMediaServicesReset:(AudioSessionController *)controller;

// The system moved the audio to a different output, or an activation recorded
// one. Read outputRouteKind and outputRouteName: the event carries no payload
// deliberately, so a burst of route changes coalesces into one read of the
// current answer rather than delivering a pair already moved past.
- (void)audioSessionOutputRouteDidChange:(AudioSessionController *)controller;

// Whether the player's output has stopped and nothing has started it since.
// Asked on the playback queue at the moment of every deactivation.
- (BOOL)audioSessionOutputIsIdle:(AudioSessionController *)controller;

@end

@interface AudioSessionController : NSObject

@property (nonatomic, weak, readonly) id<AudioSessionControllerDelegate> delegate;

// Registration begins during initialization, so the delegate must already be
// present when the first notification can arrive.
- (instancetype)initWithDelegate:(id<AudioSessionControllerDelegate>)delegate;
- (instancetype)initWithDelegate:(id<AudioSessionControllerDelegate>)delegate
                   playbackQueue:(nullable dispatch_queue_t)playbackQueue
        NS_DESIGNATED_INITIALIZER;
- (instancetype)init NS_UNAVAILABLE;
+ (instancetype)new NS_UNAVAILABLE;

// Synchronous API for clients using initWithDelegate:. Sets category
// Playback and activates the session. Cancels any pending idle
// deactivation. Call before every user play/resume, never at launch. The app
// then never claims audio it is not using. Clears route-loss and media-reset
// ownership, which the interruption-ended resume never does.
- (BOOL)activate;

// Submits the same claim before a play or resume. Use the player's session
// factory so the hardware call and the subsequent output start run in order.
- (void)requestActivation;

// Releases the session, with NotifyOthersOnDeactivation so the app this one
// interrupted gets its resume hint, once the player's output is idle: at
// once when it already is, else at the next deactivateIfIdle. Call whenever
// playback pauses or ends; a subsequent activate cancels it, and it holds off
// while an interruption is in progress, because deactivating mid-interruption
// can forfeit the interruption-ended notification the resume depends on.
- (void)deactivateWhenIdle;

// An explicit Pause or Stop also withdraws an interruption's permission to
// resume, even when its pause has already reached the engine.
- (void)userRequestedSilence;

// Re-asks a release still wanted. Call when the player's output becomes idle.
- (void)deactivateIfIdle;

// What the audio is coming out of. Written together under one lock; each
// getter reads separately. Before the first activate the session can
// report no outputs at all, which reads as VibeOutputRouteKindNone — and an
// AirPlay destination picked while the session is inactive is not reflected
// until the next activation records it.
@property (nonatomic, readonly) VibeOutputRouteKind outputRouteKind;
@property (nonatomic, readonly, nullable) NSString *outputRouteName;

@end

NS_ASSUME_NONNULL_END
