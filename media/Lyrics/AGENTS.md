# media/Lyrics

Lyrics read into lines, word times, and tags, and the rules of when each line and word lights. It takes LRC, YRC, QRC, KRC, LYS, LYL, SRT, WebVTT, TTML, and plain text. It depends on `core/Common` alone, for the text decoding. Nothing here logs, reads a file, or reads an app's settings, strings, or types.

| File | Owns |
| --- | --- |
| `VibeLyrics.{h,m}` | the model: the lyrics, their lines, and each line's word times. Plain values, made once and never changed, so they cross threads freely. The header states each method's contract |
| `VibeLyricsReader.{h,m}` | the entry point and its limits, the choice of format, and the formats read line by line: LRC, YRC, QRC, KRC, LYS, LYL, and plain text |
| `VibeLyricsCues.{h,m}` | SRT and WebVTT |
| `VibeLyricsTTML.{h,m}` | TTML |
| `VibeLyricsBuilder.{h,m}` | what each format hands its lines to: it trims, anchors word times, applies the limits, marks gaps, and sorts |
| `VibeLyricsScan.h` | reading digits, fractions, and clock times from UTF-16 |
| `VibeLyricsEncoding.{h,m}` | bytes into text |
| `VibeLyricsTimingRules.h` | the timing rules as plain C over arrays of seconds: the lit line, a line's end, a word's end, and when a line lights whole |

## Reading one

