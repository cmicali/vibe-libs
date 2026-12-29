# vibe-libs

vibe-libs is a collection of audio libraries and UI controls for macOS and iOS. You can use the entire playback engine or just the parts you need, like the waveform renderer, tag reader, or equalizer.

## Apps using vibe-libs

- [Vibe](https://vibeplayer.app/) is a lightweight player for Mac, iPhone, and iPad. Open a file or folder to start listening.
- [Recordset](https://recordset.app/) is a music library app built on the same audio engine. It adds smart playlists and iCloud sync.

## What's included

### Playback and audio processing

| Directory | Description |
| --- | --- |
| [audio/Player](audio/Player/) | Plays tracks gaplessly, crossfades between tracks, and supports bit-perfect output. Handles changes to the audio device or route. |
| [audio/Decode](audio/Decode/) | Opens audio files and provides a common interface to the decoders. |
| [audio/AudioTypes](audio/AudioTypes/) | Defines playable tracks, CUE track boundaries, musical keys and colors, and supported file formats. |
| [audio/OutputDevices](audio/OutputDevices/) | Manages audio output devices on macOS and the audio session on iOS. |
| [audio/DSP](audio/DSP/) | Changes playback speed, applies fades, and converts sample rates. |
| [audio/Analysis](audio/Analysis/) | Detects tempo and musical key. |
| [audio/FX](audio/FX/) | Applies DJ effects during playback. |
| [audio/Meter](audio/Meter/) | Measures audio levels by frequency band. |
| [audio/Listening](audio/Listening/) | Provides EQ, preamp gain, headphone crossfeed, and channel controls. Calculates the frequency response for each setting. |
| [audio/EQPresets](audio/EQPresets/) | Includes built-in presets, a headphone search, and support for Equalizer APO parametric EQ files. |
| [audio/LoudnessEqualizer](audio/LoudnessEqualizer/) | Adjusts gain gradually to even out quiet and loud passages. A limiter keeps peaks in check. |
| [audio/LoudnessCompensation](audio/LoudnessCompensation/) | Boosts bass and treble at low listening volumes using the ISO 226:2003 equal-loudness contours. |
| [audio/Dither](audio/Dither/) | Applies TPDF dither for 16-bit and 24-bit output. |

### Music files and playlists

| Directory | Description |
| --- | --- |
| [media/FolderScan](media/FolderScan/) | Walks a directory tree to find files. |
| [media/Tags](media/Tags/) | Reads tags and embedded artwork through TagLib. |
| [media/Metadata](media/Metadata/) | Scans and caches track metadata, finds album art in files and folders, and generates thumbnails. |
| [media/PlayQueue](media/PlayQueue/) | Manages playback order, shuffle, and repeat. |
| [media/Playlists](media/Playlists/) | Reads CUE sheets and M3U playlists and writes M3U playlists. |
| [media/Lyrics](media/Lyrics/) | Parses LRC, YRC, QRC, KRC, LYS, LYL, SRT, WebVTT, TTML, and plain text lyrics, and determines which line or word to highlight during playback. |

### Waveforms

| Directory | Description |
| --- | --- |
| [waveform/Waveform](waveform/Waveform/) | Summarizes audio samples, renders waveform images, and saves and loads waveform data. |
| [waveform/WaveformLoading](waveform/WaveformLoading/) | Loads and caches waveforms and notifies observers as data becomes available. |
| [waveform/WaveformStyles](waveform/WaveformStyles/) | Defines colors and drawing styles and animates transitions between them. |
| [waveform/WaveformView](waveform/WaveformView/) | Displays a waveform on macOS and lets users scrub through a track on iOS. |

### File access and caching

| Directory | Description |
| --- | --- |
| [files/FileLoading](files/FileLoading/) | Reads files from local storage, iCloud, and network shares. Playback can start while a file downloads. |
| [files/SandboxAccess](files/SandboxAccess/) | Prompts users for folder access and saves security-scoped bookmarks. macOS only. |
| [files/DiskCache](files/DiskCache/) | Limits the size of a SQLite disk cache and removes obsolete caches. |
| [files/HTTP](files/HTTP/) | Requests specific byte ranges over HTTP. |
| [files/RemoteFiles](files/RemoteFiles/) | Represents a remote file as a local placeholder and fetches only the requested ranges. |
| [files/Dropbox](files/Dropbox/) | Signs in with PKCE, stores the refresh token in Keychain, and loads Dropbox files on demand. |
| [files/ShareLinks](files/ShareLinks/) | Resolves shared URLs, including iCloud Drive links, so the app can open the underlying files. |

### Local networking

| Directory | Description |
| --- | --- |
| [net/Pairing](net/Pairing/) | Pairs devices using a matching code or a shared account key. |
| [net/LocalServer](net/LocalServer/) | Serves byte ranges over HTTPS and exchanges WebSocket messages on the local network. |
| [net/LocalClient](net/LocalClient/) | Discovers nearby services and pins the server’s public key for requests, downloads, and WebSocket connections. |

### User interface

| Directory | Description |
| --- | --- |
| [ui/Controls](ui/Controls/) | Includes loading and EQ indicators on both platforms. Mac controls include buttons, sliders, switches, image views, links, and a pitch fader. |
| [ui/SettingsWindow](ui/SettingsWindow/) | Builds a Mac settings window with a sidebar, search, navigation history, and forms. |
| [ui/Shortcuts](ui/Shortcuts/) | Lets Mac users record and reassign keyboard shortcuts. |
| [ui/DropWells](ui/DropWells/) | Shows drop targets when users drag files over a Mac window. |
| [ui/EQEditor](ui/EQEditor/) | Lets Mac users adjust ten graphic EQ sliders or edit individual bands on a frequency curve. |
| [ui/Rows](ui/Rows/) | Provides track rows, file rows, and a mini player for iOS. |
| [ui/FilesBrowser](ui/FilesBrowser/) | Displays folders and other file sources on iOS. The app supplies the rows and available actions. |
| [ui/PlayerCard](ui/PlayerCard/) | Lets iOS users swipe between tracks, scrub through waveforms, control playback, apply effects, and choose an audio output. |
| [ui/TabShell](ui/TabShell/) | Combines the iOS tab bar, mini player, and expanded player. |

### System integration

| Directory | Description |
| --- | --- |
| [system/NowPlaying](system/NowPlaying/) | Publishes track information to Now Playing and handles remote playback commands. |
| [system/WidgetState](system/WidgetState/) | Defines the data an app shares with its Home Screen widget. Requires only Foundation. |
| [system/Widget](system/Widget/) | Publishes artwork and waveform previews to a Home Screen widget and requests updates on iOS. |
| [system/AppOpening](system/AppOpening/) | Reassembles files that macOS delivers in batches so the app opens them in order. |
| [system/Updates](system/Updates/) | Uses Sparkle to update Mac apps distributed outside the App Store. |

### Shared utilities and developer tools

| Directory | Description |
| --- | --- |
| [core/Common](core/Common/) | Provides logging, diagnostics, file and path utilities, cache keys, and task scheduling. |
| [core/Graphics](core/Graphics/) | Provides image, color, and typography helpers and manages the Mac Dock tile. |
| [dev/DebugChannel](dev/DebugChannel/) | Lets scripts inspect and control a running debug build. Includes a Mac command-line client. |
| [dev/DebugVerbs](dev/DebugVerbs/) | Implements shared debug commands and simulates user input on macOS. |
| [dev/iOSDriver](dev/iOSDriver/) | Simulates taps, drags, and pinches in the iOS Simulator. |
| [tools/strings](tools/strings/) | Extracts localizable strings and checks string catalogs using each app’s configuration. |

### Third-party libraries

| Directory | Description |
| --- | --- |
| [third_party/taglib](third_party/taglib/) | TagLib reads and writes audio metadata. |
| [third_party/dr_mp3](third_party/dr_mp3/) | Decodes MP3, MP2, and MP1. |
| [third_party/dr_flac](third_party/dr_flac/) | Decodes FLAC. |
| [third_party/dr_wav](third_party/dr_wav/) | Decodes WAV, W64, RF64, and AIFF. |
| [third_party/r8brain](third_party/r8brain/) | r8brain-free-src converts sample rates. |
| [third_party/ogg](third_party/ogg/) | Reads Ogg pages using libogg. |
| [third_party/vorbis](third_party/vorbis/) | Decodes Ogg Vorbis using libvorbis. |
| [third_party/wavpack](third_party/wavpack/) | Decodes WavPack using libwavpack. |
| [third_party/monkeys_audio](third_party/monkeys_audio/) | Decodes .ape files using the Monkey’s Audio SDK. |
| [third_party/Sparkle](third_party/Sparkle/) | Prebuilt update framework for macOS. |

## Using vibe-libs in your app

Add the repository as a Git submodule at the root of your XcodeGen project.

```sh
git submodule add https://github.com/cmicali/vibe-libs.git vibe-libs
```

Include [vibe-libs.yml](vibe-libs.yml) in your `project.yml` and add the templates you need to each target. Xcode compiles the source files directly into your app. Each template includes its dependencies.

For example, to read synchronized lyrics in a Mac app, merge these settings into your existing `project.yml`. Replace `MyApp` with your target name.

```yaml
include:
  - path: vibe-libs/vibe-libs.yml

settings:
  base:
    VIBE_LIBS_ROOT: "$(SRCROOT)/vibe-libs"

targets:
  MyApp:
    templates: [VibeLibsLyrics]
    templateAttributes:
      excludedPlatform: iOS
```

The `excludedPlatform` setting tells XcodeGen which source files to leave out. Use `iOS` for a Mac target and `Mac` for an iOS target. Regenerate your Xcode project after editing `project.yml`.

See the [development plan](docs/plan.md) for the dependency map and project history.

## License

vibe-libs is licensed under the [Apache License 2.0](LICENSE). The libraries in [third_party](third_party/) retain their original licenses. See [Third-party notices](THIRD-PARTY-NOTICES.md) for details.
