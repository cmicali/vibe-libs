#import "VibePlayableFLAC.h"
#import "AudioFileHandle.h"
#import "AudioResampler.h"
#import "AudioVoiceBusInternal.h"
#import "CueWindowMath.h"
#import "OutputFormatRules.h"
#import "VibeDither.h"
#include <errno.h>

static BOOL Fail(NSInteger code, NSError **error) {
    if (error) *error = [NSError errorWithDomain:NSCocoaErrorDomain code:code userInfo:nil];
    return NO;
}

// The two ends round at their positions on the album, never at a length
// measured from the track's start.
static int64_t Converted(int64_t frames, uint32_t from, uint32_t to) {
    return (int64_t)(((__int128)frames * to + from / 2) / from);
}

static uint32_t CommonDivisor(uint32_t a, uint32_t b) {
    while (b) {
        uint32_t r = a % b;
        a = b;
        b = r;
    }
    return a;
}

// Each period covers a whole number of output frames. Start the filter
// on the same phase it would have on the whole album.
static int64_t Preroll(VibeResampler *filter, int64_t start, uint32_t from, uint32_t to, BOOL hasHistory) {
    uint32_t period = from / CommonDivisor(from, to);
    int64_t lead = start % period;
    if (!hasHistory) return lead;
    int64_t history = VibeResamplerPreroll(filter) + (from + to - 1) / to;
    if (history > lead) lead += (history - lead + period - 1) / period * period;
    return lead;
}

static AudioFileHandle *Open(id<VibePlayableItem> item, NSRange *window, NSError **error) {
    if (!item.url.isFileURL) {
        Fail(NSFileReadUnsupportedSchemeError, error);
        return nil;
    }
    AudioFileHandle *file = [[AudioFileHandle alloc] initForReading:item.url error:error];
    if (!file || ![file awaitExactLength:error]) return nil;
    double rate = file.processingFormat.sampleRate;
    *window = VibeCueWindow(item.cueStart, item.cueEnd, rate, file.length, NO);
    if (!window->length || rate < 1000 || rate > 768000 || rate != floor(rate)) {
        Fail(NSFileReadCorruptFileError, error);
        return nil;
    }
    return file;
}

static AudioFileHandle *OpenWriter(NSURL *url, AudioFileTypeID type, uint32_t rate, unsigned bits,
                                   int64_t frames, NSError **error) {
    AudioStreamBasicDescription format = {.mSampleRate = rate, .mChannelsPerFrame = 2};
    if (type == kAudioFileWAVEType) {
        UInt32 bytes = 2 * (bits / 8);
        // Leave the first page for Core Audio's RIFF header and metadata.
        if (frames > (UINT32_MAX - 4096) / bytes) {
            if (error) *error = [NSError errorWithDomain:NSPOSIXErrorDomain code:EFBIG userInfo:nil];
            return nil;
        }
        format.mFormatID = kAudioFormatLinearPCM;
        format.mFormatFlags = kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked;
        format.mFramesPerPacket = 1;
        format.mBytesPerFrame = format.mBytesPerPacket = bytes;
        format.mBitsPerChannel = bits;
    } else {
        format.mFormatID = kAudioFormatFLAC;
        // TRAP: Core Audio reports success but writes no audio if the
        // entire window fits inside one incomplete packet.
        format.mFramesPerPacket = (UInt32)MIN(4608, frames);
        format.mFormatFlags = bits == 16 ? kAppleLosslessFormatFlag_16BitSourceData : kAppleLosslessFormatFlag_24BitSourceData;
    }
    AVAudioFormat *target = [[AVAudioFormat alloc] initWithStreamDescription:&format];
    AVAudioFormat *pcm = [[AVAudioFormat alloc] initStandardFormatWithSampleRate:rate channels:2];
    if (!target || !pcm) {
        Fail(NSFileWriteUnknownError, error);
        return nil;
    }
    return [[AudioFileHandle alloc] initForWriting:url fileType:type
                                        fileFormat:target processingFormat:pcm error:error];
}

@interface VibeStereoConversion : NSObject
- (BOOL)encode:(id<VibePlayableItem>)item previous:(id<VibePlayableItem>)previous next:(id<VibePlayableItem>)next
    albumStart:(int64_t)start rate:(uint32_t)rate bits:(unsigned)bits type:(AudioFileTypeID)type to:(NSURL *)url
     cancelled:(BOOL (^)(void))cancelled error:(NSError **)error;
@end

@implementation VibeStereoConversion {
    AudioFileHandle *_file, *_before, *_after;
    id<VibePlayableItem> _next;
    int64_t _silence, _left, _center, _right;
    AVAudioPCMBuffer *_decoded, *_stereo;
    NSData *_map;
    VibeResampler *_resampler;
    VibeDither *_dither;
    NSError *_failure;
    BOOL (^_cancelled)(void);
}

- (void)dealloc {
    if (_resampler) VibeResamplerDispose(_resampler);
    VibeDitherFree(_dither);
}

