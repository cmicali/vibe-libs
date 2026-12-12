//
//  VibeTextDecoding.h
//  vibe-libs
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

// The Unicode checks, in order: a UTF-16 BOM, a BOM-less UTF-16 signature,
// UTF-8, then UTF-16 when the bytes hold a NUL. A leading BOM is dropped. nil
// when the data is empty or none of them fits.
FOUNDATION_EXPORT NSString *_Nullable VibeUnicodeTextFromData(NSData *data);

// Windows-1252, then Latin-1. Latin-1 maps every byte, so only empty data
// gives nil.
FOUNDATION_EXPORT NSString *_Nullable VibeSingleByteTextFromData(NSData *data);

// The Unicode checks, then the single-byte fallbacks. A file's text as the
// playlist readers decode it.
FOUNDATION_EXPORT NSString *_Nullable VibeTextFromData(NSData *data);

NS_ASSUME_NONNULL_END
