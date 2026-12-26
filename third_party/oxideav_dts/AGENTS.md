# third_party/oxideav_dts

A C port of the DTS Core decode in [OxideAV](https://github.com/OxideAV/oxideav-dts/tree/1a994eab7fa7f9b9f366c6ccc1d2ef702ddff305), under its MIT license. Its template is `VibeLibsOxideavDts`. It depends on nothing. It builds with the system C compiler.

- `VibeDTS.c` reads packed words directly. It uses fixed buffers for a single packet and the synthesis history. A file supplies neither an allocation size nor a loop bound beyond the limits in the Core header. Check the bounds before indexing a table or writing any samples. A packet that fails decoding must never reach the caller.
- `VibeDTSTables.h` holds the codebooks, scales, and filters. Regenerate it with `python3 scripts/dts/tables.py /path/to/oxideav-dts`. The script reads the pinned revision from Git. No source checkout or generator runs during a build.
- The port emits floating-point PCM in WAV speaker order, keeps the full dynamic range, and supports fixed-size normal Core frames through 5.1. It can skip a fixed-size DTS-HD extension after each packet. It does not apply extensions, dynamic range metadata, or CRC correction. The predictor and the reconstructed samples both saturate at 24 bits. Without both limits, a loud low frequency can distort several packets.
- The caller owns the byte source and keeps it alive until close. `audio/Decode` provides the file reads and handles the WAV container. Its tests compare raw and packed streams.
