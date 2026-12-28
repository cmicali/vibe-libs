# SACD, DSDIFF, and DoP

How the toolbox plays a Super Audio CD image (`.iso`) and a DSDIFF file (`.dff`), and how it sends DSD to a DAC unchanged. The filters that turn DSD into PCM are in [dsd-to-pcm.md](dsd-to-pcm.md).

## What plays

- **DSDIFF**: plain DSD and DST, mono to 5.1, at the rates a DSF takes. Its markers, comments, and ID3 chunk are not read.
- **An SACD image**: sectors of 2048 bytes, or of 2054 or 2064 with their headers. Its stereo area plays, or its multichannel area when it has no stereo. Every other `.iso` is refused by the handle and left out of a folder scan.
- **Not a disc in a drive.** A computer's drive does not read the SACD layer.

## The parts

| File | What it holds |
| --- | --- |
| `audio/AudioTypes/VibeSACD.{h,c}` | The image's tables of contents and its audio sectors, a frame at a time. It is there because `audio/Decode` and `media/Playlists` both read it. |
| `audio/Decode/VibeDSDIFF.{h,c}` | The DSDIFF chunks, and its DST frames. |
| `audio/Decode/VibeDST.{h,c}` | The DST decoder. |
| `audio/AudioTypes/VibeDoP.h` | The DoP sample, its check, and the repair of a render's markers. |
| `media/Playlists/VibePlaylistFile+SACD.m` | An image's tracks as rows. |

Every parser reads its file as hostile.

## Choices

- **An image is one long file, and its tracks are windows of it**, as a CUE sheet's are. SACD time counts 75 frames a second, as a CUE sheet does, so a track's window is exact and tracks play without a gap.
- **A damaged DST frame plays as silence.** ISO's decoder writes a tone above hearing in its place, and fills a short plain frame with zeros. A frame cut short counts as damaged: decoded on past its end, it is noise that can reach full scale. A frame that falls silent can end hundreds of bits early, and that one is whole (`VibeDST.c`).
- **DST decodes on one core**, at about 14 times real time for stereo and 4.5 for 5.1 on an M1 Max. Its efficiency cores decode 5.1 at 1.8 times real time. Frames do not depend on each other, so a scan could decode several at once.

## DoP

`AudioPlayer.dopOutput` sends a stereo DSD file to a bit-perfect device as DoP: 16 DSD bits and a marker byte in each 24-bit sample, at a sixteenth of the DSD rate. It is off by default. A device does not say whether it takes DoP, and one that does not plays faint noise.

- `AudioFileHandle.deliversDoP` makes the reads deliver DoP. The player sets it before it counts a frame of the file.
- **TRAP: a handle a decoder may have read never changes to or from DoP.** A read in flight cannot be stopped, and the change moves the handle's cursor and formats under it. So a switch opens the playing track again at its position, and a parked handle that was queued is opened again.
- **The device's own format decides.** A device can offer a format and then not take it. After each prepare the player reads the physical format back. The file plays as PCM unless that format has the DoP rate and carries 24 bits (`VibePhysicalFormatCarriesDoP`). It plays as PCM too when the prepare failed and the prepared device is still the last one. A change of device or of the device's format checks it again (`recheckDoPOnQueue`). **TRAP: nothing prepares the output between that check and the start**, since a second prepare could settle on another format.
- The master bus then skips every stage after the mix. `VibeDoPRestamp` keeps the markers in turn and replaces any frame that a gain or a gap touched with DSD silence.
- Every fade is a cut. The player's volume, the file gain, and the meter do nothing. The bit-perfect report gives the player's volume as 1.
- DoP and PCM never splice, and the output stops between them.
- A device volume below 1, or another app's sound on the device, breaks the stream. Exclusive output keeps other apps out.

## How it was checked

The tests write their own files, with a DST encoder in `Tests/Support/DSTFixtures.h`. A DFF, its DST form, and an image decode to the samples of the DSF with the same DSD. A capture from a loopback device matched a DFF and a three-track image bit for bit.

TRAP: ffmpeg 8.0 decodes a DST frame that is stored plain wrongly: it reads every fourth byte. So its output differs on those frames, and the difference is not a bug here.

Three sources from other authors check the parsers and the DST decoder:

- **The [sacd-spec](https://github.com/dsd-toolbox/sacd-spec) corpus**, 136 synthetic images with the hash of each track's DSD. 30 of its 33 valid images match on every track. Between them they cover segments and shared tables. The other three lack their last frame, and there a track ends 1/75 s early. None of the malformed ones crashes or hangs.
- **FFmpeg's `sacd/2ch-dsd_5ch-dst.iso`.** Its last sector stamps its padding 255:255:255, which must not count as a frame.
- **FFmpeg's `dst/dst-64fs44-2ch.dff`**, from another encoder. Its DSD, converted by ffmpeg, matches FFmpeg's reference to one 16-bit step.

Three images of commercial discs also open and decode. The stereo area of one is DST, and all 239,758 of its frames are taken as whole.

**No DAC has been tested.**
