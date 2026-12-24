//
//  CoreAudioUtil.m
//  vibe-libs
//

#import "CoreAudioUtilInternal.h"
#import "VibeMacros.h"
#import <CoreAudio/CoreAudio.h>
#include <stdatomic.h>

// Timed-out reads still running; while there is one, a bounded read does not wait.
static _Atomic int VibeOverdueReads;

static size_t VibeLayoutSize(UInt32 count) {
    return offsetof(AudioChannelLayout, mChannelDescriptions) + count * sizeof(AudioChannelDescription);
}

static BOOL VibeLayoutFits(const AudioChannelLayout *layout, UInt32 size) {
    return size >= VibeLayoutSize(0) && layout->mNumberChannelDescriptions <= 256
            && size >= VibeLayoutSize(layout->mNumberChannelDescriptions);
}

// The layout with a label for each channel, however it was stated.
static NSMutableData *VibeLabeledLayout(const AudioChannelLayout *layout) {
    if (layout->mChannelLayoutTag == kAudioChannelLayoutTag_UseChannelDescriptions) {
        UInt32 count = layout->mNumberChannelDescriptions;
        return count <= 256 ? [NSMutableData dataWithBytes:layout length:VibeLayoutSize(count)] : nil;
    }
    BOOL bitmap = layout->mChannelLayoutTag == kAudioChannelLayoutTag_UseChannelBitmap;
    AudioFormatPropertyID property = bitmap ? kAudioFormatProperty_ChannelLayoutForBitmap
                                            : kAudioFormatProperty_ChannelLayoutForTag;
    UInt32 value = bitmap ? layout->mChannelBitmap : layout->mChannelLayoutTag;
    UInt32 size = 0;
    if (AudioFormatGetPropertyInfo(property, sizeof(value), &value, &size) != noErr
            || size > VibeLayoutSize(256)) return nil;
    NSMutableData *expanded = [NSMutableData dataWithLength:size];
    if (AudioFormatGetProperty(property, sizeof(value), &value, &size, expanded.mutableBytes) != noErr
            || !VibeLayoutFits(expanded.bytes, size)) return nil;
    return expanded;
}

@implementation CoreAudioUtil

+ (NSArray<NSNumber *> *)surroundMapForLayout:(const AudioChannelLayout *)layout {
    return [self speakerOrder:layout sourceChannels:0];
}

+ (NSArray<NSNumber *> *)surroundSourceOrder:(const AudioChannelLayout *)layout channels:(UInt32)channels {
    if (!layout || channels < 3 || channels > 6) return nil;
    return [self speakerOrder:layout sourceChannels:channels];
}

// Zero asks for a complete device layout. A file may use a subset of speakers.
+ (NSArray<NSNumber *> *)speakerOrder:(const AudioChannelLayout *)layout sourceChannels:(UInt32)channels {
    NSData *labeled = VibeLabeledLayout(layout);
    if (!labeled) return nil;
    layout = labeled.bytes;
    UInt32 count = layout->mNumberChannelDescriptions;
    if (channels ? count != channels : (count < 6 || count > 256)) return nil;
    NSMutableArray *map = [NSMutableArray arrayWithCapacity:count];
    unsigned seen = 0;
    // A 7.1 device labeled with the WAVE bits calls its side pair direct, and
    // its rear pair the surrounds.
    BOOL sideLeft = NO, sideRight = NO;
    for (UInt32 i = 0; i < count && !channels; i++) {
        sideLeft |= layout->mChannelDescriptions[i].mChannelLabel == kAudioChannelLabel_LeftSurroundDirect;
        sideRight |= layout->mChannelDescriptions[i].mChannelLabel == kAudioChannelLabel_RightSurroundDirect;
    }
    BOOL sidePair = sideLeft && sideRight;
    for (UInt32 i = 0; i < count; i++) {
        int channel;
        AudioChannelLabel label = layout->mChannelDescriptions[i].mChannelLabel;
        // A file's only surround pair may be labeled rear, as WAVE_5_1_B's is.
        // A device's rear pair is not its surrounds.
        if (channels && label == kAudioChannelLabel_RearSurroundLeft) label = kAudioChannelLabel_LeftSurround;
        if (channels && label == kAudioChannelLabel_RearSurroundRight) label = kAudioChannelLabel_RightSurround;
        switch (label) {
            case kAudioChannelLabel_Left: channel = 0; break;
            case kAudioChannelLabel_Right: channel = 1; break;
            case kAudioChannelLabel_Center: channel = 2; break;
            case kAudioChannelLabel_LFEScreen: channel = 3; break;
            case kAudioChannelLabel_LeftSurround: channel = sidePair ? -1 : 4; break;
            case kAudioChannelLabel_LeftSurroundDirect: channel = 4; break;
            case kAudioChannelLabel_RightSurround: channel = sidePair ? -1 : 5; break;
            case kAudioChannelLabel_RightSurroundDirect: channel = 5; break;
            default:
                if (channels) return nil;
                channel = -1;
                break;
        }
        if (channel >= 0) {
            if (seen & (1u << channel)) return nil;
            seen |= 1u << channel;
        }
        [map addObject:@(channel)];
    }
    return channels || seen == 63 ? [map copy] : nil;
}

