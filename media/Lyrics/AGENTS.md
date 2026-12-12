# media/Lyrics

LRC lyrics read into lines, word times, and tags, and the rules of when each line and word lights. It depends on `core/Common` alone, for the text decoding. Nothing here logs, reads a file, or reads an app's settings, strings, or types.

| File | Owns |
| --- | --- |
| `VibeLyrics.{h,m}` | the model: the lyrics, their lines, and each line's word times. Plain values, made once and never changed, so they cross threads freely. The header states each method's contract |
| `VibeLyricsReader.{h,m}` | the reader, its text decoding, and its limits |
| `VibeLyricsTimingRules.h` | the timing rules as plain C over arrays of seconds: the lit line, a line's end, a word's end, and when a line lights whole |

## Reading one

**The reader turns bytes into lyrics, or nil.** An app reads the file itself, through its own guarded reads, and hands over the bytes. The reader takes what real files hold: times as `[mm:ss.xx]`, `[mm:ss.xxx]`, `[mm:ss]`, and `[mm:ss:xx]`, with minutes of up to nine digits and a fraction read to the millisecond; several times before one line; lines out of order; `<mm:ss.xx>` word times, with the last time after the last word as its closing time; a time with no text, which marks a gap; `[offset:]`; and the `ti`, `ar`, `al`, and `length` tags. An ID tag's key is 1 to 10 ASCII letters, digits, or `#`, so a line such as `[Verse 1: Name]` stays text. A file with no line times keeps its text lines as plain lyrics. In a synced file, a line with no time is dropped.

**The first time written on a line anchors its word times.** Each word time and the closing time are kept as offsets from it. Each repeat of the line adds those offsets to its own start, then the lines are sorted. So `[00:10][00:30]<00:10.00>Come <00:10.50>home<00:11.00>` starts "home" at 10.5 and 30.5 seconds. The file's offset moves the whole timeline once, and a positive one shows the lyrics sooner. A line's time is the one a view seeks to.

**Repeats share their text and their `VibeLyricsWords`.** Each repeat is a `VibeLyricsLine` of its own, with its start.

**The limits are checked before repeats are made.** A file over 1 MiB, a line of text over 4,096 UTF-16 units, over 10,000 lines, or over 100,000 word times reads as nil. Every repeat counts toward the line and word totals. Word times count as written, closing times included. The limits are the header's `VibeLyricsMax…` constants.

## Text decoding

**The Unicode checks and the fallbacks are `core/Common`'s, which the playlist readers share.** Between them, only lyrics guess at an older encoding. Foundation picks among GB18030, Shift-JIS, Big5, EUC-KR, and Windows-1252 over the whole file, with lossy conversion off. The guess is kept only when the text encodes back to the same bytes. Several encodings can pass that test, and the guess is then Foundation's pick. With no pick, or one that fails the test, the Windows-1252 and Latin-1 fallbacks read the file.

## When a line and a word light

`VibeLyrics` answers what a view asks, in song seconds. It takes the player's duration, 0 or less when unknown. The rules are `VibeLyricsTimingRules.h`'s.

- **The lit line** is the last one that starts at or before the time.
- **A line ends** at the next strictly later line's start, a gap's included. The last line ends at the duration, when that comes after its start. Otherwise its end is unknown.
- **A word ends when the next starts.** The last word ends at its closing time, else at the line's end, else at its own start, so it lights at once. No word ends after the line's end, even when the closing time is later.
- **A line lights whole** when it has no word times, or when a word's start goes backwards, falls before the line's start or at or after its end, or comes after the closing time. Each repeat is checked on its own, since its end differs.

## Tests

`Tests/media/Lyrics/` holds the reader's tests, a test for each timing rule, the encodings, and a seeded mutation suite. `VibeLyricsFuzzTests` draws from `Tests/Support/VibeFuzzRandom.h`, and `VIBE_FUZZ_SEED` re-runs one base seed. Each limit is tested at its value and one over it.

`Tests/Fuzz/` also fuzzes the reader by coverage, under sanitizers, through its `lrc` target ([Tests/Fuzz/AGENTS.md](../../Tests/Fuzz/AGENTS.md)).
