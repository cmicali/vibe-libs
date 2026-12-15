//
//  AudioVoiceBusRender.m
//  vibe-libs
//
//  The audio thread's side of the bus: VibeVoiceBusRender and its mix
//  helpers. Plain C over the mix (AudioVoiceBusInternal.h).
//

#import "AudioVoiceBusInternal.h"
#import "VibeMacros.h"

#import <Accelerate/Accelerate.h>
#import <AudioToolbox/AudioToolbox.h>

#pragma mark - The audio thread

// The stamps are a seqlock: the version goes odd, the words are written,
// the version goes even, with fences either side of the words so a reader
// that saw the same even version before and after its copy has a coherent
// one. Every word is an atomic, so the copy is race-free, not merely
// detected as torn.
static inline void VibeStampWrite(VibeVoiceSlot *slot, VibeVoiceStamp *field, const AudioTimeStamp *base,
                                  uint64_t frameOffset, double ticksPerFrame) CA_REALTIME_API {
    Float64 sampleTime = base->mSampleTime;
    UInt64 hostTime = base->mHostTime;
    uint32_t flags = base->mFlags;
    if (flags & kAudioTimeStampSampleTimeValid) {
        sampleTime += (Float64)frameOffset;
    }
    if (flags & kAudioTimeStampHostTimeValid) {
        hostTime += (UInt64)((double)frameOffset * ticksPerFrame);
    }
    uint64_t bits;
    memcpy(&bits, &sampleTime, sizeof(bits));
    atomic_fetch_add_explicit(&slot->stampVersion, 1, memory_order_relaxed);
    atomic_thread_fence(memory_order_release);
    atomic_store_explicit(&field->sampleTimeBits, bits, memory_order_relaxed);
    atomic_store_explicit(&field->hostTime, hostTime, memory_order_relaxed);
    atomic_store_explicit(&field->flags, flags, memory_order_relaxed);
    atomic_thread_fence(memory_order_release);
    atomic_fetch_add_explicit(&slot->stampVersion, 1, memory_order_relaxed);
}

static void VibeVoiceDie(VibeVoiceSlot *slot, int32_t reason, uint64_t renderSequence) CA_REALTIME_API {
    int32_t expected = VibeVoiceStateLive;
    int32_t none = VibeVoiceEndNone;
    atomic_compare_exchange_strong_explicit(&slot->endedReason, &none, reason,
                                            memory_order_relaxed, memory_order_relaxed);
    atomic_store_explicit(&slot->diedAtRender, renderSequence, memory_order_relaxed);
    atomic_compare_exchange_strong_explicit(&slot->state, &expected, VibeVoiceStateDead,
                                            memory_order_release, memory_order_relaxed);
}

// The calls the compiler cannot check: vDSP and vForce, which neither allocate
// nor block but carry no attribute, and the debug sleep of a held render.
VIBE_REALTIME_UNCHECKED_BEGIN
#if DEBUG
static inline void VibeVoiceBusHoldWait(void) CA_REALTIME_API {
    usleep(200);
}
#endif
static inline void VibeVoiceMixAdd(const float *ring, float *out, uint32_t frames) CA_REALTIME_API {
    vDSP_vadd(ring, 1, out, 1, out, 1, frames);
}

static inline void VibeVoiceMixAtGain(const float *ring, float gain, float *out, uint32_t frames) CA_REALTIME_API {
    vDSP_vsma(ring, 1, &gain, out, 1, out, 1, frames);
}

static inline void VibeVoiceMixAtGains(const float *ring, const float *gains, float *out, uint32_t frames) CA_REALTIME_API {
    vDSP_vma(ring, 1, gains, 1, out, 1, out, 1, frames);
}

static inline void VibeVoiceLinearRamp(float first, float step, float *out, uint32_t count) CA_REALTIME_API {
    vDSP_vramp(&first, &step, out, 1, count);
}

// The equal-power root, floored at zero so a rounding below it is not a NaN.
static inline void VibeVoiceSquareRoot(float *samples, uint32_t count) CA_REALTIME_API {
    float zero = 0;
    vDSP_vthr(samples, 1, &zero, samples, 1, count);
    int n = (int)count;
    vvsqrtf(samples, samples, &n);
}

static inline void VibeVoiceFill(float value, float *out, uint32_t count) CA_REALTIME_API {
    vDSP_vfill(&value, out, 1, count);
}
VIBE_REALTIME_END

// Everything the audio thread does; the checked region makes a blocking call a
// build error.
VIBE_REALTIME_CHECKED_BEGIN

