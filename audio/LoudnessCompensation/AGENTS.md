# audio/LoudnessCompensation

Loudness compensation: at a lower listening level, ears hear less bass and treble, so this stage adds them back as the level goes down, by the ISO 226:2023 equal-loudness contours. It is one realtime stage with a plain C API, `VibeLoudnessCompensation.h`. It depends on `core/Common` for the realtime macros, `audio/DSP` for the fade math, and `audio/Listening` for its biquads, `VibeListeningBiquad.h`, which it uses as they are. It reads no app's settings, strings, or types.

## The boost

**Full volume is taken as 83 phon.** The host passes the combined cut and the part supplied by its cube-law fader, S = −60 × log10(volume). The device contributes its cut from the reported maximum, or zero when unavailable.

**Reserve fixed headroom before the filters.** P is the capped curve’s fitted peak in dB from 20 Hz to the lower of 16 kHz and Nyquist, after scaling by strength. The program applies H = max(0, P − S) dB of input attenuation. An app-only cut needs none. With the Mac turned down, Reference plays up to 12 dB quieter than Off. A comparison against Off is therefore not level-matched. The first few volume-key steps from the top sound about twice as large. A 3 dB device cut gives a 6.0 dB listening cut. A 6 dB device cut gives 11.9 dB. No Cap matches Reference at 1 kHz. Its extra bass can trigger the limiter.

**The listening cut includes H.** Start at zero headroom and fit at the combined cut plus H. Stop when H moves less than 0.1 dB or after four fits. At shallow cuts the first two fits estimate the slope to predict the third. The 20-phon floor needs no further fit once the controls reach it. The temporary No Cap comparison uses the same H as Reference at the same strength. Fit its uncapped filters at the combined cut plus H. Never feed the uncapped peak back into the solver. It would keep asking for more bass.

**The boost is ISO 226:2023's difference, matched at 1 kHz.** At each of the standard's 29 frequencies, from 20 Hz to 12.5 kHz, it is the contour at the level heard less the contour at 83 phon, each taken relative to its level at 1 kHz. The contours come from the standard's equation 1 and its Table 1. Between the frequencies it is interpolated on a log scale. The raw target holds the endpoints outside the table. No Cap rolls off the bass after the fit. `VibeLoudnessCompensationISOBoostDB` gives it.

**The target gain is capped** at +12 dB or the attenuation, whichever is smaller. The uncapped option removes only the +12 dB limit for listening comparisons. Strength scales the correction and its cap in dB. Cuts follow the contour. At a 63 dB cut the curve stops at 20 phon because the formula below that level is only informative. The reported cut includes both controls and headroom beyond that point. At 5 kHz and above we extend the formula past its 80-phon upper limit to keep the 83-phon reference.

## The fit

**Fifteen biquads shape the contour.** Two low shelves sit at 90.3 and 278.2 Hz and a high shelf at 10,142.2 Hz. Twelve peaks sit at 95, 185, 580, 1,600, 2,080, 2,500, 2,737, 3,300, 4,800, 7,050, 9,600, and 12,500 Hz. Each section has unity magnitude at 1 kHz. The high shelf moves below Nyquist at lower rates, and peaks outside the usable band stay neutral.

**No Cap** moves the 90.3 Hz shelf to 25 Hz and the 95 Hz peak to 20 Hz. Four low shelves with Butterworth pole pairs at 17.5 Hz cancel the fitted DC gain. They return the response to unity below the audible band and cost less than 0.5 dB at 20 Hz. The capped settings keep their existing bass response.

**Gauss-Newton fits** the gains at the ISO frequencies and on a logarithmic grid up to 16 kHz or Nyquist. The grid includes DC and Nyquist. Each round gives more weight to the largest errors. Regularization keeps neighbouring bands from trading large, opposing gains. When the response approaches the cap, the fitter lowers the target ceiling and continues from the last gains. It multiplies the individual bands’ powers and takes the logarithm once per point and solves only one triangle of the symmetric normal matrix.

**Accuracy and cost.** The rendered impulse stays within 1.5 dB of the independent ISO calculation between 20 Hz and 16 kHz or Nyquist. The sweep covers 8, 11.025, 16, 22.05, 24, 32, 44.1, 48, 96, 192, and 384 kHz. At 44.1, 96, and 192 kHz a single-fit 0.25–83 dB sweep took about 1–2 ms at the median and 2–3 ms at p95 on Apple silicon with `-O3`. This repo's pull request #246 records the wall-time maxima and machine load. The tests measure a low-level impulse so that peak protection stays idle. `VibeLoudnessCompensationResponseDB` gives the settled small-signal response.

## The stage

**A host creates a stage at its output's rate and channels**, publishes an attenuation from one thread at a time, and renders slices through it in place on the audio thread. A change of rate or channels needs a new stage. A host frees a stage only with no render inside it. `audio/Player` is the one host today, and its AGENTS.md says where it runs the stage.

**At no attenuation** the stage passes through exactly once both the fade and any peak reduction have ended. Attenuation below 0.001 dB builds a neutral program.

**An attenuation becomes a fixed gain and a filter bank** on the publisher's thread. The render takes the newest published pointer. The publisher frees a superseded bank that the render never took.

**When the device supplies part of the cut**, the player publishes its fader target with the filters. The render keeps the old target until it takes the new program at a slice boundary. If the app fader and H both change, weight the banks by their shares of the fader ramp. The combined gain then moves linearly over one slice in either direction.

**The render crossfades other volume changes over 10 ms**, linearly, frame by frame, with `audio/DSP`'s `VibeFadeGainAtFrame`. It runs both programs over the fade, the old one on a copy of the input with its own filter state. Only compatible shapes carry filter state across the fade. Scale those delay values by the change in input gain. Switching between active capped and uncapped curves starts the new bank at rest and fades over 600 ms so the low bands can settle. A dry bank has no state to pass on. A program that arrives during a fade waits until it ends, so a volume drag plays the newest one each time. When a fade ends, the render pushes the old program onto a lock-free retired list, and the next publish frees it.

**The biquads are transposed direct form II**, with the state in double, per channel and band. A state under 1e-25 is flushed to zero after each chunk. The render works in chunks of at most 512 frames, its scratch's length.

**Peak protection follows the host’s fader.** The master bus calls `VibeLoudnessCompensationProtectOutput` between the volume ramp and dither. It links the channels. It takes gain off immediately, holds for 50 ms, and returns to unity over at most 100 ms. It catches residual overshoots and a rapid return to unity. Loud bass that fits after the fader leaves the midrange alone. The meter reads the filters before the fader. Nonfinite input is silenced on the affected channel before the filters see it.

**The stage reports the published attenuation** and the settled 50 Hz boost separately from the last rendered boost. During a fade the rendered report blends the filters' complex responses at 50 Hz in proportion to their midrange levels. The player shows the published curve when paused. The bass figure describes the filter relative to 1 kHz. The linked protector changes both frequencies by the same gain. It reports processing to dither even while the filters are dry.

**TRAP: Clang drops a memset(0) after calloc, and turns malloc and memset into calloc.** Every allocation the render writes takes a volatile write per page on the publisher's thread, so the audio thread takes no page fault.

## Tests

The tests measure the rendered filter bank against an independent copy of the ISO table. They cover unity at 1 kHz, the cap, rates from 8 to 384 kHz, deep attenuation, neutral output, ramps, and all channel counts. They also cover six measured response frequencies, the worst CPU time over 332 consecutive fits, and linked peak reduction through release. A render runs concurrently with 900 publications under both sanitizers. The player tests cover peak protection and recovery from a nonfinite sample through the whole chain.
