//
//  AudioTrackMetadata.h
//  vibe-libs
//

#import <Foundation/Foundation.h>
#import "VibeTagFields.h"
#import "AudioFileFormat.h"
#import "PlatformTypes.h"
#import "MusicalKey.h"

NS_ASSUME_NONNULL_BEGIN

// Posted on main after an evicted embedded thumbnail has been decoded again.
// The object is the AudioTrackMetadata whose cachedThumbnail is now non-nil.
FOUNDATION_EXPORT NSNotificationName const AudioTrackMetadataThumbnailDidLoadNotification;

// A full-art load's read or decode of the file's own art, on the load's
// worker: TagLib's picture read from the file and decoded, the archived
// rendition decoded, which within its bound is the file's own bytes, or the
// bytes a parse kept decoded. Art already decoded reaches no handler, so a
// load that decodes nothing new costs nothing more. The handler calls read
// at most once, and before it returns, since read's results live in the
// load's own frame. One that never calls it skips the file: the row loads no
// art of its own, asks no folder cover, and tries no more. It may wait,
// since it runs on a worker. An app sets one to guard these reads, as
// against a file whose art crashes them.
typedef void (^VibeEmbeddedArtReadHandler)(NSURL *url, dispatch_block_t read);

// The rarer tags an editor shows, which the record files in extraTags
// under their media/Tags names (VibeTagFields.h): the catalog number,
// conductor, remixer, lyricist, mood, language, copyright, original date,
// and the four sort names.
FOUNDATION_EXPORT NSArray<VibeTagField> *VibeMetadataExtraTagNames(void);

@interface AudioTrackMetadata : NSObject <NSSecureCoding, NSCopying>

- (instancetype)init NS_UNAVAILABLE;
+ (instancetype)new NS_UNAVAILABLE;

// Runs every full-art load's read and decode of a file's own art through
// handler, in this process. nil runs each as is. Any thread.
+ (void)setEmbeddedArtReadHandler:(nullable VibeEmbeddedArtReadHandler)handler;

// Any field can be absent from the file or the cache entry. A failed parse
// keeps the filename title and any facts read before the failure.
@property (copy, nullable, readonly) NSString *title;
// YES when the reader found a nonblank title in the file. Older archives
// cannot establish its source and answer NO.
@property (readonly) BOOL hasTitleTag;
@property (copy, nullable, readonly) NSString *artist;
// The kind: the codec's name, whatever the container (AudioFileFormat.h).
@property (copy, nullable, readonly) VibeAudioFileFormat fileType;
@property (copy, nullable, readonly) NSNumber *bitrate;
// For DSD, in a DSF or a WavPack file, the DSD rate: 2,822,400 for DSD64.
@property (copy, nullable, readonly) NSNumber *sampleRate;
@property (assign, readonly) NSTimeInterval duration;
// FLAC, ALAC, AIFF, WAV, W64, CAF, lossless PCM WavPack, a hybrid WavPack
// file with its correction file beside it, Monkey's Audio, or DSD, in a DSF
// or a WavPack file. A lossless
// bitrate is implied by the rate and depth, so the codec line leaves it out.
@property (readonly, getter=isLossless) BOOL lossless;
// Bits per sample: FLAC, ALAC, PCM or float WAV, AIFF, lossless PCM
// WavPack, Monkey's Audio, and PCM or ALAC in CAF or W64. 1 for DSD, in a
// DSF, a DSDIFF file, an SACD image, or a WavPack file. 0 for a lossy codec, such as MP3, AAC, Vorbis, or Opus.
@property (assign, readonly) NSInteger bitDepth;

// The tagged tempo (ID3 TBPM, MP4 tmpo, Vorbis/FLAC BPM); 0 when untagged.
@property (assign, readonly) float bpm;

// The tagged key (ID3 TKEY, Vorbis/FLAC INITIALKEY, the MP4 initialkey atom).
// VibeMusicalKeyNone when untagged or unparseable; every init path must set
// it, since the zero default is C major.
@property (assign, readonly) VibeMusicalKey key;
// In tag order. An old cache entry has nil. A read with no field has an empty array.
@property (copy, nullable, readonly) NSArray<NSString *> *initialKeyTexts;

// The album's tags, as tagged. Every number is 0 when untagged. The year is
// the date tag's leading year. A count comes from "3/12" or from its own tag.
@property (copy, nullable, readonly) NSString *album;
@property (copy, nullable, readonly) NSString *albumArtist;
@property (copy, nullable, readonly) NSString *genre;
@property (copy, nullable, readonly) NSString *composer;
@property (assign, readonly) NSInteger year;
@property (assign, readonly) NSInteger trackNumber;
@property (assign, readonly) NSInteger trackCount;
@property (assign, readonly) NSInteger discNumber;
@property (assign, readonly) NSInteger discCount;
@property (readonly, getter=isCompilation) BOOL compilation;

