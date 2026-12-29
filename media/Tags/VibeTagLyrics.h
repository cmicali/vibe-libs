//
//  VibeTagLyrics.h
//  vibe-libs
//
//  The lyrics a file's tag holds, as bytes for a lyrics reader.
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

// Every lyrics text in the file's tag that is not blank, those written for
// timed lyrics first: an ID3v2 tag's SYLT frames, then SYNCEDLYRICS, then its
// USLT frames, or LYRICS, then UNSYNCEDLYRICS, as Vorbis comments, an APE tag,
// or MP4's ©lyr hold them. Any of them may hold LRC, so an app reads each.
//
// A SYLT frame comes as LRC with word times. One whose times count MPEG
// frames, or whose text is not words sung, such as chords, is left out. The
// bytes are UTF-8, but an ID3v2 frame marked Latin-1 gives its own bytes,
// since many hold another encoding. A text over maxBytes is left out.
//
// Empty for none. nil when no parser took the file or TagLib threw. Blocking.
FOUNDATION_EXTERN NSArray<NSData *> *_Nullable VibeTagLibReadLyrics(NSString *path, NSUInteger maxBytes);

NS_ASSUME_NONNULL_END