**The reader turns bytes into lyrics, or nil.** An app reads the file itself, through its own guarded reads, and hands over the bytes. The same call takes the text of a tag (`media/Tags`' `VibeTagLyrics.h`). The bytes alone choose the format, never the file's name, since a YRC file may be named `.lrc`.

**LRC is read as real files hold it.** It takes times as `[mm:ss.xx]`, `[mm:ss.xxx]`, `[mm:ss]`, and `[mm:ss:xx]`, with minutes of up to nine digits and a fraction read to the millisecond; several times before one line; lines out of order; `<mm:ss.xx>` word times, with the last time after the last word as its closing time; a time with no text, which marks a gap; `[offset:]`; and the `ti`, `ar`, `al`, and `length` tags. An ID tag's key is 1 to 10 ASCII letters, digits, or `#`, so a line such as `[Verse 1: Name]` stays text. A file with no line times keeps its text lines as plain lyrics. In a synced file, a line with no time is dropped.

**YRC, QRC, and KRC lines open with `[start,duration]`**, in milliseconds. A `[start,duration]` counts only when a word time follows it. Each makes the same model as an LRC line with word times. The last word's end is the closing time. A word that ends before the next starts leaves a pause, kept as a word with no text, as LRC writes one. In such a file, a line whose word times are missing or damaged keeps its own time. The formats are described in [Lyricify's guide](https://docs.lyricify.app/en/lyrics/guide/).

| Format | A word | What else it holds |
| --- | --- | --- |
| YRC | `(start,duration,0)word`, from the song's start | JSON credit lines, `{"t":0,"c":[…]}`, which are dropped |
| QRC | `word(start,duration)`, from the song's start | an XML wrapper with the text in `LyricContent`, often not valid XML, so it is read by hand |
| KRC | `<start,duration,0>word`, from the line's start | a file starts with `krc1`, and the rest is zlib data under a fixed XOR key. The unpacked text has the file's size limit |

**Lyricify's own two formats are in the same guide.** LYS, its syllable format, is `[property]word(start,duration)`. The property is one digit, for the singer's side and background vocals. Lines marked as background, 6 to 8, are dropped, as TTML's are. LYL, its line format, opens with `[type:LyricifyLines]`, and each line is `[start,end]text`. Without that tag, `[start,end]` is text.

**A control character, or a line break inside a line, is kept as a space.** U+2028 is one such break. The space holds each word's place in the text.

**An encrypted QRC file, as QQ Music's cache holds, reads as nil.** Its cipher is a changed Triple DES, and is not read here.

**Data is never shown as words.** Plain lines that open as XML, HTML, JSON, or RTF, hold control characters, or are one long run of hex digits read as nil.

**An SRT or WebVTT cue is one line**, its own line breaks read as spaces. Tags such as `<i>` and `{\an8}` are dropped. A WebVTT cue's inline times are its word times, and the cue's end closes the last word.

**TTML is read as Apple Music and AMLL write it.** Each `p` is a line, and each `span` with a time is a word. Times are absolute. Background vocals, translations, romanizations, and ruby text are left out. `NSXMLParser` reads it with external entities off. A cut or damaged file keeps the lines before the damage, and an `&` written as itself is taken as text. Tick and frame times are not read.

**A format that gives a line's end can leave a gap.** When nothing is sung for 5 seconds or more, the builder adds a line with no text at the last end, as LRC writes one. In a shorter gap, the line stays lit until the next.

**`lyricsFromData:format:` names the format met**, for an app's diagnostics, and `VibeLyrics.timing` says whether any line lights word by word. An app with several texts of one song compares their timing.

**The first time written on a line anchors its word times.** Each word time and the closing time are kept as offsets from it. Each repeat of the line adds those offsets to its own start, then the lines are sorted. So `[00:10][00:30]<00:10.00>Come <00:10.50>home<00:11.00>` starts "home" at 10.5 and 30.5 seconds. The file's offset moves the whole timeline once, and a positive one shows the lyrics sooner. A line's time is the one a view seeks to.

**Repeats share their text and their `VibeLyricsWords`.** Each repeat is a `VibeLyricsLine` of its own, with its start.

**The limits are checked before repeats are made.** A file over 1 MiB, a line of text over 4,096 UTF-16 units, over 10,000 lines, or over 100,000 word times reads as nil. Every repeat counts toward the line and word totals. Word times count as written, closing times included. The limits are the header's `VibeLyricsMax…` constants.

## Text decoding

**The first reading that fits is the text**, in this order:

1. UTF-32 with its mark, then ISO-2022-JP by its escape. TRAP: ISO-2022-JP is all ASCII bytes, so it would read as UTF-8.
2. `core/Common`'s Unicode checks, which the playlist readers share: UTF-8, and UTF-16 with or without its mark.
3. UTF-8 with a few damaged bytes, each run shown as U+FFFD. Well formed characters must be over four times the damage.
4. The encoding an XML declaration names.
5. A guess over the whole file. Foundation picks, with lossy conversion off, and its pick is kept only when the text encodes back to the same bytes. It misreads KOI8-R and DOS Cyrillic, and often Hebrew, so those are found by how common their letters are.
6. `core/Common`'s Windows-1252 and Latin-1 fallbacks.

**A guess can be wrong on a short file.** Several encodings can fit the same few bytes. A whole song has enough letters, and the tests hold one in each encoding.

## When a line and a word light

`VibeLyrics` answers what a view asks, in song seconds. It takes the player's duration, 0 or less when unknown. The rules are `VibeLyricsTimingRules.h`'s.

- **The lit line** is the last one that starts at or before the time.
- **A line ends** at the next strictly later line's start, a gap's included. The last line ends at the duration, when that comes after its start. Otherwise its end is unknown.
- **A word ends when the next starts.** The last word ends at its closing time, else at the line's end, else at its own start, so it lights at once. No word ends after the line's end, even when the closing time is later.
- **A line lights whole** when it has no word times, or when a word's start goes backwards, falls before the line's start or at or after its end, or comes after the closing time. Each repeat is checked on its own, since its end differs.

## Tests

`Tests/media/Lyrics/` holds the reader's tests, a test for each timing rule, the encodings, and a seeded mutation suite. `VibeLyricsFuzzTests` draws from `Tests/Support/VibeFuzzRandom.h`, and `VIBE_FUZZ_SEED` re-runs one base seed. Each limit is tested at its value and one over it.

`Tests/Fuzz/` also fuzzes the reader by coverage, under sanitizers, through its `lrc` target ([Tests/Fuzz/AGENTS.md](../../Tests/Fuzz/AGENTS.md)).