- (BOOL)position:(NSRange)window lead:(int64_t)lead previous:(id<VibePlayableItem>)previous
            next:(id<VibePlayableItem>)next error:(NSError **)error {
    int64_t first = MAX(0, (int64_t)window.location - lead);
    _center = (_resampler ? _file.length : (int64_t)NSMaxRange(window)) - first;
    if (first && ![_file seekToFrame:first error:error]) return NO;
    _silence = lead - ((int64_t)window.location - first);
    if (_silence && previous && !window.location) {
        NSRange range;
        _before = Open(previous, &range, error);
        if (!_before) return NO;
        if (VibePCMFormatsMatch(_file.processingFormat, _before.processingFormat)) {
            _left = MIN(_silence, (int64_t)range.length);
            _silence -= _left;
            if (![_before seekToFrame:NSMaxRange(range) - _left error:error]) return NO;
            if (NSMaxRange(range) == (NSUInteger)_before.length) [_before prepareDSDSpliceToFile:_file];
        }
    }
    if (_resampler && NSMaxRange(window) == (NSUInteger)_file.length) _next = next;
    return YES;
}

// Open the right neighbor only once the left reader has gone. DSD needs
// the next file before its last PCM frames can be decoded.
- (BOOL)prepareNext:(NSError **)error {
    _before = nil;
    NSRange range;
    _after = Open(_next, &range, error);
    _next = nil;
    if (!_after) return NO;
    if (VibePCMFormatsMatch(_file.processingFormat, _after.processingFormat)) {
        _right = range.length;
        if (range.location) return [_after seekToFrame:range.location error:error];
        [_file prepareDSDSpliceToFile:_after];
    }
    return YES;
}

- (BOOL)read:(uint32_t)wanted error:(NSError **)error {
    if (_cancelled && _cancelled()) return Fail(NSUserCancelledError, error);
    if (!_left && _next && ![self prepareNext:error]) return NO;
    AudioFileHandle *reader = _left ? _before : _center ? _file : _after;
    int64_t *remaining = _left ? &_left : _center ? &_center : &_right;
    if (_silence || !*remaining) {
        if (_silence) {
            wanted = (uint32_t)MIN(wanted, _silence);
            _silence -= wanted;
        }
        for (int c = 0; c < 2; c++) memset(_stereo.floatChannelData[c], 0, wanted * sizeof(float));
        _stereo.frameLength = wanted;
        return YES;
    }
    uint32_t frames = (uint32_t)MIN(wanted, *remaining);
    if (![reader readIntoBuffer:_decoded frameCount:frames error:error]) return NO;
    if (!_decoded.frameLength) return Fail(NSFileReadCorruptFileError, error);
    *remaining -= _decoded.frameLength;
    if (_map) VibeApplyMixMap(_map.bytes, _decoded, _stereo, _decoded.frameLength);
    return YES;
}

static uint32_t Supply(void *context, uint32_t wanted, const float **channels) {
    VibeStereoConversion *input = (__bridge VibeStereoConversion *)context;
    NSError *error = nil;
    if (![input read:MIN(wanted, kDecodeChunkFrames) error:&error]) {
        input->_failure = error;
        return 0;
    }
    channels[0] = input->_stereo.floatChannelData[0];
    channels[1] = input->_stereo.floatChannelData[1];
    return input->_stereo.frameLength;
}

- (BOOL)write:(AudioFileHandle *)writer skip:(int64_t)skip frames:(int64_t)frames error:(NSError **)error {
    AVAudioPCMBuffer *out = _resampler ? [[AVAudioPCMBuffer alloc] initWithPCMFormat:writer.processingFormat
                                                                     frameCapacity:kDecodeChunkFrames] : _stereo;
    if (!out) return Fail(NSFileWriteUnknownError, error);
    NSError *failure = nil;
    while (skip || frames) {
        @autoreleasepool {
            uint32_t wanted = (uint32_t)MIN(kDecodeChunkFrames, skip ? skip : frames);
            if (_resampler) {
                uint32_t count = VibeResamplerFill(_resampler, Supply, (__bridge void *)self, wanted, out.floatChannelData);
                if (count < wanted) {
                    failure = _failure;
                    break;
                }
                out.frameLength = count;
            } else if (![self read:wanted error:&failure]) break;
            if (skip) {
                skip -= out.frameLength;
                continue;
            }
            if (_dither) VibeDitherRender(_dither, out.floatChannelData, 2, out.frameLength, YES);
            if (![writer writeFromBuffer:out error:&failure]) break;
            frames -= out.frameLength;
        }
    }
    if (failure && error) *error = failure;
    return frames == 0;
}

