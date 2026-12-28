//
//  AudioMasterBus.m
//  vibe-libs
//

#import "VibeDoP.h"
#import "AudioMasterBusInternal.h"
#import "VibeMacros.h"
#import <Accelerate/Accelerate.h>

// The calls the compiler cannot check: the volume's vDSP, which Accelerate
// attributes with nothing, and, in debug builds, the sleep of a test's render
// held inside the pipeline.
VIBE_REALTIME_UNCHECKED_BEGIN
// `start` onward by `step` per frame; a step of 0 scales exactly.
static inline void VibeMasterBusRamp(float *samples, float start, float step, UInt32 frames) CA_REALTIME_API {
    vDSP_vrampmul(samples, 1, &start, &step, samples, 1, frames);
}
#if DEBUG
static inline void VibeMasterBusHoldWait(void) CA_REALTIME_API {
    usleep(kRenderLeaveSpinMicroseconds);
}
#endif
VIBE_REALTIME_END

// Everything the audio thread does; the checked region makes a blocking call a
// build error.
VIBE_REALTIME_CHECKED_BEGIN
static inline double VibeMasterBusTicksPerFrame(const VibeMasterBus *master) CA_REALTIME_API {
    return atomic_load_explicit(&master->hostTicksPerFrame, memory_order_relaxed);
}

static inline void VibeMasterBusZero(AudioBufferList *data, UInt32 offset, UInt32 frames) CA_REALTIME_API {
    for (UInt32 b = 0; b < data->mNumberBuffers; b++) {
        if (data->mBuffers[b].mData) {
            memset((float *)data->mBuffers[b].mData + offset, 0, frames * sizeof(float));
        }
    }
}

// The varispeed's source, and the slice's without one: the bus the slice
// read, which is `context`.
static OSStatus VibeMasterBusSource(void *context, const AudioTimeStamp *stamp, UInt32 frames,
                                    AudioBufferList *into, uint8_t *marks) CA_REALTIME_API {
    BOOL silence = NO;
    return VibeVoiceBusRenderMarked(context, &silence, stamp, frames, into, marks);
}

// What the volume did to a slice, for dither.
typedef enum {
    VibeMasterBusVolumeUnity,   // untouched
    VibeMasterBusVolumeScaled,  // scaled, or ramped
    VibeMasterBusVolumeZeroed,  // settled at 0: silence, which dither leaves silent
} VibeMasterBusVolumeEffect;

// After the meter, so a level display shows the signal whatever the volume. A
// change ramps linearly across one slice, so a drag cannot zipper. Settled at
// 0 it writes zeros rather than a product, which a NaN would survive.
static VibeMasterBusVolumeEffect VibeMasterBusApplyVolume(VibeMasterBus *master, AudioBufferList *list,
                                                          uint32_t channels, UInt32 frames) CA_REALTIME_API {
    float target = atomic_load_explicit(&master->silent, memory_order_relaxed)
            ? 0.0f : atomic_load_explicit(&master->volume, memory_order_relaxed);
    if (atomic_exchange_explicit(&master->volumeSnap, 0, memory_order_acquire)) {
        master->volumeApplied = target;
    }
    float from = master->volumeApplied;
    if (from == target && target == 1.0f) {
        return VibeMasterBusVolumeUnity;
    }
    if (from == target && target == 0.0f) {
        VibeMasterBusZero(list, 0, frames);
        return VibeMasterBusVolumeZeroed;
    }
    float step = (target - from) / (float)frames;
    for (uint32_t c = 0; c < channels; c++) {
        VibeMasterBusRamp(list->mBuffers[c].mData, from, step, frames);
    }
    master->volumeApplied = target;
    return VibeMasterBusVolumeScaled;
}

