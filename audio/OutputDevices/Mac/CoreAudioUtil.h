//
//  CoreAudioUtil.h
//  vibe-libs
//

#import <Foundation/Foundation.h>
#import <CoreAudio/CoreAudio.h>
#import <AudioToolbox/AudioToolbox.h>

NS_ASSUME_NONNULL_BEGIN

// Raw HAL property accessors. Device enumeration, AudioDevice lookup and
// device-change notifications live in AudioDeviceManager.
@interface CoreAudioUtil : NSObject

// Each entry names the canonical 5.1 channel (L R C LFE Ls Rs) at that
// position, or -1 for an unused output. Missing or ambiguous speakers give nil.
+ (nullable NSArray<NSNumber *> *)surroundMapForLayout:(const AudioChannelLayout *)layout;
+ (nullable NSArray<NSNumber *> *)surroundSourceOrder:(const AudioChannelLayout * _Nullable)layout channels:(UInt32)channels;
// A file's layout as an AudioChannelLayout whose labels AudioToolbox mixes to
// 5.1 rightly: the side pair, or the only pair, is the surrounds.
+ (nullable NSData *)surroundMixLayout:(const AudioChannelLayout * _Nullable)layout;
// Empty when the device answers without 5.1 speakers, nil when it does not answer.
+ (nullable NSArray<NSNumber *> *)surroundMapForDevice:(AudioDeviceID)deviceID;

// Convenience for device-switch paths which must act on the current answer.
// Returns kAudioObjectUnknown for either no default or a read failure; snapshot
// code must use the tri-state form below instead.
+ (AudioDeviceID)systemDefaultOutputDeviceID;

// TRAP: a HAL read on a hung device holds its thread up to 30 s (measured), so
// a read the player queue cannot do without runs here: on one serial queue of
// reads, waited for at most `seconds`. NO when it has not returned by then; it
// finishes there on its own, `late` (if any) runs there after it, and the
// caller must not look at what it writes. While a timed-out read is still
// running, nothing waits: every later read is queued behind it.
+ (BOOL)performBoundedRead:(dispatch_block_t)read within:(NSTimeInterval)seconds
                      late:(nullable dispatch_block_t)late;

// Restore/release a recorded device change, retrying a transient failure once.
// A failed operation keeps the slot unless a published snapshot proves removal.
// Callers run on their owning queue; supplied operations are synchronous.
+ (BOOL)releaseDeviceObligation:(AudioDeviceID *)deviceID
                       attempt:(BOOL (^)(void))attempt
                      isAbsent:(BOOL (^)(AudioDeviceID deviceID))isAbsent;

// Each method returns whether the HAL read succeeded separately from its
// answer. A successful default read may answer kAudioObjectUnknown, a
// successful UID read may answer nil when that optional property is absent,
// and a successful channel read may answer NO for an input-only device.
+ (BOOL)readSystemDefaultOutputDeviceID:(AudioDeviceID *)deviceID;
+ (BOOL)readUID:(NSString * _Nullable * _Nonnull)uid
     forDeviceID:(AudioDeviceID)deviceID;
// The documented persistent identifier for the device's MODEL, not the unit:
// two of the same interface share it. Unlike the device UID it carries no USB
// location, so it survives a port change. Compared as an opaque token, never
// parsed. Optional, like the UID: absent is a complete read.
+ (BOOL)readModelUID:(NSString * _Nullable * _Nonnull)modelUID
          forDeviceID:(AudioDeviceID)deviceID;
+ (BOOL)readName:(NSString * _Nullable * _Nonnull)name
      forDeviceID:(AudioDeviceID)deviceID;
+ (BOOL)readHasOutputChannels:(BOOL *)hasOutputChannels
                  forDeviceID:(AudioDeviceID)deviceID;

@end

// Bit-perfect output: transport, rate, physical format, volume, hog
// (CoreAudioUtil+BitPerfect.m).
@interface CoreAudioUtil (BitPerfect)

