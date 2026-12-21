#import "VibeFLACEncoder.h"

#import "AudioFileHandle.h"
#import "TagLibAudioFile.h"
#import "VibeMacros.h"

#import <CommonCrypto/CommonDigest.h>

#include "VibeCheckedFileStream.h"
#include <cmath>
#include <flacfile.h>
#include <tpropertymap.h>

NSErrorDomain const VibeFLACErrorDomain = @"VibeFLACErrorDomain";

NSString *const VibeFLACTemporaryPrefix = @".convert-";

NSURL *VibeFLACTemporaryDirectory(NSURL *destination) {
    NSString *name = destination.lastPathComponent;
    NSUInteger start = VibeFLACTemporaryPrefix.length;
    NSUInteger end = start + 36;
    NSString *folder = nil;
    if ([name hasPrefix:VibeFLACTemporaryPrefix] && name.length > end + 1 && [name characterAtIndex:end] == '-') {
        NSString *uuid = [name substringWithRange:NSMakeRange(start, 36)];
        if ([[NSUUID alloc] initWithUUIDString:uuid]) folder = [name substringToIndex:end];
    }
    if (!folder) folder = [VibeFLACTemporaryPrefix stringByAppendingString:NSUUID.UUID.UUIDString];
    return [destination.URLByDeletingLastPathComponent URLByAppendingPathComponent:folder isDirectory:YES];
}