// One slice, no larger than a hosted unit accepts, straight into `data` at
// `offset`.
static OSStatus VibeMasterBusRenderSlice(VibeMasterBus *master, const AudioTimeStamp *hostStamp, UInt32 offset, UInt32 frames,
                                         AudioBufferList *data) CA_REALTIME_API {
    VibeStereoBufferList slice = VibeStereoBufferListSpan(data, VibeMasterBusChannels(master), offset, frames);
    uint32_t channels = slice.mNumberBuffers;
    AudioBufferList *list = (AudioBufferList *)&slice;
    // The stamp every stage sees: sample time on the output timeline, host
    // time from the output unit's cycle when it has one, advanced for a later
    // slice of it.
    uint64_t rendered = atomic_load_explicit(&master->frames, memory_order_relaxed);
    AudioTimeStamp stamp = {0};
    stamp.mSampleTime = (Float64)rendered;
    stamp.mFlags = kAudioTimeStampSampleTimeValid;
    if (hostStamp && (hostStamp->mFlags & kAudioTimeStampHostTimeValid)) {
        stamp.mHostTime = hostStamp->mHostTime + (UInt64)(offset * VibeMasterBusTicksPerFrame(master));
        stamp.mFlags |= kAudioTimeStampHostTimeValid;
    }
    atomic_store_explicit(&master->pendingFrames, frames, memory_order_release);
    OSStatus status = noErr;
    // Every pointer the queue withdraws is loaded sequentially consistent,
    // after the door's CAS: either the withdrawal is seen here, or the
    // queue's wait sees this render inside, whether or not the gate is closed.
    VibeVoiceMix *mix = atomic_load_explicit(&master->mix, memory_order_seq_cst);
#if DEBUG
    // The held render has read the bus: whatever the queue withdraws now,
    // this render is inside it until the hold lifts.
    if (atomic_load_explicit(&master->holdRenderInside, memory_order_relaxed)) {
        atomic_fetch_add_explicit(&master->rendersHeld, 1, memory_order_seq_cst);
        while (atomic_load_explicit(&master->holdRenderInside, memory_order_relaxed)) {
            VibeMasterBusHoldWait();
        }
        atomic_fetch_sub_explicit(&master->rendersHeld, 1, memory_order_seq_cst);
    }
#endif
    VibeVarispeed *varispeed = NULL;
    BOOL pitched = NO;
    BOOL processed = NO;
    uint8_t mask[kVibeMasterBusMaxFrames];
    BOOL dop = atomic_load_explicit(&master->dop, memory_order_relaxed);
    BOOL tracking = dop || (master->dither && VibeDitherSupportsBits(VibeDitherBits(master->dither)));
    uint8_t *marks = tracking ? mask : NULL;
    if (!mix) {
        // No bus is published only with the output stopped, around a segment
        // rebuild that replaces the varispeed too.
        VibeMasterBusZero(list, 0, frames);
        if (marks) memset(marks, 0, frames);
    }
    else {
        // Read once: a re-host swaps the pointer, and this render finishes
        // inside the stage it read.
        varispeed = atomic_load_explicit(&master->varispeed, memory_order_seq_cst);
        // The last dry warm-up slice arms the converter for the next slice.
        BOOL wasEngaged = varispeed && VibeVarispeedEngaged(varispeed);
        status = varispeed ? VibeVarispeedRenderMarked(varispeed, VibeMasterBusSource, mix, &stamp, frames, list, marks)
                           : VibeMasterBusSource(mix, &stamp, frames, list, marks);
        pitched = wasEngaged && VibeVarispeedEngaged(varispeed);
    }
    if (dop) {
        // TRAP: no stage may touch DoP, the volume and the meter included. The
        // DAC holds the volume, and the meter would read the markers as sound.
        float *samples[kVibeRenderMaxChannels];
        for (uint32_t c = 0; c < channels; c++) samples[c] = list->mBuffers[c].mData;
        VibeDoPRestamp(samples, channels, frames, marks, &master->dopMarkerB);
        if (atomic_load_explicit(&master->silent, memory_order_relaxed)) {
            VibeMasterBusZero(list, 0, frames);
        }
        atomic_store_explicit(&master->soundEffectsProcessing, false, memory_order_relaxed);
        atomic_store_explicit(&master->frames, rendered + frames, memory_order_release);
        atomic_store_explicit(&master->pendingFrames, 0, memory_order_release);
        return status;
    }
    VibeFXChain *chain = atomic_load_explicit(&master->chain, memory_order_seq_cst);
    if (chain) {
        BOOL changed;
        OSStatus fxStatus = VibeFXChainRenderReportingChanges(chain, &stamp, frames, list, &changed);
        processed |= changed;
        if (fxStatus != noErr) {
            // A failed effect leaves nothing usable: the slice is silence,
            // and the status reaches the output unit, which counts a dropout.
            VibeMasterBusZero(list, 0, frames);
            status = fxStatus;
        }
    }
    // Both stages run before the meter, so a level display shows what is heard.
    VibeListeningStage *listening = atomic_load_explicit(&master->listening, memory_order_seq_cst);
    float *buffers[kVibeRenderMaxChannels];
    for (uint32_t c = 0; c < channels; c++) buffers[c] = list->mBuffers[c].mData;
    BOOL hasListening = listening && VibeListeningStageChannels(listening) == channels;
    if (hasListening) {
        processed |= VibeListeningStageRender(listening, buffers, frames);
    }
    VibeLoudnessEqualizer *loudness = atomic_load_explicit(&master->loudness, memory_order_seq_cst);
    if (loudness && VibeLoudnessEqualizerChannels(loudness) == channels) {
        processed |= VibeLoudnessEqualizerRender(loudness, buffers, frames);
    }
    VibeLoudnessCompensation *compensation = atomic_load_explicit(&master->compensation, memory_order_seq_cst);
    BOOL hasCompensation = compensation && VibeLoudnessCompensationChannels(compensation) == channels;
    if (hasCompensation) {
        VibeLoudnessCompensationRender(compensation, buffers, frames);
        processed |= VibeLoudnessCompensationEngaged(compensation);
    }
    VibeLevelMeter *meter = atomic_load_explicit(&master->meter, memory_order_seq_cst);
    if (meter) {
        VibeLevelMeterRender(meter, buffers, channels, frames, &stamp);
    }
    VibeMasterBusVolumeEffect volume = VibeMasterBusApplyVolume(master, list, channels, frames);
    if (hasCompensation) processed |= VibeLoudnessCompensationProtectOutput(compensation, buffers, frames);
    if (hasListening) processed |= VibeListeningStageOutput(listening, buffers, frames);
    atomic_store_explicit(&master->soundEffectsProcessing, status == noErr && (pitched || processed), memory_order_relaxed);
    // A direct slice can straddle two files. Use its frame marks unless a
    // later stage processed the slice as a whole.
    BOOL changed = marks && memchr(marks, 1, frames) != NULL;
    processed |= volume == VibeMasterBusVolumeScaled;
    if (master->dither) {
        VibeDitherRenderMarked(master->dither, buffers, channels, frames,
                              volume != VibeMasterBusVolumeZeroed && (processed || changed),
                              processed ? NULL : marks);
    }
    atomic_store_explicit(&master->frames, rendered + frames, memory_order_release);
    atomic_store_explicit(&master->pendingFrames, 0, memory_order_release);
    return status;
}

