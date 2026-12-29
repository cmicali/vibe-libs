//
//  VibeLyricsEncoding.h
//  vibe-libs
//
//  A lyrics file's bytes as text, whatever encoding it was saved in. Private
//  to the piece.
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

// In order: UTF-32 with a byte order mark, ISO-2022-JP, core/Common's Unicode
// checks, UTF-8 with a few damaged bytes, the encoding an XML declaration
// names, a guess over the whole file, then core/Common's single-byte
// fallbacks. nil only for empty data.
FOUNDATION_EXPORT NSString *_Nullable VibeLyricsTextFromData(NSData *data);

NS_ASSUME_NONNULL_END