// VibeFadeGainAtFrame for `count` consecutive frames from `firstFrame`, in
// ramp form: one vDSP ramp over the linear term (the gain, or the power under
// an equal-power root), the root through vForce, and `to` for every frame at
// or past the end. The same values to a rounding; the bus tests compare a
// rendered fade against the per-frame function at 1e-6.
static inline void VibeVoiceGainRamp(VibeFadeCurve curve, float from, float to, uint32_t firstFrame, uint32_t frames,
                                     uint32_t count, float *gains) CA_REALTIME_API {
    uint32_t ramped = frames > firstFrame ? frames - firstFrame : 0;
    if (ramped > count) {
        ramped = count;
    }
    if (ramped) {
        BOOL equalPower = curve == VibeFadeCurveEqualPower;
        float start = equalPower ? from * from : from;
        float step = ((equalPower ? to * to : to) - start) / (float)frames;
        VibeVoiceLinearRamp(start + step * (float)firstFrame, step, gains, ramped);
        if (equalPower) {
            VibeVoiceSquareRoot(gains, ramped);
        }
    }
    if (count > ramped) {
        VibeVoiceFill(to, gains + ramped, count - ramped);
    }
}

// Mixes `count` of the voice's frames, from `first` past `consumed`, at the
// ramp's gain or `gain`, times the file's. The ring read is at most two
// contiguous spans, each one vector operation per channel; a fading voice's
// gains are one ramp per span, shared by its channels, with the file's gain
// folded into its ends. For an equal-power ramp that scales the squared terms
// by its square, so the root comes out scaled by it. At a gain of exactly 1
// the frames are added untouched.
static inline void VibeVoiceMixFrames(VibeVoiceMix *mix, uint32_t s, const VibeVoiceSlot *slot, AudioBufferList *output,
                                      uint32_t channels, uint64_t consumed, uint32_t first, uint32_t count,
                                      BOOL ramping, float gain, float fileGain, uint32_t overlap, uint8_t *changedFrames) CA_REALTIME_API {
    uint32_t readIndex = (uint32_t)(consumed & mix->mask);
    float level = gain * fileGain;
    for (uint32_t done = first; done < first + count; ) {
        uint32_t index = (readIndex + done) & mix->mask;
        uint32_t span = first + count - done;
        if (span > mix->capacity - index) {
            span = mix->capacity - index;
        }
        if (span > kVibeVoiceBusMaxRenderFrames) {
            span = kVibeVoiceBusMaxRenderFrames;
        }
        uint32_t overlapping = done < overlap ? MIN(span, overlap - done) : 0;
        BOOL scaled = ramping || level != kVibeFileGainUnity;
        if (changedFrames) {
            uint32_t marked = scaled ? span : overlapping;
            memset(changedFrames + done, 1, marked);
            memcpy(changedFrames + done + marked, slot->conversionRing + index + marked, span - marked);
        }
        if (ramping) {
            VibeVoiceGainRamp((VibeFadeCurve)slot->rampCurve, slot->rampFrom * fileGain, slot->rampTo * fileGain,
                              slot->rampElapsed + done, slot->rampFrames, span, mix->gains);
        }
        for (uint32_t c = 0; c < channels; c++) {
            const float *ring = mix->rings[s][c] + index;
            float *out = (float *)output->mBuffers[c].mData + done;
            if (ramping) {
                VibeVoiceMixAtGains(ring, mix->gains, out, span);
            }
            else if (level == kVibeFileGainUnity) {
                VibeVoiceMixAdd(ring, out, span);
            }
            else {
                VibeVoiceMixAtGain(ring, level, out, span);
            }
        }
        done += span;
    }
}

OSStatus VibeVoiceBusRender(VibeVoiceMix *mix, BOOL *isSilence, const AudioTimeStamp *timestamp,
                            AVAudioFrameCount frameCount, AudioBufferList *output) CA_REALTIME_API {
    return VibeVoiceBusRenderMarked(mix, isSilence, timestamp, frameCount, output, NULL);
}

