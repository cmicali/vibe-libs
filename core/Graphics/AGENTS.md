# core/Graphics

Images, colors, and type for an app on either platform. It depends on nothing. It holds the platform aliases, the bounded image decode, the hex and blend colors, the dominant color, the OKLCH clamp, the dark-mode helpers, the blur, the typography table, the custom symbols, and the Dock tile.

## Shared

`PlatformTypes.h` defines `VibeImage` and `VibeColor`. They are `NSImage` and `NSColor` on macOS, and `UIImage` and `UIColor` on iOS. A model header can then carry an image without importing AppKit or UIKit. **Do not add aliases for their own sake.**

`PlatformImage.h` and `PlatformColor.h` hold free functions over a foreign class. The class differs per platform, so there is no single class to hang a category on. `Symbols.h`'s loader is a free function too. Everything else here is a category, except `Fonts`, which is a class.

- `VibeDecodedImageWithData` is the bounded ImageIO decode. It never materializes the full-size bitmap. It takes 10 to 100 ms, so keep it off the main thread.
- **TRAP: art longer than `kVibeLargestArtDimension`, 16,384 px, is refused undecoded.** ImageIO's HEIC decode takes time in step with the width, whatever size is asked for. A 758-byte HEIC claiming 327,696 px took 5 s a decode. Tests/Fuzz's `art` found it.
- `VibeDominantColorOfImage` computes a weighted hue histogram from 32×32 pixels. Drawing the source into that bitmap can take longer than counting the colors. Both platforms use the same Core Graphics bitmap layout. `NSImage (Util)`'s `dominantColor` and `UIImage (VibeDominantColor)` forward to it.
- `PlatformColor.h` carries the `#RRGGBB[AA]` form of a stored color and the linear blend. An opaque color stays six digits. It has `extern "C"` guards, because C++ files include it.
- `VibeCreateBlurredBackdrop` bakes a blurred, darkened copy of art for a static backdrop. It downsamples to a 64 px long side, makes three box passes, and lays black over it at 0.45 alpha. The blur at a few dozen pixels is the whole cost. Both platforms' `VibeBlur` categories wrap it, so the iPhone card and a Mac view draw the same pixels. Its tests hold a copy of the routine as the iOS category had it, and compare every byte.
- `PlatformImagePrivate.h` is what the `VibeBlur` categories share, and only they import it. `VibePrepareImageResult` runs a piece of work on an image once, on a worker queue shared by both platforms, and hands the result to every caller on main. It memoizes the result on the image under a key, and a later call can raise its priority. `VibeImageResultPrepared` says whether the result is in. `VibeCreateBlurredBackdropOfImage` takes the image's CGImage through the same switch the dominant color uses.
- The three art sizes in `PlatformImage.h` are Vibe's: the list-row thumbnail, the display cap, and the archived display rendition.
- **`Symbols.xcassets` holds the custom symbols, and an app's target lists it as a source of its own**, as `vibe-libs/core/Graphics/Symbols.xcassets`. The template leaves it out, since every library target that took it would write its own `Assets.car` to the same products folder. An app that skips it gets nil for each "vibe." name. Its one symbol, `vibe.waveform` (`kVibeWaveformSymbolName`), is the nine bars of the app icon's waveform, from Vibe's `Assets/waveform.svg`. The first five bars are the primary layer, and the last four the secondary, so hierarchical rendering dims them as the icon does. Monochrome draws them all in one color. Its source is a symbol template with only Regular-M, so every weight draws Regular. Edit it in the SF Symbols app, or by hand, and check it with `xcrun actool`, since a bad template fails only the app's build.
- **`VibeSymbolImageNamed` is the one way to load a symbol by name.** A name starting "vibe." comes from the app's asset catalogs, and any other name is Apple's. `NSImage (Util)`'s `symbolNamed:...` and `availableSymbolName:fallback:` read through it, so a theme may name `vibe.waveform` wherever it names a symbol. A test bundle that runs with no app is not the main bundle, so the loader also looks in the bundle its code is linked into. That test bundle's target lists the catalog too.
- **`VibePlaceholderSymbolName` is the symbol drawn where a song has no art or a folder has no music.** The song's and the file's tiles in `ui/Rows` read it, and so does the empty folder in `ui/FilesBrowser`. An app names it once for all three, with `VibeSetPlaceholderSymbolName`. A file's tile shows Apple's `waveform` unless an app names one. The header has the rules for setting it.

## Mac/