- (BOOL)encode:(id<VibePlayableItem>)item previous:(id<VibePlayableItem>)previous next:(id<VibePlayableItem>)next
    albumStart:(int64_t)start rate:(uint32_t)rate bits:(unsigned)bits type:(AudioFileTypeID)type to:(NSURL *)url
     cancelled:(BOOL (^)(void))cancelled error:(NSError **)error {
    _cancelled = cancelled;
    NSRange window;
    _file = Open(item, &window, error);
    if (!_file) return NO;
    AVAudioFormat *source = _file.processingFormat;
    uint32_t from = (uint32_t)source.sampleRate;
    _decoded = [[AVAudioPCMBuffer alloc] initWithPCMFormat:source frameCapacity:kDecodeChunkFrames];
    _stereo = _decoded;
    if (source.channelCount != 2) {
        AVAudioFormat *stereo = [[AVAudioFormat alloc] initStandardFormatWithSampleRate:from channels:2];
        BOOL routesOnly;
        _map = VibeMixMap(source, stereo, &routesOnly);
        _stereo = [[AVAudioPCMBuffer alloc] initWithPCMFormat:stereo frameCapacity:kDecodeChunkFrames];
    }
    if (!_decoded || !_stereo) return Fail(NSFileReadUnknownError, error);

    int64_t lead = 0;
    if (from != rate) {
        _resampler = VibeResamplerCreate(from, rate, 2);
        if (!_resampler) return Fail(NSFileReadUnknownError, error);
        lead = Preroll(_resampler, start, from, rate, window.location || previous);
    }
    if (![self position:window lead:lead previous:previous next:next error:error]) return NO;
    AudioStreamBasicDescription original = *_file.sourceFormatForOutput.streamDescription;
    uint32_t depth = VibeSourceBitDepth(original);
    if (bits == 16 && (_resampler || source.channelCount > 2 || !depth || depth > 16 || VibeSourceIsFloat(original))) {
        _dither = VibeDitherCreate(arc4random());
        if (!_dither) return Fail(NSFileWriteUnknownError, error);
        VibeDitherSetBits(_dither, 16);
    }
    int64_t skip = Converted(lead, from, rate);
    int64_t frames = Converted(lead + (int64_t)window.length, from, rate) - skip;
    if (frames <= 0) return Fail(NSFileReadCorruptFileError, error);
    AudioFileHandle *writer = OpenWriter(url, type, rate, bits, frames, error);
    if (!writer) return NO;
    BOOL success = [self write:writer skip:skip frames:frames error:error];
    return [writer closeWithError:success ? error : NULL] && success;
}
@end

static BOOL Encode(id<VibePlayableItem> item, id<VibePlayableItem> previous, id<VibePlayableItem> next,
                   int64_t albumStartFrame, double sampleRate, unsigned bits, AudioFileTypeID type,
                   NSURL *destination, BOOL (^cancelled)(void), NSError **error) {
    if (cancelled && cancelled()) return Fail(NSUserCancelledError, error);
    if (!destination.isFileURL) return Fail(NSFileWriteUnsupportedSchemeError, error);
    if (albumStartFrame < 0 || !VibeDitherSupportsBits(bits)
            || sampleRate < 1000 || sampleRate > 655350 || sampleRate != floor(sampleRate)) {
        if (error) *error = [NSError errorWithDomain:NSOSStatusErrorDomain code:kAudio_ParamError userInfo:nil];
        return NO;
    }
    NSFileManager *files = NSFileManager.defaultManager;
    NSURL *folder = [destination.URLByDeletingLastPathComponent URLByAppendingPathComponent:NSUUID.UUID.UUIDString];
    if (![files createDirectoryAtURL:folder withIntermediateDirectories:NO attributes:@{NSFilePosixPermissions:@0700}
                               error:error]) return NO;
    NSURL *output = [folder URLByAppendingPathComponent:type == kAudioFileWAVEType ? @"audio.wav" : @"audio.flac"];
    BOOL success = [[VibeStereoConversion new] encode:item previous:previous next:next albumStart:albumStartFrame
                                                 rate:(uint32_t)sampleRate bits:bits type:type to:output
                                            cancelled:cancelled error:error];
    if (success && cancelled && cancelled()) success = Fail(NSUserCancelledError, error);
    if (success) success = [files moveItemAtURL:output toURL:destination error:error];
    [files removeItemAtURL:folder error:NULL];
    return success;
}

BOOL VibeEncodePlayableFLAC(id<VibePlayableItem> item, id<VibePlayableItem> previous, id<VibePlayableItem> next,
                            int64_t albumStartFrame, double sampleRate, unsigned bits,
                            NSURL *destination, BOOL (^cancelled)(void), NSError **error) {
    return Encode(item, previous, next, albumStartFrame, sampleRate, bits, kAudioFileFLACType, destination, cancelled, error);
}

BOOL VibeEncodePlayableWAV(id<VibePlayableItem> item, id<VibePlayableItem> previous, id<VibePlayableItem> next,
                            int64_t albumStartFrame, double sampleRate, unsigned bits,
                            NSURL *destination, BOOL (^cancelled)(void), NSError **error) {
    return Encode(item, previous, next, albumStartFrame, sampleRate, bits, kAudioFileWAVEType, destination, cancelled, error);
}
