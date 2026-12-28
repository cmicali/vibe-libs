//
//  VibePlaylistFile.h
//  vibe-libs
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@class VibePlaylistEntry;

// One entry of an M3U as written (m3uItemsInData:relativeToDirectory:): a
// file's entry, or a URL with another scheme, such as a stream's. Exactly one
// of the two is set. A plain value, made once and never changed.
@interface VibeM3UItem : NSObject

@property (nonatomic, readonly, nullable) VibePlaylistEntry *entry;
// The line as written.
@property (nonatomic, copy, readonly, nullable) NSString *otherURL;

- (instancetype)initWithEntry:(nullable VibePlaylistEntry *)entry otherURL:(nullable NSString *)otherURL;
- (instancetype)init NS_UNAVAILABLE;
+ (instancetype)new NS_UNAVAILABLE;

@end

// Readers for playlist-like files — CUE sheets and M3U playlists — and the M3U
// writer, all in VibePlaylistEntry records. A CUE sheet reads as entries, each a
// window of its FILE. An M3U reads as file references, and its #EXTINF
// metadata is ignored. A cue entry this writer wrote comes back as that entry.
@interface VibePlaylistFile : NSObject

// YES for a (lowercased) path extension this class expands: cue, m3u, m3u8.
+ (BOOL)isPlaylistExtension:(NSString *)extension;

// YES for a (lowercased) CUE sheet's extension.
+ (BOOL)isCueExtension:(NSString *)extension;

// YES for a (lowercased) M3U playlist's extension: m3u, m3u8.
+ (BOOL)isM3UExtension:(NSString *)extension;

// Decodes playlist bytes to text with core/Common's VibeTextFromData: a UTF-16
// BOM, then a BOM-less UTF-16 signature, UTF-8, a NUL-based UTF-16 fallback,
// then Windows-1252 and Latin-1. Latin-1 ensures non-empty input decodes.
+ (nullable NSString *)textFromData:(NSData *)data;

// A lookup bucket folded for case and Unicode normalization, never a file's
// identity: a case-sensitive volume may hold several matches.
+ (NSString *)knownFileKeyForPath:(NSString *)path;

// The entries of an M3U playlist in list order: comment and directive lines
// (#…) skipped, file:// URLs reduced to their paths, other URL schemes
// (streams) dropped, backslash paths normalized to slashes. Duplicates are
// kept — repeating a track is a playlist's prerogative.
+ (NSArray<NSString *> *)m3uEntriesInText:(NSString *)text;

// The playlist file at url as entries, in order: a CUE sheet's
// (cueEntriesForSheetAtURL:knownFiles:), or an M3U's, each resolved against the
// playlist's folder — an unreadable path falls back to its basename beside the
// playlist, then both spellings under each playable extension — and made as
// the cue entry a #VIBE-CUE line before it describes, else a plain one. An
// entry readable nowhere still yields its primary candidate, so the caller can
// ask for sandbox access and call again.
+ (NSArray<VibePlaylistEntry *> *)entriesForPlaylistAtURL:(NSURL *)url;

// Every entry of M3U data in list order, as written, for an app that matches
// the entries itself, such as an import against an index. A file's path is
// resolved lexically against directory: a relative one joins it, and "." and
// ".." fold, with nothing stat'd and no rungs. A file:// URL reduces to its
// path. A #VIBE-CUE line makes its cue entry, as for entriesForPlaylistAtURL:.
// Any other URL is an item of its own, as written, where the other readers
// drop it. Duplicates are kept, and #EXTINF is ignored.
+ (NSArray<VibeM3UItem *> *)m3uItemsInData:(nullable NSData *)data relativeToDirectory:(NSURL *)directory;

// The entries of M3U data this writer wrote — m3uTextForEntries: with a
// nil directory, so every entry is absolute — in order, with no resolution
// rungs and no reads: nothing is stat'd, not even a cue entry's sheet, and a
// relative entry is skipped. It suits an app's own saved list, which may be
// read on main at launch. A user's playlist file goes through
// entriesForPlaylistAtURL:.
+ (NSArray<VibePlaylistEntry *> *)entriesInM3UData:(nullable NSData *)data;

#pragma mark - Writing

