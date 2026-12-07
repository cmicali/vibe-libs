# audio/Dither

Dither: it rounds float samples to an output's integer depth with a tiny random noise, so quiet details stay smooth instead of gritty. It is one realtime stage with a plain C API, `VibeDither.h`. It depends on `core/Common` for the realtime macros. It reads no app's settings, strings, or types.

## The method

**TPDF dither, flat, with no noise shaping.** Each sample gets the difference of two uniform draws, a triangular noise in (−1, 1) LSB, and is then rounded to the nearest step of the depth and held to its range: −1 to 1 − 1 LSB. The noise is flat across the spectrum, so it never adds a hiss that a shaped curve could. Its error has a mean and a variance that don't depend on the signal, so a quiet sine's distortion turns into a steady, signal-free noise floor.

**Only 16 and 24 bits are dithered.** `VibeDitherSupportsBits` says which. Any other depth, 0 included, passes through. So does a float output, whose host sets 0, since there is no step to round to. The output is still float, on the depth's grid, so a device that converts it to that depth converts it exactly.

**The noise is xorshift64\***, seeded once per stage through splitmix64, so any seed, 0 included, starts it. It takes no lock and allocates nothing. Each uniform is a draw's top 53 bits. The math runs in double, since past 2²² a float can't hold a sample's fraction of an LSB at 24 bits. `VibeDitherNoise` is the render's own draw, public so a test can hold it to its shape.

## The host

**A host creates a stage, sets its depth from any thread, and renders slices through it in place on the audio thread.** The render reads the depth once a slice. A host frees a stage only with no render inside it. `audio/Player` is the one host today, and its AGENTS.md says where it runs the stage and how it finds the depth.

**The host marks the frames it changed.** The player runs dither after the fader and linked peak protection. A fader below unity still requests dither under bit-perfect output. A settled mute stays silent and reports zero applied bits. It can mark an entire slice or supply a byte per frame for a splice or a partial fill. A frame left unmarked passes through exactly. When rounding, a nonfinite input produces zero on that channel.

**It reports what it did.** `VibeDitherAppliedBits` is the depth the last slice was rounded to, or 0 when it passed through. `VibeDitherRenders` counts the slices it rounded.

## Tests

`Tests/audio/Dither/VibeDitherTests.m` covers the draw's triangular shape and range, a pass-through without a change and at every other depth, the rounding to each depth's grid with at most one LSB of noise on a sample already on it, an error whose mean and variance don't follow a quiet sine and that doesn't correlate with it, the hold at full scale and a NaN, the same output from the same seed, and the reports. `audio/Player`'s tests drive the stage through the master bus.
