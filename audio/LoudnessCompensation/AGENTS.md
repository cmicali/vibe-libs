# audio/LoudnessCompensation

Loudness compensation: at a lower listening level, ears hear less bass and treble, so this stage adds them back as the level goes down, by the ISO 226:2003 equal-loudness contours. It is one realtime stage with a plain C API, `VibeLoudnessCompensation.h`. It depends on `core/Common` for the realtime macros, `audio/DSP` for the fade math, and `audio/Listening` for its biquads, `VibeListeningBiquad.h`, which it uses as they are. It reads no app's settings, strings, or types.

## The boost

**Full volume is taken as 83 phon**, and the level heard is 83 phon less the attenuation the host reports, in dB. The host adds up the attenuation: its own volume's cut and the device's.

**The boost is ISO 226:2003's difference, matched at 1 kHz.** At each of the standard's 29 frequencies, from 20 Hz to 12.5 kHz, it is the contour at the level heard less the contour at 83 phon, each taken relative to its level at 1 kHz. The contours come from the standard's equation 1 and its Table 1. Between the frequencies it is interpolated on a log scale. Under 20 Hz it is 20 Hz's, and over 12.5 kHz, where the standard stops, it holds 12.5 kHz's. `VibeLoudnessCompensationISOBoostDB` gives it.

The target gain is capped at +12 dB or the attenuation, whichever is smaller. Cuts follow the contour. At 83 dB down the level reaches zero phon. Deeper attenuation uses that contour.

## The fit

The stage fits the gains of two low shelves, a high shelf, and peaking filters to the contour. Each section has unity magnitude at 1 kHz. The high shelf moves below Nyquist at lower rates, and peaks outside the usable band stay neutral.

Gauss-Newton fits the gains at the ISO frequencies and on a logarithmic grid up to 16 kHz or Nyquist. The grid includes DC and Nyquist. Each round gives more weight to the largest errors. Regularization keeps neighbouring bands from trading large, opposing gains. When the response approaches the cap, the fitter lowers the target ceiling and repeats.

The response target is within 1.5 dB from 20 Hz to 16 kHz, up to Nyquist. The tests measure a low-level impulse so that peak protection stays idle. `VibeLoudnessCompensationResponseDB` gives the settled small-signal response.

## The stage

**A host creates a stage at its output's rate and channels**, publishes an attenuation from one thread at a time, and renders slices through it in place on the audio thread. A change of rate or channels needs a new stage. A host frees a stage only with no render inside it. `audio/Player` is the one host today, and its AGENTS.md says where it runs the stage.

At no attenuation the stage passes through exactly once both the fade and any peak reduction have ended. Attenuation below 0.001 dB builds a neutral program.

An attenuation becomes a filter bank on the publisher's thread. The render takes the newest published pointer. The publisher frees a superseded bank that the render never took.

**The render crossfades to a new program over 10 ms**, linearly, frame by frame, with `audio/DSP`'s `VibeFadeGainAtFrame`. It runs both programs over the fade, the old one on a copy of the input with its own filter state. The new one starts from a copy of the old one's state, since only the gains moved, or at rest when the old one was neutral, where filters at 0 dB hold theirs. A program that arrives during a fade waits until it ends, so a volume drag plays the newest one each time. When a fade ends, the render pushes the old program onto a lock-free retired list, and the next publish frees it.

**The biquads are transposed direct form II**, with the state in double, per channel and band. A state under 1e-25 is flushed to zero after each chunk. The render works in chunks of at most 512 frames, its scratch's length.

Peak protection follows the crossfade and links the channels. It takes gain off immediately, holds for 50 ms, and returns to unity over at most 100 ms. This protects the meter and the output when hardware attenuation follows the software fader. Nonfinite input is silenced on the affected channel before the filters see it.

The stage reports the published attenuation and the settled 50 Hz boost separately from the last rendered boost. During a fade the rendered report blends the filters' complex responses at 50 Hz. The engaged flag includes the last slice that changed samples.

**TRAP: Clang drops a memset(0) after calloc, and turns malloc and memset into calloc.** Every allocation the render writes takes a volatile write per page on the publisher's thread, so the audio thread takes no page fault.

## Tests

The tests measure the rendered filter bank against an independent copy of the ISO table. They cover unity at 1 kHz, the cap, rates from 8 to 384 kHz, deep attenuation, neutral output, ramps, and all channel counts. Concurrent publication and retirement run under the sanitizers. The player tests cover peak protection and recovery from a nonfinite sample through the whole chain.