// TRAP: AudioToolbox plays the pair labeled surround at full level and the
// others at -3 dB. The WAVE bits give that label to the rear pair and call the
// side pair direct, so 7.1, 7.0, and 6.1 stated in bits would mix wrongly.
+ (NSData *)surroundMixLayout:(const AudioChannelLayout *)source {
    NSMutableData *labeled = source ? VibeLabeledLayout(source) : nil;
    if (!labeled) return nil;
    AudioChannelLayout *layout = labeled.mutableBytes;
    layout->mChannelLayoutTag = kAudioChannelLayoutTag_UseChannelDescriptions;
    layout->mChannelBitmap = 0;
    NSMutableIndexSet *labels = [NSMutableIndexSet indexSet];
    for (UInt32 i = 0; i < layout->mNumberChannelDescriptions; i++) {
        [labels addIndex:layout->mChannelDescriptions[i].mChannelLabel];
    }
    BOOL bits = source->mChannelLayoutTag == kAudioChannelLayoutTag_UseChannelBitmap;
    BOOL sides = bits && [labels containsIndex:kAudioChannelLabel_LeftSurroundDirect]
            && [labels containsIndex:kAudioChannelLabel_RightSurroundDirect];
    BOOL onlyRear = ![labels containsIndex:kAudioChannelLabel_LeftSurround]
            && ![labels containsIndex:kAudioChannelLabel_LeftSurroundDirect];
    for (UInt32 i = 0; i < layout->mNumberChannelDescriptions; i++) {
        AudioChannelLabel *label = &layout->mChannelDescriptions[i].mChannelLabel;
        switch (*label) {
            case kAudioChannelLabel_LeftSurroundDirect: if (sides) *label = kAudioChannelLabel_LeftSurround; break;
            case kAudioChannelLabel_RightSurroundDirect: if (sides) *label = kAudioChannelLabel_RightSurround; break;
            case kAudioChannelLabel_LeftSurround: if (sides) *label = kAudioChannelLabel_RearSurroundLeft; break;
            case kAudioChannelLabel_RightSurround: if (sides) *label = kAudioChannelLabel_RearSurroundRight; break;
            case kAudioChannelLabel_RearSurroundLeft: if (onlyRear) *label = kAudioChannelLabel_LeftSurround; break;
            case kAudioChannelLabel_RearSurroundRight: if (onlyRear) *label = kAudioChannelLabel_RightSurround; break;
            default: break;
        }
    }
    return labeled;
}

+ (NSArray<NSNumber *> *)surroundMapForDevice:(AudioDeviceID)deviceID {
    if (deviceID == kAudioObjectUnknown) return nil;
    UInt32 size = 0;
    if (AudioObjectGetPropertyDataSize(deviceID, &kVibeSpeakersAddress, 0, NULL, &size) != noErr
            || size < VibeLayoutSize(0) || size > VibeLayoutSize(256)) return nil;
    NSMutableData *data = [NSMutableData dataWithLength:size];
    if (AudioObjectGetPropertyData(deviceID, &kVibeSpeakersAddress, 0, NULL, &size, data.mutableBytes) != noErr) return nil;
    const AudioChannelLayout *layout = data.bytes;
    if (!VibeLayoutFits(layout, size)) return nil;
    UInt32 channels = 0;
    if (![self readOutputChannelCount:&channels forDeviceID:deviceID]) return nil;
    NSArray *map = [self surroundMapForLayout:layout];
    return channels == map.count && map ? map : @[];
}