// The pipeline over `data`'s first buffers — the output's channels — in
// slices of at most kVibeMasterBusMaxFrames, whatever count the output unit
// hands it; any further buffers stay silent.
OSStatus VibeMasterBusRender(void *context, const AudioTimeStamp *hostStamp, UInt32 frames,
                                    AudioBufferList *data) CA_REALTIME_API {
    VibeMasterBus *master = context;
    int32_t outside = 0;
    if (!atomic_compare_exchange_strong_explicit(&master->inRender, &outside, 1, memory_order_seq_cst, memory_order_seq_cst)) {
        // A render is inside: this one is silence, and the door stays that
        // render's to release.
        atomic_fetch_add_explicit(&master->refusedRenders, 1, memory_order_relaxed);
        if (data) {
            VibeMasterBusZero(data, 0, frames);
        }
        return noErr;
    }
    OSStatus status = noErr;
    uint32_t channels = VibeMasterBusChannels(master);
    BOOL usable = atomic_load_explicit(&master->gate, memory_order_seq_cst) && data && frames > 0
            && channels > 0 && channels <= kVibeRenderMaxChannels && data->mNumberBuffers >= channels;
    for (UInt32 c = 0; usable && c < channels; c++) {
        usable = data->mBuffers[c].mData != NULL;
    }
    if (!usable) {
        atomic_store_explicit(&master->soundEffectsProcessing, false, memory_order_relaxed);
        if (data) {
            VibeMasterBusZero(data, 0, frames);
        }
    }
    else {
        for (UInt32 offset = 0; offset < frames; ) {
            UInt32 count = frames - offset < kVibeMasterBusMaxFrames ? frames - offset : kVibeMasterBusMaxFrames;
            OSStatus sliceStatus = VibeMasterBusRenderSlice(master, hostStamp, offset, count, data);
            if (sliceStatus != noErr) {
                status = sliceStatus;
            }
            offset += count;
        }
        for (UInt32 b = channels; b < data->mNumberBuffers; b++) {
            if (data->mBuffers[b].mData) {
                memset(data->mBuffers[b].mData, 0, frames * sizeof(float));
            }
        }
    }
    atomic_store_explicit(&master->inRender, 0, memory_order_release);
    return status;
}
VIBE_REALTIME_END

#pragma mark - The queue's calls

VibeMasterBus *VibeMasterBusCreate(void) {
    VibeMasterBus *master = calloc(1, sizeof(VibeMasterBus));
    // TRAP: a zero-filled volume is silence.
    atomic_init(&master->volume, 1.0f);
    master->volumeApplied = 1.0f;
    atomic_init(&master->volumeSnap, 1);
    master->dither = VibeDitherCreate(arc4random() | ((uint64_t)arc4random() << 32));
    return master;
}

void VibeMasterBusSetVolume(VibeMasterBus *master, float gain) {
    atomic_store_explicit(&master->volume, gain, memory_order_relaxed);
}

void VibeMasterBusFree(VibeMasterBus *master) {
    VibeVarispeedFree(atomic_exchange_explicit(&master->varispeed, NULL, memory_order_seq_cst));
    VibeLoudnessEqualizerFree(atomic_exchange_explicit(&master->loudness, NULL, memory_order_seq_cst));
    VibeListeningStageFree(atomic_exchange_explicit(&master->listening, NULL, memory_order_seq_cst));
    VibeLoudnessCompensationFree(atomic_exchange_explicit(&master->compensation, NULL, memory_order_seq_cst));
    VibeDitherFree(master->dither);
    free(master);
}