// The playlist as extended M3U text: "#EXTM3U", then per entry an
// "#EXTINF:<seconds>,<Artist - Title>" line and the path. A cue entry adds,
// before its path, VLC's "#EXTVLCOPT:start-time=" and "stop-time=" (in seconds,
// each only when set) and "#VIBE-CUE:<track>,<start>,<end>,<title>,<performer>,
// <sheet URL>" — the window in CD frames, the names percent-encoded — so it
// reads back as the same entry. A path is written relative to directory when
// the file sits under it and absolute otherwise; nil means absolute
// throughout. LF line endings. Names containing backslashes do not round-trip:
// the reader treats them as Windows path separators.
+ (NSString *)m3uTextForEntries:(NSArray<VibePlaylistEntry *> *)entries
            relativeToDirectory:(nullable NSURL *)directory;

// That text written atomically as UTF-8 without a BOM: the one spelling of
// the file's encoding, for every playlist this class writes.
+ (BOOL)writeM3UForEntries:(NSArray<VibePlaylistEntry *> *)entries
       relativeToDirectory:(nullable NSURL *)directory
                     toURL:(NSURL *)url
                     error:(NSError **)error;

// The deepest folder every entry's file sits under — the directory a saved
// file makes every entry relative to. nil when nothing below the root is shared.
+ (nullable NSURL *)commonDirectoryForEntries:(NSArray<VibePlaylistEntry *> *)entries;

@end

// Super Audio CD images (VibePlaylistFile+SACD.m).
@interface VibePlaylistFile (SACD)

// YES when the .iso at url is an SACD's, and not some other disc's. Each reads
// the disc's tables, so the caller decides the file may be opened at all.
+ (BOOL)isSACDImageAtURL:(NSURL *)url;

// The image's tracks, each a window of it, with the disc's names. Empty when
// it is no SACD.
+ (NSArray<VibePlaylistEntry *> *)entriesOfSACDImageAtURL:(NSURL *)url;

@end

// CUE sheets, beside their files or embedded in a FLAC (VibePlaylistFile+CUE.m).
@interface VibePlaylistFile (CUE)

// A CUE sheet as entries, one per AUDIO TRACK kept, each a window of the FILE
// its start INDEX sits in. A track starts at INDEX 01, else INDEX 00; one with
// neither, or starting before the last kept start in its file, is dropped. An entry ends at the next entry of its file — so a
// pregap plays at the end of the entry before it — and the last runs to the
// file's end; a file's first entry starts at its first frame, so audio before
// track 1 is reachable. The performer falls back to the sheet's; only TITLE
// and PERFORMER are read. A sheet with no usable TRACK gives one whole-file
// entry per FILE. FILE names are unquoted or quoted, a trailing type keyword
// stripped from unquoted ones, backslashes normalized to slashes, consecutive
// duplicates collapsed. resolve maps each FILE name to its URL once, nil for a
// track before any FILE line; sole is YES when the sheet names at most one
// file. A nil URL drops that file's entries.
+ (NSArray<VibePlaylistEntry *> *)cueEntriesInText:(NSString *)text sheetURL:(nullable NSURL *)sheetURL
                                     resolvingFile:(NSURL *_Nullable (^)(NSString *_Nullable name, BOOL sole))resolve;

// The sheet at url as entries, each FILE resolved through entriesForPlaylistAtURL:'s rungs.
// A sheet naming one image — or none — that no rung finds takes the audio named
// like the sheet beside it (Mix.cue's Mix.flac). An entry readable nowhere
// still yields its primary candidate, as for M3U. knownFiles, from a folder
// walk, groups the files it just listed by knownFileKeyForPath:, and every
// rung's candidate is looked up there before the disk: an exact path wins,
// else a sole match supplies the listing's spelling, which is what the walk
// claims, without a probe.
+ (NSArray<VibePlaylistEntry *> *)cueEntriesForSheetAtURL:(NSURL *)url
                                               knownFiles:(nullable NSDictionary<NSString *, NSArray<NSURL *> *> *)knownFiles;

// The entries of a sheet embedded in the FLAC at url, each a window of the
// file itself, by the rules of cueEntriesInText:; empty when it carries none,
// or one giving a single entry. The CUESHEET tag's text (which has titles)
// wins over the binary CUESHEET block (which has only marks). Reads the
// metadata blocks and nothing else — the caller decides the file is worth
// opening at all.
+ (NSArray<VibePlaylistEntry *> *)cueEntriesEmbeddedInFLACAtURL:(NSURL *)url;

@end

NS_ASSUME_NONNULL_END