OSStatus VibeVoiceBusRenderMarked(VibeVoiceMix *mix, BOOL *isSilence, const AudioTimeStamp *timestamp,
                            AVAudioFrameCount frameCount, AudioBufferList *output, uint8_t * _Nullable changedFrames) CA_REALTIME_API {
    if (changedFrames) memset(changedFrames, 0, frameCount);
    atomic_store_explicit(&mix->inRender, 1, memory_order_seq_cst);
#if DEBUG
    if (atomic_load_explicit(&mix->holdRender, memory_order_relaxed)) {
        atomic_fetch_add_explicit(&mix->rendersHeld, 1, memory_order_seq_cst);
        while (atomic_load_explicit(&mix->holdRender, memory_order_relaxed)) {
            VibeVoiceBusHoldWait();
        }
        atomic_fetch_sub_explicit(&mix->rendersHeld, 1, memory_order_seq_cst);
    }
#endif
    uint64_t renderSequence = atomic_load_explicit(&mix->renderSequence, memory_order_relaxed);
    uint32_t channels = output->mNumberBuffers < mix->channels ? output->mNumberBuffers : mix->channels;
    for (uint32_t c = 0; c < output->mNumberBuffers; c++) {
        memset(output->mBuffers[c].mData, 0, output->mBuffers[c].mDataByteSize);
    }
    uint32_t mixedFrames = 0;
    for (uint32_t s = 0; s < kVoiceSlots; s++) {
        VibeVoiceSlot *slot = &mix->slots[s];
        if (atomic_load_explicit(&slot->state, memory_order_acquire) != VibeVoiceStateLive) {
            continue;
        }
        // Adopt a new ramp from the current gain. Adoption un-pauses, which is
        // how a resume, a seek's fade-in and a cancelled pause all work with
        // no resume action; zero frames land at once.
        uint64_t word = atomic_load_explicit(&slot->ramp, memory_order_acquire);
        uint32_t sequence = (uint32_t)(word >> 44) & 0xFFFFF;
        if (sequence != 0 && sequence != slot->rampSequence) {
            slot->rampSequence = sequence;
            slot->rampFrom = atomic_load_explicit(&slot->gain, memory_order_relaxed);
            slot->rampTo = (float)(word & 0xFFFF) / 65535.0f;
            slot->rampFrames = (uint32_t)((word >> 16) & 0xFFFFFF);
            slot->rampElapsed = 0;
            slot->rampCurve = (int32_t)((word >> 40) & 3);
            slot->rampAction = (int32_t)((word >> 42) & 3);
            atomic_store_explicit(&slot->paused, 0, memory_order_relaxed);
            if (slot->rampFrames == 0) {
                atomic_store_explicit(&slot->gain, slot->rampTo, memory_order_relaxed);
                if (slot->rampAction == VibeVoiceActionRetire) {
                    VibeVoiceDie(slot, VibeVoiceEndRetired, renderSequence);
                    continue;
                }
                if (slot->rampAction == VibeVoiceActionPause) {
                    atomic_store_explicit(&slot->paused, 1, memory_order_relaxed);
                    slot->consuming = 0;
                }
            }
        }
        if (atomic_load_explicit(&slot->paused, memory_order_relaxed)) {
            continue;
        }
        // Before `written`, and sequentially consistent, paired with the
        // take-back: either this render sees the cut, or the take-back sees
        // it in flight and waits for it. A render that sees the cut lifted
        // sees `written` moved back to it.
        uint64_t cut = atomic_load_explicit(&slot->cut, memory_order_seq_cst);
        uint64_t written = atomic_load_explicit(&slot->written, memory_order_acquire);
        // After `written`, relaxed: the decoder publishes a boundary before
        // any frame past it, and `written`'s acquire already orders that
        // store before this load, so the frames this render can see carry
        // their boundary.
        uint64_t boundary = atomic_load_explicit(&slot->boundary, memory_order_relaxed);
        // Sequentially consistent, paired with the reopen's withdrawal of the
        // end: either this render sees the end withdrawn, or the reopen sees
        // this render in flight and waits for its verdict.
        uint64_t endOfStream = atomic_load_explicit(&slot->endOfStream, memory_order_seq_cst);
        uint64_t consumed = atomic_load_explicit(&slot->consumed, memory_order_relaxed);
        if (consumed <= cut && cut < written) {
            written = cut; // a voice already past the cut keeps going, and the take-back fails
        }
        uint64_t available = written - consumed;
        uint32_t frames = available < frameCount ? (uint32_t)available : frameCount;
        BOOL ramping = slot->rampElapsed < slot->rampFrames;
        BOOL landsHere = NO;
        if (ramping && slot->rampAction != VibeVoiceActionNone) {
            // A pause or retire lands on an exact frame: nothing past it is mixed.
            uint32_t untilLanding = slot->rampFrames - slot->rampElapsed;
            if (untilLanding <= frames) {
                frames = untilLanding;
                landsHere = YES;
            }
        }
        if (frames > 0) {
            float gain = atomic_load_explicit(&slot->gain, memory_order_relaxed);
            float fileGain = atomic_load_explicit(&slot->fileGain, memory_order_relaxed);
            // The file gain changes on the boundary frame, the successor's
            // first: the frames before it are the ending file's, at its gain.
            // A boundary is crossed once, by the render that mixes its frame,
            // and never inside a cut, which ends at it. Its gain was stored
            // before the hand-off that the boundary's release follows.
            uint32_t ending = frames;
            if (boundary != kUnset && boundary >= consumed && boundary - consumed < frames) {
                ending = (uint32_t)(boundary - consumed);
            }
            VibeVoiceMixFrames(mix, s, slot, output, channels, consumed, 0, ending, ramping, gain, fileGain, mixedFrames, changedFrames);
            if (ending < frames) {
                fileGain = atomic_load_explicit(&slot->successorGain, memory_order_relaxed);
                atomic_store_explicit(&slot->fileGain, fileGain, memory_order_relaxed);
                VibeVoiceMixFrames(mix, s, slot, output, channels, consumed, ending, frames - ending, ramping, gain, fileGain, mixedFrames, changedFrames);
            }
            if (atomic_load_explicit(&mix->pendingOverlay, memory_order_acquire) & kOverlayReady) {
                mix->readOverlay = atomic_exchange_explicit(&mix->pendingOverlay, mix->readOverlay,
                                                             memory_order_acq_rel) & ~kOverlayReady;
            }
            const VibeOverlaySlice *layer = &mix->overlays[mix->readOverlay];
            if (layer->add && slot->rampAction != VibeVoiceActionRetire &&
                layer->voice == atomic_load_explicit(&slot->generation, memory_order_relaxed)) {
                uint64_t origin = atomic_load_explicit(&slot->armedConsumed, memory_order_relaxed) + layer->base;
                // A gapless successor may be audible before the queue adopts it.
                uint64_t split = atomic_load_explicit(&slot->armedWritten, memory_order_relaxed) + layer->base;
                uint32_t count = frames;
                if (boundary != kUnset && boundary > split) {
                    count = boundary > consumed ? ending : 0;
                }
                if (count && consumed >= origin && layer->add(layer->bytes,
                        layer->start + (consumed - origin) / layer->rate, layer->rate, count, output)) {
                    if (changedFrames) memset(changedFrames, 1, count);
                }
            }
            if (!slot->consuming) {
                slot->consuming = 1;
                VibeStampWrite(slot, &slot->startStamp, timestamp, 0, mix->hostTicksPerFrame);
            }
            consumed += frames;
            atomic_store_explicit(&slot->consumed, consumed, memory_order_release);
            mixedFrames = MAX(mixedFrames, frames);
        }
        if (frames < frameCount && !landsHere && endOfStream == kUnset) {
            // Hold the position, zero-fill (already zero), count it.
            atomic_fetch_add_explicit(&slot->underrun, frameCount - frames, memory_order_relaxed);
        }
        if (ramping) {
            // Block frames, not consumed frames: a starved retiring voice
            // still dies on schedule, and a landing here is exact.
            uint32_t advance = landsHere ? frames : frameCount;
            slot->rampElapsed = slot->rampElapsed + advance >= slot->rampFrames
                    ? slot->rampFrames : slot->rampElapsed + advance;
            if (slot->rampElapsed >= slot->rampFrames) {
                atomic_store_explicit(&slot->gain, slot->rampTo, memory_order_relaxed);
                if (slot->rampAction == VibeVoiceActionRetire) {
                    VibeVoiceDie(slot, VibeVoiceEndRetired, renderSequence);
                    continue;
                }
                if (slot->rampAction == VibeVoiceActionPause) {
                    atomic_store_explicit(&slot->paused, 1, memory_order_relaxed);
                    slot->consuming = 0;
                }
            }
            else {
                atomic_store_explicit(&slot->gain,
                                      VibeFadeGainAtFrame((VibeFadeCurve)slot->rampCurve, slot->rampFrom, slot->rampTo,
                                                          slot->rampElapsed, slot->rampFrames),
                                      memory_order_relaxed);
            }
        }
        if (endOfStream != kUnset && consumed >= endOfStream) {
            VibeVoiceDie(slot, VibeVoiceEndOfStream, renderSequence);
        }
    }
    *isSilence = mixedFrames == 0;
    atomic_store_explicit(&mix->renderSequence, renderSequence + 1, memory_order_release);
    atomic_store_explicit(&mix->inRender, 0, memory_order_release);
    return noErr;
}

VIBE_REALTIME_END