// Asks the device itself whether it still exists, rather than a snapshot that
// may not have caught up with an unplug. YES only when confirmed; a failed
// read answers NO unless the HAL confirms a bad object (VibeDeviceIsConfirmedDead).
+ (BOOL)deviceIsConfirmedDead:(AudioDeviceID)deviceID;

// kAudioDevicePropertyTransportType. An optional refinement: the sweep keeps a
// device whose transport is unreadable, as kAudioDeviceTransportTypeUnknown.
+ (BOOL)readTransportType:(UInt32 *)transportType forDeviceID:(AudioDeviceID)deviceID;

// The device's nominal sample rate: a physical-format write is applied
// asynchronously by the HAL, so a caller that needs the new rate to be in
// effect reads this back.
+ (BOOL)readNominalSampleRate:(Float64 *)rate forDeviceID:(AudioDeviceID)deviceID;

// The device's first output stream: its id, its current physical format and,
// when asked for, the formats it offers. availableFormats is malloc'd and
// owned by the caller (free() it); it is NULL with count 0 when the stream
// lists none or enumeration fails. Both NULL skips that enumeration, a HAL query of its own that
// a reader of the current format alone has no use for.
+ (BOOL)readOutputStream:(AudioStreamID *)stream
          physicalFormat:(AudioStreamBasicDescription *)format
        availableFormats:(AudioStreamRangedDescription * _Nullable * _Nullable)availableFormats
                   count:(UInt32 * _Nullable)count
             forDeviceID:(AudioDeviceID)deviceID;
// kAudioStreamPropertyPhysicalFormat, which carries rate and depth together.
+ (BOOL)readPhysicalFormat:(AudioStreamBasicDescription *)format forStream:(AudioStreamID)stream;
+ (BOOL)setPhysicalFormat:(AudioStreamBasicDescription)format forStream:(AudioStreamID)stream;

// An output unit's destination-indexed channel map
// (kAudioOutputUnitProperty_ChannelMap). Source channels must reach the
// prepared stream in order, with every unused output silent.
+ (BOOL)channelMap:(nullable NSArray<NSNumber *> *)map preservesChannels:(UInt32)channels
          inStream:(AudioStreamID)stream physicalChannelCount:(UInt32)physicalChannels;
// One-based device elements that carry the file. nil means the map cannot be verified.
+ (nullable NSIndexSet *)outputsForMap:(nullable NSArray<NSNumber *> *)map
                           speakerMap:(nullable NSArray<NSNumber *> *)expected
                          sourceOrder:(nullable NSArray<NSNumber *> *)order;
+ (UInt32)firstChannelOfStream:(AudioStreamID)stream;
+ (BOOL)outputs:(nullable NSIndexSet *)outputs fitStreamStartingAt:(UInt32)first width:(UInt32)width;
+ (BOOL)readOutputVolume:(Float32 *)volume balance:(Float32 *)balance mute:(BOOL *)muted
                 outputs:(NSIndexSet *)outputs forDeviceID:(AudioDeviceID)deviceID;

// Optional output controls. Missing controls mean unity volume, centered
// balance (0.5), or unmuted; a failed read of a present control returns NO.
// Includes main controls and each source channel starting at the stream's
// first channel. Volume is the lowest scalar, not a compounded gain.
+ (BOOL)readOutputVolume:(Float32 *)volume balance:(Float32 *)balance mute:(BOOL *)muted
               channels:(UInt32)channels inStream:(AudioStreamID)stream
            forDeviceID:(AudioDeviceID)deviceID;
// The device's output volume in dB, 0 at full: the main element's
// kAudioDevicePropertyVolumeDecibels, or else the louder of the first two
// channels', relative to each control's range maximum (0 if no range is reported).
// If the direct level is missing or reads full, try the channel's scalar-to-dB curve.
// NO when the device has no level control, or a read fails.
+ (BOOL)readOutputVolumeDecibels:(Float32 *)decibels forDeviceID:(AudioDeviceID)deviceID;
// One listener for all output elements and the device's nominal rate,
// delivered on queue. The caller filters addresses for volume/balance/mute and
// the rate. The block is the handle: removal must use the same block object,
// queue and device.
+ (BOOL)addOutputLevelListener:(AudioObjectPropertyListenerBlock)listener
                        queue:(dispatch_queue_t)queue
                  forDeviceID:(AudioDeviceID)deviceID;
