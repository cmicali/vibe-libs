//
//  CoreAudioUtilInternal.h
//  vibe-libs
//
//  The HAL helpers CoreAudioUtil.m shares with its +BitPerfect and
//  +Diagnostics categories.
//

#import "CoreAudioUtil.h"

// The speaker layout the device's Audio MIDI Setup names; read and listened to.
static const AudioObjectPropertyAddress kVibeSpeakersAddress = {
    kAudioDevicePropertyPreferredChannelLayout, kAudioObjectPropertyScopeOutput, kAudioObjectPropertyElementMain
};

// The device's output channel total; read and listened to.
static const AudioObjectPropertyAddress kVibeStreamConfigurationAddress = {
    kAudioDevicePropertyStreamConfiguration, kAudioObjectPropertyScopeOutput, kAudioObjectPropertyElementMain
};

// One fixed-size property read or write, with the answer separate from the
// success. CoreAudioUtil.m defines both.
BOOL VibeReadDeviceProperty(AudioObjectID object, AudioObjectPropertySelector selector,
                            AudioObjectPropertyScope scope, void *value, UInt32 size);
BOOL VibeWriteDeviceProperty(AudioObjectID object, AudioObjectPropertySelector selector,
                             const void *value, UInt32 size);

// Reads each control's level relative to its own maximum, main or the louder channel.
typedef OSStatus (*VibeOutputPropertyRead)(AudioObjectID, const AudioObjectPropertyAddress *, UInt32,
                                           const void *, UInt32 *, void *);
BOOL VibeReadOutputControls(AudioDeviceID deviceID, NSIndexSet *outputs, Float32 *volume,
                            Float32 *balance, BOOL *muted, VibeOutputPropertyRead readProperty);
BOOL VibeReadRelativeOutputLevel(AudioDeviceID deviceID, Float32 *decibels, VibeOutputPropertyRead read);

// The stream's first device channel, one-based. CoreAudioUtil+BitPerfect.m
// defines it.
BOOL VibeReadStartingChannel(AudioStreamID stream, UInt32 *firstChannel);