namespace {

bool copyTags(NSURL *source, NSURL *output) {
    try {
        TagLibAudioFile input(source.fileSystemRepresentation, false);
        TagLib::File *file = input.file();
        if (!file || !file->isValid()) return false;
        auto tags = file->properties();
        const auto pictures = file->complexProperties("PICTURE");
        // TagLib writes no empty value and reports none, so the check below
        // must not expect one.
        TagLib::PropertyMap kept;
        for (const auto &[key, values] : std::as_const(tags)) {
            TagLib::StringList filled;
            for (const auto &value : values) {
                if (!value.isEmpty()) filled.append(value);
            }
            if (!filled.isEmpty()) kept.insert(key, filled);
        }
        tags = kept;
        if (tags.isEmpty() && pictures.isEmpty()) return true;
        {
            // The checked stream reports a write that a full disk cut short.
            TagLibAudioFile writable(output.fileSystemRepresentation, false, nil, 0, true);
            auto stream = dynamic_cast<VibeCheckedFileStream *>(writable.stream());
            auto flac = dynamic_cast<TagLib::FLAC::File *>(writable.file());
            if (!stream || stream->readOnly() || !flac || !flac->isValid()) return false;
            // A FLAC field name is printable ASCII with no '=' or '~'. An ID3
            // custom field's can be anything. Such a field stays behind.
            const auto refused = flac->setProperties(tags);
            for (const auto &[key, _] : refused) tags.erase(key);
            if (!refused.isEmpty()) LogInfo(@"FLAC can't hold %u of the tag fields", refused.size());
            if (!flac->setComplexProperties("PICTURE", pictures) || !flac->save()
                || !stream->finish()) return false;
        }
        TagLib::FLAC::File saved(output.fileSystemRepresentation, false);
        if (!saved.isValid() || !saved.properties().contains(tags)) return false;
        const auto copies = saved.complexProperties("PICTURE");
        if (copies.size() != pictures.size()) return false;
        for (unsigned i = 0; i < pictures.size(); ++i) {
            if (copies[i].value("data").value<TagLib::ByteVector>()
                != pictures[i].value("data").value<TagLib::ByteVector>()) return false;
        }
        return true;
    } catch (...) {
        return false;
    }
}

BOOL fail(NSInteger code, NSError **error) {
    if (error) *error = [NSError errorWithDomain:NSCocoaErrorDomain code:code userInfo:nil];
    return NO;
}

BOOL failFLAC(VibeFLACError code, NSError **error) {
    if (error) *error = [NSError errorWithDomain:VibeFLACErrorDomain code:code userInfo:nil];
    return NO;
}

// Both passes decode interleaved float32. It represents every 24-bit
// integer exactly, and the digest is independent of the read boundaries.
// `scale` is the target's full scale when samples need rounding, or 0.
BOOL stream(AudioFileHandle *input, AudioFileHandle *writer, unsigned char *digest,
            float scale, BOOL (^cancelled)(void), void (^progress)(double), NSError **error) {
    AVAudioPCMBuffer *buffer = [[AVAudioPCMBuffer alloc] initWithPCMFormat:input.processingFormat
                                                            frameCapacity:32768];
    if (!buffer) return fail(NSFileReadUnknownError, error);
    double last = writer ? 0 : 0.5;
    CC_SHA256_CTX hash;
    CC_SHA256_Init(&hash);
    AVAudioFramePosition remaining = input.length;
    NSError *failure = nil;
    while (remaining > 0) {
        if (cancelled && cancelled()) return fail(NSUserCancelledError, error);
        @autoreleasepool {
            if (![input readIntoBuffer:buffer error:&failure]) break;
            if (!buffer.frameLength || buffer.frameLength > remaining) break;
            const AudioBuffer &audio = buffer.audioBufferList->mBuffers[0];
            // Hash exactly the samples we ask the writer to store. Round before
            // hashing and saturate +1 to the largest positive code. NaN is silence.
            if (scale) {
                float *samples = static_cast<float *>(audio.mData);
                for (size_t i = 0; i < audio.mDataByteSize / sizeof(float); ++i) {
                    float sample = isnan(samples[i]) ? 0 : fminf(1, fmaxf(-1, samples[i]));
                    samples[i] = fminf(scale - 1, nearbyintf(sample * scale)) / scale;
                }
            }
            CC_SHA256_Update(&hash, audio.mData, audio.mDataByteSize);
            if (writer && ![writer writeFromBuffer:buffer error:&failure]) break;
            remaining -= buffer.frameLength;
            if (progress) {
                double fraction = (writer ? 0.5 : 1.) - 0.5 * remaining / input.length;
                if ((remaining && fraction - last >= 0.01) || (!remaining && writer)) {
                    last = fraction;
                    progress(fraction);
                }
            }
        }
    }
    if (remaining) {
        if (!failure) return fail(NSFileReadCorruptFileError, error);
        if (error) *error = failure;
        return NO;
    }
    CC_SHA256_Final(digest, &hash);
    return YES;
}

BOOL encode(NSURL *source, NSURL *output, bool forWAVOrAIFF, BOOL (^cancelled)(void),
            void (^progress)(double), NSError **error) {
    AudioFileHandle *input = [[AudioFileHandle alloc] initForReading:source interleaved:YES error:error];
    if (!input) return NO;
    const auto format = *input.fileFormat.streamDescription;
    const AudioFormatID codec = format.mFormatID;
    UInt32 depth = 0;
    float scale = 0;
    // G.711 and ADPCM in WAV and AIFF decode to 16-bit samples.
    // Core Audio has no named constant for Microsoft's ADPCM.
    if (forWAVOrAIFF && (codec == kAudioFormatALaw || codec == kAudioFormatULaw ||
                         codec == kAudioFormatDVIIntelIMA || codec == kAudioFormatAppleIMA4 || codec == 0x6D730002)) {
        depth = kAppleLosslessFormatFlag_16BitSourceData;
    } else if (codec == kAudioFormatAppleLossless && !forWAVOrAIFF) {
        depth = format.mFormatFlags;
    } else if (codec == kAudioFormatLinearPCM) {
        const bool floating = format.mFormatFlags & kAudioFormatFlagIsFloat;
        const UInt32 bits = format.mBitsPerChannel;
        if (forWAVOrAIFF || (!floating && (bits == 16 || bits == 24))) {
            depth = !floating && bits <= 16 ? kAppleLosslessFormatFlag_16BitSourceData
                                             : kAppleLosslessFormatFlag_24BitSourceData;
            // The container can hold more than the valid bits the header states.
            const UInt32 container = 8 * format.mBytesPerFrame / format.mChannelsPerFrame;
            const UInt32 kept = depth == kAppleLosslessFormatFlag_16BitSourceData ? 16 : 24;
            if (forWAVOrAIFF && (floating || container > kept)) scale = 1 << (kept - 1);
        }
    }
    if (depth != kAppleLosslessFormatFlag_16BitSourceData && depth != kAppleLosslessFormatFlag_24BitSourceData) {
        if (error) *error = [NSError errorWithDomain:NSOSStatusErrorDomain
                                                code:kAudioFileUnsupportedDataFormatError userInfo:nil];
        return NO;
    }
    if (format.mChannelsPerFrame > 2) return failFLAC(VibeFLACErrorTooManyChannels, error);
    if (input.length <= 0 || input.lengthIsEstimated) return fail(NSFileReadCorruptFileError, error);
    // Core Audio can't read back a FLAC shorter than one packet.
    if (input.length < 4608) return failFLAC(VibeFLACErrorTooShort, error);
    AudioStreamBasicDescription flac = {};
    flac.mSampleRate = format.mSampleRate;
    flac.mFormatID = kAudioFormatFLAC;
    flac.mChannelsPerFrame = format.mChannelsPerFrame;
    flac.mFormatFlags = depth;
    AVAudioFormat *target = [[AVAudioFormat alloc] initWithStreamDescription:&flac];
    if (!target) return fail(NSFileWriteUnknownError, error);
    AudioFileHandle *writer = [[AudioFileHandle alloc] initForWriting:output fileType:kAudioFileFLACType
                                                          fileFormat:target processingFormat:input.processingFormat
                                                               error:error];
    if (!writer) return NO;
    unsigned char original[CC_SHA256_DIGEST_LENGTH], result[CC_SHA256_DIGEST_LENGTH];
    BOOL written = stream(input, writer, original, scale, cancelled, progress, error);
    if (![writer closeWithError:written ? error : NULL] || !written) return NO;
    if (!copyTags(source, output)) return fail(NSFileWriteUnknownError, error);
    AudioFileHandle *check = [[AudioFileHandle alloc] initForReading:output interleaved:YES error:error];
    if (!check) return NO;
    const auto actual = *check.fileFormat.streamDescription;
    if (actual.mFormatID != kAudioFormatFLAC || actual.mFormatFlags != depth
        || actual.mSampleRate != format.mSampleRate || actual.mChannelsPerFrame != format.mChannelsPerFrame
        || check.length != input.length) return fail(NSFileReadCorruptFileError, error);
    if (!stream(check, nil, result, 0, cancelled, progress, error)) return NO;
    return memcmp(original, result, sizeof(original)) == 0 || fail(NSFileReadCorruptFileError, error);
}

BOOL publish(NSURL *source, NSURL *destination, bool forWAVOrAIFF, BOOL (^cancelled)(void),
             void (^progress)(double), NSError **error) {
    if (cancelled && cancelled()) return fail(NSUserCancelledError, error);
    NSFileManager *files = NSFileManager.defaultManager;
    NSURL *directory = VibeFLACTemporaryDirectory(destination);
    if (![files createDirectoryAtURL:directory withIntermediateDirectories:NO
                         attributes:@{NSFilePosixPermissions: @0700} error:error]) return NO;
    NSURL *output = [directory URLByAppendingPathComponent:@"audio.flac"];
    BOOL success = encode(source, output, forWAVOrAIFF, cancelled, progress, error);
    if (success && cancelled && cancelled()) success = fail(NSUserCancelledError, error);
    if (success) success = [files moveItemAtURL:output toURL:destination error:error];
    [files removeItemAtURL:directory error:nil];
    if (success && progress) progress(1);
    return success;
}

} // namespace

BOOL VibeEncodeFLAC(NSURL *source, NSURL *destination, BOOL (^cancelled)(void), NSError **error) {
    return publish(source, destination, false, cancelled, nil, error);
}

BOOL VibeEncodePCMToFLAC(NSURL *source, NSURL *destination, BOOL (^cancelled)(void),
                         void (^progress)(double), NSError **error) {
    return publish(source, destination, true, cancelled, progress, error);
}