// The track's comment, its grouping, and its record label or publisher, as
// tagged. nil when untagged.
@property (copy, nullable, readonly) NSString *comment;
@property (copy, nullable, readonly) NSString *grouping;
@property (copy, nullable, readonly) NSString *label;

// The identifiers a file may carry: MusicBrainz's release and recording, and
// the recording's ISRC. nil when untagged.
@property (copy, nullable, readonly) NSString *musicBrainzReleaseID;
@property (copy, nullable, readonly) NSString *musicBrainzRecordingID;
@property (copy, nullable, readonly) NSString *isrc;

// The rarer tags, as tagged, by name: only those the file carries. nil when
// it carries none.
@property (copy, nullable, readonly) NSDictionary<VibeTagField, NSString *> *extraTags;
// One of them, nil when untagged, never empty.
- (nullable NSString *)extraTag:(VibeTagField)name;
// Every rating the file holds, by its VibeTagFields.h key, each as stored:
// POPM:<email>'s byte, RATING, RATING:<email>, and FMPS_RATING
// (media/Tags' VibeTagRatingFields). nil when it holds none. Which one an
// app trusts, and on what scale, is the app's to say.
@property (copy, nullable, readonly) NSDictionary<VibeTagField, NSString *> *ratings;
// The original date's leading year. 0 when untagged.
@property (assign, readonly) NSInteger originalYear;

// The MD5 of a FLAC's decoded audio, from its STREAMINFO block. nil for
// every other format, and when the encoder wrote none.
@property (copy, nullable, readonly) NSData *audioMD5;

// The loudness tags, nil when untagged. Gains are in dB, and peaks are
// linear, with 1 at full scale. Each gain keeps its own reference level.
// ReplayGain's track and album gain and peak:
@property (copy, nullable, readonly) NSNumber *replayGainTrackGain;
@property (copy, nullable, readonly) NSNumber *replayGainTrackPeak;
@property (copy, nullable, readonly) NSNumber *replayGainAlbumGain;
@property (copy, nullable, readonly) NSNumber *replayGainAlbumPeak;
// Opus's R128 gains, toward -23 LUFS, on top of the header's output gain:
@property (copy, nullable, readonly) NSNumber *r128TrackGain;
@property (copy, nullable, readonly) NSNumber *r128AlbumGain;
// Apple's Sound Check, the gain its iTunNORM tag gives:
@property (copy, nullable, readonly) NSNumber *soundCheckGain;

// YES after a completed TagLib or CoreAudio parse. Never cache a NO instance:
// its fallback or partial facts would shadow real tags until the key changes.
@property (readonly) BOOL parsedOK;

// The item's cacheKey when these facts were read: the version they describe.
// The loader stamps it before installing them. It is not archived, because
// the cache entry is filed under it. nil when the file had no key.
@property (copy, nullable, readonly) NSString *cacheKey;

// YES when a cache-only read answered from a row of an older format. A field
// that format lacks reads as untagged, but is unknown. Its cacheKey is nil,
// so a holder installs the next answer in its place, and the next read that
// may open the file parses it again.
@property (readonly, getter=isOlderFormat) BOOL olderFormat;

// Non-blocking: already-decoded art or nil, never a decode.
- (nullable VibeImage *)cachedArt;

// YES when full art still needs background work (a read or a decode).
- (BOOL)artNeedsLoad;

// For a track no longer shown at full size: drops the decoded image and the
// source bytes, keeps the thumbnail bytes, cancels parked work and re-arms the
// load. Without it every played track pins its decoded art. Main thread only.
- (void)discardDecodedArt;

// Tells unresolved work from artlessness. Main thread.
@property (nonatomic, readonly, getter=isArtLoadPending) BOOL artLoadPending;

// Admits one bounded full-art load when needed. stillWanted is checked on main
// at each cancellation edge; completion runs on main only for a current,
// still-wanted request. A request with nothing to load, one past the bound on
// loads, or one made while a load is pending is dropped with no callback. A
// caller that does not redraw must ask again itself (J6).
- (void)loadArtIfNeededStillWanted:(BOOL (^)(void))stillWanted
                        completion:(void (^)(VibeImage *_Nullable art))completion;

// The file carries art of its own, as its parse found. Non-blocking. Tells
// a thumbnail still decoding from a file with none.
@property (nonatomic, readonly) BOOL hasEmbeddedArt;

// The 128px row thumbnail; safe while drawing. On a miss with compact bytes
// it admits one bounded off-main decode, returns nil, and posts
// AudioTrackMetadataThumbnailDidLoadNotification when the pixels land. Only
// the file's own thumbnail is archived, never a folder cover.
- (nullable VibeImage *)cachedThumbnail;

@end

NS_ASSUME_NONNULL_END
