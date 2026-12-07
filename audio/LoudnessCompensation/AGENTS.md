# audio/LoudnessCompensation

Loudness compensation: at a lower listening level, ears hear less bass and treble, so this stage adds them back as the level goes down, by the ISO 226:2003 equal-loudness contours. It is one realtime stage with a plain C API, `VibeLoudnessCompensation.h`. It depends on `core/Common` for the realtime macros, `audio/DSP` for the fade math, and `audio/Listening` for its biquads, `VibeListeningBiquad.h`, which it uses as they are. It reads no app's settings, strings, or types.

## The boost

**Full volume is taken as 83 phon**, and the level heard is 83 phon less the attenuation the host reports, in dB. The host adds up the attenuation: its own volume's cut and the device's.

**The boost is ISO 226:2003's difference, matched at 1 kHz.** At each of the standard's 29 frequencies, from 20 Hz to 12.5 kHz, it is the contour at the level heard less the contour at 83 phon, each taken relative to its level at 1 kHz. The contours come from the standard's equation 1 and its Table 1. Between the frequencies it is interpolated on a log scale. Under 20 Hz it is 20 Hz's, and over 12.5 kHz, where the standard stops, it holds 12.5 kHz's. `VibeLoudnessCompensationISOBoostDB` gives it.

**The boost is held under +12 dB or the attenuation, whichever is smaller.** So a boost never brings a sample back past where full volume had it. It may cut: ISO's contours ask for up to 3 dB less from 1 to 5 kHz. `VibeLoudnessCompensationTargetDB` is the held boost. The attenuation is held to 60 dB, and a deeper one plays 60 dB's boost.

## The fit

**Four RBJ biquads play the boost**: low shelves at 90.3 Hz, Q 0.626, and 278.2 Hz, Q 0.572, a peak at 2737 Hz, Q 0.515, and a high shelf at 10142.2 Hz, Q 0.877. The shapes were searched once, offline, to hold the worst error lowest across the attenuations and the rates, with a response past the cap counted as a large error. Only the gains are fitted, at the stage's rate, so the solve is four unknowns. A band at 0.4 of the rate or higher stays at 0 dB, since it has too little room to shape and its gain runs away.

**The fit is Gauss-Newton on the gains**, over 120 points spaced on a log scale from 20 Hz to 16 kHz, or to 0.45 of the rate when that is lower. Eight steps make a round, and each round reweights the points by their error, so the worst error comes down, not only the mean. Six rounds make a fit. A fit ripples around a capped target, so where its response rises past the cap, the capped part of the target comes down by as much and it fits again, up to four times. A fit takes about 0.6 ms.

**It holds within 1.12 dB of the target** from 20 Hz to 16 kHz, at every attenuation from 0 to 60 dB, at rates of 32 kHz and up, and it never passes the cap there. Under 32 kHz the high shelf stays at 0 dB, so the treble isn't matched: at 22.05 kHz the error reaches 3 dB near the top. `VibeLoudnessCompensationResponseDB` is the fitted response, so an app can draw what plays.

## The stage

**A host creates a stage at its output's rate and channels**, publishes an attenuation from one thread at a time, and renders slices through it in place on the audio thread. A change of rate or channels needs a new stage. A host frees a stage only with no render inside it. `audio/Player` is the one host today, and its AGENTS.md says where it runs the stage.

**At no attenuation it is a bit-perfect pass-through.** An attenuation under 0.001 dB builds a neutral program. Once the fade to it is over, the render reads one flag and returns, so it touches no sample and counts no render.

**An attenuation becomes a program on the publisher's thread**: the four biquads at the stage's rate. The stage publishes it by pointer. A program the render never took is freed at the next publish.

**The render crossfades to a new program over 10 ms**, linearly, frame by frame, with `audio/DSP`'s `VibeFadeGainAtFrame`. It runs both programs over the fade, the old one on a copy of the input with its own filter state. The new one starts from a copy of the old one's state, since only the gains moved, or at rest when the old one was neutral, where filters at 0 dB hold theirs. A program that arrives during a fade waits until it ends, so a volume drag plays the newest one each time. When a fade ends, the render pushes the old program onto a lock-free retired list, and the next publish frees it.

**The biquads are transposed direct form II**, with the state in double, per channel and band. A state under 1e-25 is flushed to zero after each chunk. The render works in chunks of at most 512 frames, its scratch's length.

**It reports what it plays.** `VibeLoudnessCompensationEngaged` is true while a boost or a fade changes samples, including the slice a fade to neutral ends in. `VibeLoudnessCompensationBassBoostDB` is the last published boost at 50 Hz, as the filters play it, and 0 at no attenuation. `VibeLoudnessCompensationAttenuationDB` is the last attenuation published, as held.

**TRAP: Clang drops a memset(0) after calloc, and turns malloc and memset into calloc.** Every allocation the render writes takes a volatile write per page on the publisher's thread, so the audio thread takes no page fault.

## Tests

`Tests/audio/LoudnessCompensation/VibeLoudnessCompensationTests.m` holds the boost to its own copy of ISO 226:2003's table: the stage's measured response is within 1.5 dB of it from 20 Hz to 16 kHz at 10, 20, 30, 40, and 60 dB down, at 44.1 and 48 kHz. It also covers the cap at every attenuation, no attenuation as a bit-perfect pass-through, the bass boost's report, a volume ramp with no click, a fade back to a pass-through, and every channel count. `audio/Player`'s tests drive the stage through the master bus.