+ (BOOL)performBoundedRead:(dispatch_block_t)read within:(NSTimeInterval)seconds late:(dispatch_block_t)late {
    static dispatch_queue_t queue;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        // No QoS of its own: a read runs at its caller's, which waits for it.
        queue = dispatch_queue_create("vibe-libs.outputdevices.halreads", DISPATCH_QUEUE_SERIAL);
    });
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    dispatch_async(queue, ^{
        read();
        dispatch_semaphore_signal(done);
    });
    BOOL overdue = atomic_load(&VibeOverdueReads) > 0;
    if (dispatch_semaphore_wait(done, overdue ? DISPATCH_TIME_NOW
                                : dispatch_time(DISPATCH_TIME_NOW, (int64_t)(seconds * NSEC_PER_SEC))) == 0) {
        return YES;
    }
    BOOL counted = seconds > 0 && !overdue;
    if (counted) {
        atomic_fetch_add(&VibeOverdueReads, 1);
    }
    dispatch_async(queue, ^{
        if (counted) {
            atomic_fetch_sub(&VibeOverdueReads, 1);
        }
        if (late) late();
    });
    return NO;
}

+ (BOOL)releaseDeviceObligation:(AudioDeviceID *)deviceID attempt:(BOOL (^)(void))attempt
                      isAbsent:(BOOL (^)(AudioDeviceID))isAbsent {
    if (*deviceID == kAudioObjectUnknown) return YES;
    for (NSUInteger retry = 0; retry < 2; retry++) {
        if (attempt() || isAbsent(*deviceID)) {
            *deviceID = kAudioObjectUnknown;
            return YES;
        }
    }
    return NO;
}


+ (AudioDeviceID)systemDefaultOutputDeviceID {
    AudioDeviceID deviceID = kAudioObjectUnknown;
    [self readSystemDefaultOutputDeviceID:&deviceID];
    return deviceID;
}

// One fixed-size property read or write, with the answer separate from the
// success: the shape every accessor below is written in.
BOOL VibeReadDeviceProperty(AudioObjectID object, AudioObjectPropertySelector selector,
                            AudioObjectPropertyScope scope, void *value, UInt32 size) {
    if (object == kAudioObjectUnknown || !value) {
        return NO;
    }
    AudioObjectPropertyAddress addr = { selector, scope, kAudioObjectPropertyElementMain };
    UInt32 ioSize = size;
    return AudioObjectGetPropertyData(object, &addr, 0, NULL, &ioSize, value) == noErr
            && ioSize == size;
}

BOOL VibeWriteDeviceProperty(AudioObjectID object, AudioObjectPropertySelector selector,
                             const void *value, UInt32 size) {
    if (object == kAudioObjectUnknown || !value) {
        return NO;
    }
    AudioObjectPropertyAddress addr = { selector, kAudioObjectPropertyScopeGlobal,
                                        kAudioObjectPropertyElementMain };
    OSStatus status = AudioObjectSetPropertyData(object, &addr, 0, NULL, size, value);
    if (status != noErr) {
        LogWarn(@"CoreAudioUtil: set property '%c%c%c%c' on %u failed (OSStatus %d)",
                (char)(selector >> 24), (char)(selector >> 16), (char)(selector >> 8), (char)selector,
                object, (int)status);
    }
    return status == noErr;
}

+ (BOOL)readSystemDefaultOutputDeviceID:(AudioDeviceID *)deviceID {
    if (!deviceID) {
        return NO;
    }
    *deviceID = kAudioObjectUnknown;
    return VibeReadDeviceProperty(kAudioObjectSystemObject, kAudioHardwarePropertyDefaultOutputDevice,
                                  kAudioObjectPropertyScopeGlobal, deviceID, sizeof(*deviceID));
}