+ (BOOL)removeOutputLevelListener:(AudioObjectPropertyListenerBlock)listener
                           queue:(dispatch_queue_t)queue
                     forDeviceID:(AudioDeviceID)deviceID;
// The device's nominal rate and its hog owner, delivered on queue; the block
// is the handle, as above.
+ (BOOL)addBoundDeviceListener:(AudioObjectPropertyListenerBlock)listener
                        queue:(dispatch_queue_t)queue
                  forDeviceID:(AudioDeviceID)deviceID;
+ (BOOL)removeBoundDeviceListener:(AudioObjectPropertyListenerBlock)listener
                           queue:(dispatch_queue_t)queue
                     forDeviceID:(AudioDeviceID)deviceID;
// Adds or removes the device's speaker layout and channel total, delivered on
// queue; the block is the handle, as above.
+ (void)listenToSpeakers:(BOOL)listen listener:(AudioObjectPropertyListenerBlock)listener
                   queue:(dispatch_queue_t)queue forDeviceID:(AudioDeviceID)deviceID;
// The stream's physical format, delivered on queue; the block is the handle,
// as above.
+ (BOOL)addPhysicalFormatListener:(AudioObjectPropertyListenerBlock)listener
                            queue:(dispatch_queue_t)queue
                        forStream:(AudioStreamID)stream;
+ (BOOL)removePhysicalFormatListener:(AudioObjectPropertyListenerBlock)listener
                               queue:(dispatch_queue_t)queue
                           forStream:(AudioStreamID)stream;

// Another process holds the device in hog mode. TRAP: an output unit running
// on it when the hog is taken reports running and gets no IO cycle until the
// release (measured), yet one started under the hog plays, heard on a
// loopback. So the start is refused on this answer, not left to the HAL.
// Independent of our own exclusive output: other apps take devices too.
+ (BOOL)deviceIsHeldByAnotherProcess:(AudioDeviceID)deviceID;

// A writable hog property permits an attempt, not a promise of ownership.
+ (BOOL)supportsHogModeForDeviceID:(AudioDeviceID)deviceID;

// kAudioDevicePropertyHogMode. TRAP: setting hog mode ignores the value
// written and TOGGLES ownership, so this reads first and writes only when the
// owner has to change. YES means the device is in the requested state on
// return; "owned by this process" is the whole state, so a release while
// another process holds it is already true.
+ (BOOL)readHogOwner:(pid_t *)owner forDeviceID:(AudioDeviceID)deviceID;
+ (BOOL)setHogOwnedByThisProcess:(BOOL)owned forDeviceID:(AudioDeviceID)deviceID;

@end

// A debug report's device description and the HAL event log
// (CoreAudioUtil+Diagnostics.m).
@interface CoreAudioUtil (Diagnostics)

// Everything the HAL will say about one device, for a debug report: identity,
// liveness and exclusive ownership, rates and buffer, the latency it declares,
// its clock, and its first output stream's formats and controls. Dictionaries,
// arrays, strings and numbers only. Unreadable optional properties are omitted.
// Every read goes through coreaudiod, so call it off main.
+ (NSDictionary<NSString *, id> *)diagnosticDescriptionOfDeviceID:(AudioDeviceID)deviceID;

#if VIBE_VERBOSE_LOGGING
// Verbose logging only: one changed HAL property as a log phrase with its new
// value ("nominal rate = 44100 Hz", "exclusive owner = 1377 (Music)"), for
// AudioDeviceEventLog. Reads through coreaudiod; call it off main.
+ (NSString *)eventDescriptionOfProperty:(AudioObjectPropertyAddress)address object:(AudioObjectID)object;
#endif

@end

NS_ASSUME_NONNULL_END