- **`NSView+DarkMode`** holds `NSAppearance (DarkMode)`, the Aqua and DarkAqua `bestMatch` fold. `NSView`'s `isDark` is written in terms of it. A caller holding an appearance, not a view, asks the appearance. `iOS/UIView+DarkMode` is its mirror, so shared call sites read the same.
- **`NSColor+OKLCH`** clamps a color's lightness and chroma in OKLCH, because HSB brightness is blind to hue. Out of gamut, chroma gives way, never hue or lightness.
- **`NSImage+Util`**: `symbolNamed:pointSize:weight:palette:accessibilityDescription:` is the one way to build an SF Symbol with palette colors. The palette is applied over the sized configuration, since a symbol image holds only one. `availableSymbolName:fallback:` answers the factory symbol for a name this macOS lacks. `imageWithSize:drawnBy:` draws into a fresh sRGB bitmap. It also resizes, crops to a square, and forwards `dominantColor`.
- **`NSImage+Blur`**'s `vibeBlurredBackdrop` is the Mac mirror of the iOS backdrop, memoized on the image. `vibePrepareBackdrop:completion:` bakes it on the shared worker queue and calls back on main. It has no color method, since `dominantColor` is in `NSImage (Util)`.
- **`Fonts`** is the typography table. Text is Helvetica Neue, and `fontForNumbers:` has monospaced digits, so changing values do not jitter. Its slots are a face-and-size table keyed by an integer the app chooses. `Fonts` reads no setting. The app pushes each slot before its first read. An empty or uninstalled face falls back to the built-in font, so a slot never returns nil. A named numeric face gains monospaced digits. Vibe's five slots and its theme push stay in Vibe.
- **`NSDockTile+Util`** is the Dock tile and the app icon behind it. The category is main thread only.
  - `VibeMacStyleIconFromImage` composes a picture onto the system's icon grid: aspect-fit into the content square, 824 of 1,024 points, clipped to the 185-point corner radius, with a rim light along the edge. The Dock draws a tile's content view edge to edge, so a picture with less margin reads larger than its neighbors. It draws into a bitmap at once, so it runs off main, on an image no other thread draws. A picture that is not square fits whole, so an app that wants it filled crops it first (`squareCroppedImage`).
  - `setDockIcon:shaped:` composes artwork onto the grid off main, and a later call or a reset wins over a slower composition. Unshaped, it installs the picture as it is, at once. An app that composes its own picture passes NO.
  - `setAppIcon:shaped:` composes a custom icon synchronously and assigns `NSApp.applicationIconImage`, which the Dock, the app switcher, and the About surfaces read. nil restores the bundle's icon.
  - `resetToAppIcon` puts the application's icon back in the tile. It reads the icon live, so a custom icon shows through.
  - **TRAP: clearing the tile's content view and installing it again leaks a Dock context.** Swap images in one view. Assigning `applicationIconImage` installs AppKit's image view. Put the artwork view back before showing art. The default scaling never enlarges a small icon.
  - **TRAP: assigning nil to `applicationIconImage` after a custom icon clears the view and leaks 256 KB per reset.** This happens even without artwork. Copy the bundle icon before the first change and assign the copy on reset. AppKit changes the original image in place. During launch, `applicationIconImage` can still be nil. Fall back to `NSImageNameApplicationIcon`.

## iOS/

- **`UIView+DarkMode`** is the mirror of `NSView+DarkMode`.
- **`UIImage+Blur`**'s `vibeBlurredBackdrop` wraps `VibeCreateBlurredBackdrop` for a static backdrop. The first draw can decode the source, so the card prepares it on a worker. The result is memoized on the image. Its color and backdrop preparation go through `VibePrepareImageResult`.
- **`UIImage+DominantColor`**'s `vibeDominantColor` memoizes the dominant color on the image, nil included. A pager that reconfigures a page on reuse then never rasterizes during a swipe.

## Tests

`Tests/core/Graphics/` holds the bounded decode's tests, and its `Mac/` folder the hex color, image, blur, symbol, and icon grid tests. The app icon test checks that a reset restores the original picture and leaves a view on the tile. Check the Dock's memory use in a running app with `vmmap -noCoalesce`. The iOS target builds the shared files and the iOS half. Vibe's tests of its artwork, themes, and waveform colors stay in Vibe, since they go through Vibe's classes. The minimal consumer round-trips a color with alpha through its hex form.

`Tests/Fuzz/` also fuzzes this piece by coverage, under sanitizers, through its `art` target ([Tests/Fuzz/AGENTS.md](../../Tests/Fuzz/AGENTS.md)).