+ (BOOL)readModelUID:(NSString **)modelUID forDeviceID:(AudioDeviceID)deviceID {
    if (!modelUID) {
        return NO;
    }
    *modelUID = nil;
    if (deviceID == kAudioObjectUnknown) {
        return NO;
    }
    AudioObjectPropertyAddress addr = {
            kAudioDevicePropertyModelUID,
            kAudioObjectPropertyScopeGlobal,
            kAudioObjectPropertyElementMain
    };
    if (!AudioObjectHasProperty(deviceID, &addr)) {
        return YES;
    }
    CFStringRef value = NULL;
    UInt32 size = sizeof(value);
    OSStatus status = AudioObjectGetPropertyData(deviceID, &addr, 0, NULL, &size, &value);
    if (status != noErr || !value) {
        if (value) {
            CFRelease(value);
        }
        return NO;
    }
    *modelUID = CFBridgingRelease(value);
    return YES;
}

+ (BOOL)readUID:(NSString **)uid forDeviceID:(AudioDeviceID)deviceID {
    if (!uid) {
        return NO;
    }
    *uid = nil;
    if (deviceID == kAudioObjectUnknown) {
        return NO;
    }
    AudioObjectPropertyAddress addr = {
            kAudioDevicePropertyDeviceUID,
            kAudioObjectPropertyScopeGlobal,
            kAudioObjectPropertyElementMain
    };
    // A few virtual devices expose no UID at all. That is a complete read with
    // an absent optional value, not a reason to discard the whole snapshot.
    if (!AudioObjectHasProperty(deviceID, &addr)) {
        return YES;
    }
    CFStringRef value = NULL;
    UInt32 size = sizeof(value);
    OSStatus status = AudioObjectGetPropertyData(deviceID, &addr, 0, NULL, &size, &value);
    if (status != noErr || !value) {
        if (value) {
            CFRelease(value);
        }
        return NO;
    }
    *uid = CFBridgingRelease(value);
    return YES;
}

+ (BOOL)readName:(NSString **)name forDeviceID:(AudioDeviceID)deviceID {
    if (!name) {
        return NO;
    }
    *name = nil;
    if (deviceID == kAudioObjectUnknown) {
        return NO;
    }
    AudioObjectPropertyAddress addr = {
            kAudioObjectPropertyName,
            kAudioObjectPropertyScopeGlobal,
            kAudioObjectPropertyElementMain
    };
    CFStringRef value = NULL;
    UInt32 size = sizeof(value);
    OSStatus status = AudioObjectGetPropertyData(deviceID, &addr, 0, NULL, &size, &value);
    if (status != noErr || !value) {
        if (value) {
            CFRelease(value);
        }
        return NO;
    }
    NSString *readName = CFBridgingRelease(value);
    if (readName.length == 0) {
        return NO;
    }
    *name = readName;
    return YES;
}

+ (BOOL)readHasOutputChannels:(BOOL *)hasOutputChannels
                  forDeviceID:(AudioDeviceID)deviceID {
    if (!hasOutputChannels) {
        return NO;
    }
    UInt32 count = 0;
    BOOL read = [self readOutputChannelCount:&count forDeviceID:deviceID];
    *hasOutputChannels = read && count > 0;
    return read;
}

+ (BOOL)readOutputChannelCount:(UInt32 *)count forDeviceID:(AudioDeviceID)deviceID {
    *count = 0;
    if (deviceID == kAudioObjectUnknown) {
        return NO;
    }
    const AudioObjectPropertyAddress addr = kVibeStreamConfigurationAddress;
    UInt32 size = 0;
    if (AudioObjectGetPropertyDataSize(deviceID, &addr, 0, NULL, &size) != noErr) {
        return NO;
    }
    if (size == 0) {
        return YES;
    }
    AudioBufferList *bufferList = (AudioBufferList *)malloc(size);
    if (!bufferList) {
        return NO;
    }
    OSStatus status = AudioObjectGetPropertyData(deviceID, &addr, 0, NULL, &size, bufferList);
    size_t header = offsetof(AudioBufferList, mBuffers);
    BOOL valid = status == noErr && size >= header && bufferList->mNumberBuffers <= (size - header) / sizeof(AudioBuffer);
    uint64_t total = 0;
    if (valid) {
        for (UInt32 i = 0; i < bufferList->mNumberBuffers; i++) total += bufferList->mBuffers[i].mNumberChannels;
    }
    free(bufferList);
    if (!valid || total > UINT32_MAX) return NO;
    *count = (UInt32)total;
    return YES;
}

@end
