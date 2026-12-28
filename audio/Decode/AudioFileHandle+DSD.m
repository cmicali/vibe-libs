//
//  AudioFileHandle+DSD.m
//  vibe-libs
//
//  The DSD decode, its DSD converted to PCM: a DSF file's open, and for a
//  DSF or a DSD WavPack file the facts, the reads, the seeks, and the close.
//  VibeDSF.h parses a DSF and reads each channel's DSD bytes through the
//  handle's reads. VibeDSDIFF.h and VibeSACD.h find a DSDIFF file's and an
//  SACD image's, and VibeDST.h decodes the frames either may compress. libwavpack hands out a WavPack file's
//  (AudioFileHandle+WavPack.m). VibeDSDToPCM.h converts them, the same
//  way for both, so the same DSD decodes to the same samples in either. The
//  ivars are AudioFileHandleInternal.h's.
//

#import "AudioFileHandleInternal.h"
#import "VibeDoP.h"
#import "VibeDSD.h"

// The frames a read converts at a time. Its bytes are a channel's frames
// times the bytes a frame, for each channel: 64 KB a channel at DSD512.
enum { kVibeDSDChunkFrames = 4096 };

@implementation AudioFileHandle (DSD)

// The fmt chunk's channel types as labels. Nil for mono and stereo, which
// need none. The spec's back channels are CoreAudio's surrounds.
static AVAudioChannelLayout *VibeDSFChannelLayout(uint32_t channelType) {
    enum { L = kAudioChannelLabel_Left, R = kAudioChannelLabel_Right, C = kAudioChannelLabel_Center,
           Ls = kAudioChannelLabel_LeftSurround, Rs = kAudioChannelLabel_RightSurround,
           LFE = kAudioChannelLabel_LFEScreen };
    static const AudioChannelLabel orders[5][kVibeDSFMaxChannels] = {
        {L, R, C}, {L, R, Ls, Rs}, {L, R, C, LFE}, {L, R, C, Ls, Rs}, {L, R, C, LFE, Ls, Rs},
    };
    uint32_t channels = VibeDSFChannelsOfType(channelType);
    return channels <= 2 ? nil : VibeLabeledLayout(orders[channelType - 3], channels);
}

// The handle's reads for VibeDSF.c. A short read is a file that ended
// before its header said, as a failed one is.
static ssize_t VibeDSFHandleRead(void *user, uint64_t offset, void *buffer, size_t count) {
    AudioFileHandle *handle = (__bridge AudioFileHandle *)user;
    if (offset > INT64_MAX) {
        return -1;
    }
    return VibeHandleFetch(handle, (SInt64)offset, (SInt64)count, buffer, count);
}

// Takes the file when it is a DSF this reader plays. NO for any other DSF,
// which no other decoder takes either.
- (BOOL)openDSFInterleaved:(BOOL)interleaved {
    uint8_t header[kVibeDSFHeaderBytes];
    ssize_t got = VibeHandleFetch(self, 0, sizeof header, header, sizeof header);
    if (got < (ssize_t)sizeof header || !VibeDSFParseHeader(header, sizeof header, (uint64_t)MAX(0, _size), &_dsf)) {
        return NO;
    }
    return [self startDSDWithLayout:VibeDSFChannelLayout(_dsf.channelType) interleaved:interleaved];
}

// A DSDIFF file's channel IDs as labels. Nil for mono, stereo, or an ID the
// format does not name.
static AVAudioChannelLayout *VibeDFFChannelLayout(const VibeDFFInfo *info) {
    AudioChannelLabel labels[kVibeDSFMaxChannels];
    for (uint32_t c = 0; c < info->channels; c++) {
        switch (info->channelIDs[c]) {
            case 'SLFT': case 'MLFT': labels[c] = kAudioChannelLabel_Left; break;
            case 'SRGT': case 'MRGT': labels[c] = kAudioChannelLabel_Right; break;
            case 'C   ': labels[c] = kAudioChannelLabel_Center; break;
            case 'LFE ': labels[c] = kAudioChannelLabel_LFEScreen; break;
            case 'LS  ': labels[c] = kAudioChannelLabel_LeftSurround; break;
            case 'RS  ': labels[c] = kAudioChannelLabel_RightSurround; break;
            default: return nil;
        }
    }
    return info->channels <= 2 ? nil : VibeLabeledLayout(labels, info->channels);
}

- (BOOL)openDFFInterleaved:(BOOL)interleaved {
    if (!VibeDFFParse(VibeDSFHandleRead, (__bridge void *)self, (uint64_t)MAX(0, _size), &_dff)) {
        return NO;
    }
    _dsf = (VibeDSFInfo){.channels = _dff.channels, .sampleRate = _dff.sampleRate,
                         .rateMultiple = _dff.rateMultiple, .sampleCount = _dff.sampleCount};
    return [self startDSDWithLayout:VibeDFFChannelLayout(&_dff) interleaved:interleaved];
}

// The image's stereo area, or its multichannel one when it has no stereo, as
// one long file. Its tracks are windows of it (VibeSACD.h).
- (BOOL)openSACDInterleaved:(BOOL)interleaved {
    _sacd = malloc(sizeof *_sacd);
    if (!_sacd || !VibeSACDOpen(VibeDSFHandleRead, (__bridge void *)self, (uint64_t)MAX(0, _size), _sacd)) {
        free(_sacd);
        _sacd = NULL;
        return NO;
    }
    _dsf = (VibeDSFInfo){.channels = _sacd->channels, .sampleRate = 2822400, .rateMultiple = 1,
                         .sampleCount = (uint64_t)_sacd->frames * kVibeSACDFrameBytes * 8};
    // Five channels are L R C Ls Rs, and six add the LFE after C: a DSF's types 6 and 7.
    return [self startDSDWithLayout:VibeDSFChannelLayout(_sacd->channels < 5 ? _sacd->channels : _sacd->channels + 1)
                        interleaved:interleaved];
}

// The converter, the buffers, and the facts, for the channels, rate, order,
// and count _dsf holds. The facts are the PCM's: float at the output rate, so
// the player and a bit-perfect device see the samples they get.
// dsdSampleRate keeps the DSD rate. NO frees what it made.
- (BOOL)startDSDWithLayout:(AVAudioChannelLayout *)layout interleaved:(BOOL)interleaved {
    _dsd = VibeDSDToPCMCreate(_dsf.channels, _dsf.rateMultiple, _dsf.lsbFirst);
    if (!_dsd) {
        return NO;
    }
    unsigned perFrame = VibeDSDToPCMBytesPerFrame(_dsd);
    size_t chunkBytes = (size_t)kVibeDSDChunkFrames * perFrame;
    _dsdBytes = malloc(chunkBytes * _dsf.channels);
    if (!_wavpack) {
        // A chunk spans at most two groups of blocks more than it fills.
        _dsdSpanBytes = (chunkBytes / kVibeDSFBlockBytes + 2) * kVibeDSFBlockBytes * _dsf.channels;
        _dsdSpan = malloc(_dsdSpanBytes);
    }
    size_t frameBytes = self.dsdFrameBytes;
    BOOL framed = _sacd || _dff.dst, coded = _dff.dst || (_sacd && _sacd->dst);
    if (framed) {
        _dsdFrameHeld = -1;
        _dsdFrame = malloc(frameBytes * _dsf.channels);
        _dsdPacked = malloc(MAX((size_t)kVibeSACDMaxFrameBytes, frameBytes * _dsf.channels + 1));
        _dst = coded ? VibeDSTCreate(_dsf.channels, frameBytes) : NULL;
        _dffFrames = _dff.dst ? calloc((size_t)_dff.frames + 1, sizeof *_dffFrames) : NULL;
    }
    if (!_dsdBytes || (!_wavpack && !_dsdSpan) || (framed && (!_dsdFrame || !_dsdPacked))
            || (coded && !_dst) || (_dff.dst && !_dffFrames)
            || ![self takeDSDFormatWithLayout:layout interleaved:interleaved]) {
        [self closeDSD];
        return NO;
    }
    _dsdBytesEnd = VibeDSDBytes(&_dsf);
    _length = _dsdBytesEnd / perFrame;
    [self restartDSDAtFrame:0];
    return YES;
}

// A delivered frame's bytes a channel: the converter's, or DoP's 16 bits.
- (unsigned)dsdBytesPerFrame {
    return _dop ? kVibeDoPBitsPerFrame / 8 : VibeDSDToPCMBytesPerFrame(_dsd);
}

// The facts of what is delivered: float at the converter's rate, or DoP's
// 24-bit PCM, which reads hand out in float.
- (BOOL)takeDSDFormatWithLayout:(AVAudioChannelLayout *)layout interleaved:(BOOL)interleaved {
    UInt32 bits = _dop ? 24 : 32, frameBytes = bits / 8 * _dsf.channels;
    AudioStreamBasicDescription description = {
        .mSampleRate = (double)_dsf.sampleRate / (8.0 * self.dsdBytesPerFrame), .mFormatID = kAudioFormatLinearPCM,
        .mFormatFlags = (_dop ? kAudioFormatFlagIsSignedInteger : kAudioFormatFlagIsFloat) | kAudioFormatFlagIsPacked,
        .mBytesPerPacket = frameBytes, .mFramesPerPacket = 1, .mBytesPerFrame = frameBytes,
        .mChannelsPerFrame = _dsf.channels, .mBitsPerChannel = bits,
    };
    return [self takeFileFormat:description layout:layout interleaved:interleaved];
}

- (void)setDSDDeliversDoP:(BOOL)dop {
    _dop = dop;
    if (![self takeDSDFormatWithLayout:_processingFormat.channelLayout interleaved:_processingFormat.isInterleaved]) {
        _dop = !dop;
        [self takeDSDFormatWithLayout:_processingFormat.channelLayout interleaved:_processingFormat.isInterleaved];
    }
    __atomic_store_n(&_length, VibeDSDBytes(&_dsf) / self.dsdBytesPerFrame, __ATOMIC_RELAXED);
    [self seekDSDToFrame:0 error:NULL];
}

// The DSD unchanged, 16 samples a frame (VibeDoP.h). The filter's lead and
// delay are the converter's alone, so there are none here.
- (BOOL)readDoPIntoBuffer:(AVAudioPCMBuffer *)buffer frameCount:(AVAudioFrameCount)wanted error:(NSError **)error {
    const uint32_t count = _dsf.channels;
    BOOL interleaved = _processingFormat.isInterleaved, failed = NO;
    AVAudioFrameCount done = 0;
    while (done < wanted) {
        SInt64 left = MIN((SInt64)(wanted - done), _dsdBytesEnd / 2 - _dsdPosition);
        if (left <= 0) {
            break;
        }
        UInt32 frames = (UInt32)MIN(left, (SInt64)kVibeDSDChunkFrames);
        uint8_t *channels[kVibeDSFMaxChannels];
        for (uint32_t c = 0; c < count; c++) {
            channels[c] = _dsdBytes + (size_t)c * frames * 2;
        }
        failed = ![self readDSDBytes:channels from:_dsdPosition * 2 count:(size_t)frames * 2];
        if (failed) {
            break;
        }
        for (uint32_t c = 0; c < count; c++) {
            float *out = interleaved ? buffer.floatChannelData[0] + (size_t)done * count + c : buffer.floatChannelData[c] + done;
            for (UInt32 i = 0; i < frames; i++) {
                uint32_t bits = (uint32_t)channels[c][2 * i] << 8 | channels[c][2 * i + 1];
                if (_dsf.lsbFirst) {
                    bits = (uint32_t)__builtin_bitreverse8(channels[c][2 * i]) << 8 | __builtin_bitreverse8(channels[c][2 * i + 1]);
                }
                out[(size_t)i * (interleaved ? count : 1)] = VibeDoPSample(bits, (_dsdPosition + i) & 1);
            }
        }
        // A WavPack file's decode that ended short in this chunk keeps the frames before it.
        UInt32 kept = (UInt32)MIN((SInt64)frames, MAX(0, _dsdBytesEnd / 2 - _dsdPosition));
        done += kept;
        _dsdPosition += kept;
    }
    buffer.frameLength = done;
    return [self finishReadFailed:failed error:error];
}

- (void)closeDSD {
    VibeDSDToPCMFree(_dsd);
    _dsd = NULL;
    free(_dsdBytes);
    _dsdBytes = NULL;
    free(_dsdSpan);
    _dsdSpan = NULL;
    VibeDSTFree(_dst);
    _dst = NULL;
    free(_dsdFrame);
    free(_dsdPacked);
    _dsdFrame = _dsdPacked = NULL;
    free(_dffFrames);
    _dffFrames = NULL;
    free(_sacd);
    _sacd = NULL;
}

// A channel's bytes in 1/75 s.
- (size_t)dsdFrameBytes {
    return _dsf.sampleRate / 75 / 8;
}

// DST frame `frame` of a DSDIFF file into _dsdPacked: its size, 0 for one the
// file lacks or that is larger than plain DSD, or -1 for a failed read. The
// chunks are walked in order, since only their headers say where the next is.
- (ssize_t)readDFFFrame:(uint32_t)frame {
    uint64_t data = 0, next = 0;
    uint32_t size = 0;
    if (_dffFramesKnown == 0) {
        _dffFrames[0] = _dff.dataOffset;
    }
    for (uint32_t at = MIN(frame, _dffFramesKnown);; at++) {
        if (!VibeDFFNextFrame(&_dff, VibeDSFHandleRead, (__bridge void *)self, _dffFrames[at], &data, &size, &next)) {
            return _waitError || _streamReadFailed ? -1 : 0;
        }
        _dffFrames[at + 1] = next;
        _dffFramesKnown = MAX(_dffFramesKnown, at + 1);
        if (at == frame) {
            break;
        }
    }
    if (size > self.dsdFrameBytes * _dsf.channels + 1) {
        return 0;
    }
    return VibeDSFHandleRead((__bridge void *)self, data, _dsdPacked, size) == (ssize_t)size ? (ssize_t)size : -1;
}

// Holds frame `frame` in _dsdFrame. One the file lacks or damaged is silence.
// NO for a failed read.
- (BOOL)holdDSDFrame:(uint32_t)frame {
    if (_dsdFrameHeld == frame) {
        return YES;
    }
    size_t whole = self.dsdFrameBytes * _dsf.channels;
    ssize_t size = _sacd ? VibeSACDReadFrame(_sacd, VibeDSFHandleRead, (__bridge void *)self, frame, _dsdPacked)
                         : [self readDFFFrame:frame];
    if (size < 0) {
        return NO;
    }
    _dsdFrameHeld = frame;
    if (_dst ? VibeDSTDecodeFrame(_dst, _dsdPacked, (size_t)size, _dsdFrame) : (size_t)size == whole) {
        if (!_dst) {
            memcpy(_dsdFrame, _dsdPacked, whole);
        }
    }
    else {
        memset(_dsdFrame, kVibeDSDSilence, whole);
    }
    return YES;
}

// A channel's bytes from `first`, from a source with a byte of each channel in
// turn: a DSDIFF file's data, or its frames or an SACD's. Silence outside it.
- (BOOL)readInterleavedDSDBytes:(uint8_t *const *)channels from:(SInt64)first count:(size_t)bytes {
    const uint32_t count = _dsf.channels;
    if (count == 0) return NO;  // the parsers refuse it, which the analyzer cannot see
    const SInt64 end = VibeDSDBytes(&_dsf), frameBytes = (SInt64)self.dsdFrameBytes;
    BOOL framed = _dsdFrame != NULL;
    for (size_t done = 0; done < bytes; ) {
        SInt64 at = first + (SInt64)done;
        size_t left = bytes - done;
        if (at < 0 || at >= end) {
            size_t silent = at < 0 ? MIN(left, (size_t)-at) : left;
            for (uint32_t c = 0; c < count; c++) {
                memset(channels[c] + done, kVibeDSDSilence, silent);
            }
            done += silent;
            continue;
        }
        size_t span = MIN(left, (size_t)(end - at));
        const uint8_t *source = _dsdSpan;
        if (framed) {
            size_t inside = (size_t)(at % frameBytes);
            span = MIN(span, (size_t)frameBytes - inside);
            if (![self holdDSDFrame:(uint32_t)(at / frameBytes)]) {
                return NO;
            }
            source = _dsdFrame + inside * count;
        }
        else {
            span = MIN(span, _dsdSpanBytes / count);
            if (VibeDSFHandleRead((__bridge void *)self, _dff.dataOffset + (uint64_t)at * count, _dsdSpan, span * count)
                    != (ssize_t)(span * count)) {
                return NO;
            }
        }
        for (uint32_t c = 0; c < count; c++) {
            uint8_t *out = channels[c] + done;
            for (size_t i = 0; i < span; i++) {
                out[i] = source[i * count + c];
            }
        }
        done += span;
    }
    return YES;
}

// The converter starts over, and the next read feeds it from the lead before
// `frame`, whose outputs it drops. So the reads from `frame` on are what a
// read from the start gives there, sample for sample.
- (void)restartDSDAtFrame:(SInt64)frame {
    _dsdLead = nil;
    _dsdLookahead = nil;
    VibeDSDToPCMReset(_dsd);
    _dsdPosition = frame;
    _dsdRestarted = YES;
}

// Lands at the end for a target past it, where reads return nothing. A
// WavPack file's decode moves to the lead's first byte now, so a seek that
// fails fails here, as its PCM seek does.
- (BOOL)seekDSDToFrame:(AVAudioFramePosition)frame error:(NSError **)error {
    SInt64 target = MIN(MAX(0, frame), _length);
    [self restartDSDAtFrame:target];
    BOOL landed = !_wavpack || [self seekWavPackDSDToByte:MAX(0, target - (_dop ? 0 : kVibeDSDToPCMLeadFrames)) * self.dsdBytesPerFrame];
    if (!landed && !_waitError && error) {
        *error = VibeSeekError(_url, kAudioFilePositionError);
    }
    return [self reportWaitFault:error] && landed;
}

// Replace just the part of the read that overlaps the adjacent track.
static void VibeCopyDSDEdge(NSData *edge, SInt64 start, SInt64 first, size_t bytes,
                            uint8_t *const *channels, UInt32 count) {
    size_t span = edge.length / count;
    SInt64 from = MAX(first, start), to = MIN(first + (SInt64)bytes, start + (SInt64)span);
    if (to <= from) return;
    for (UInt32 c = 0; c < count; c++) {
        memcpy(channels[c] + (from - first), (const uint8_t *)edge.bytes + c * span + (from - start), to - from);
    }
}

- (BOOL)readDSDBytes:(uint8_t *const *)channels from:(SInt64)first count:(size_t)bytes {
    BOOL read = _wavpack ? [self readWavPackDSDBytes:channels from:first count:bytes]
            : _dff.dataOffset || _sacd ? [self readInterleavedDSDBytes:channels from:first count:bytes]
            : VibeDSFReadChannels(&_dsf, VibeDSFHandleRead, (__bridge void *)self, first, bytes, channels,
                                  _dsdSpan, _dsdSpanBytes);
    if (!read) return NO;
    if (first < 0 && _dsdLead) {
        VibeCopyDSDEdge(_dsdLead, -(SInt64)(_dsdLead.length / _dsf.channels), first, bytes, channels, _dsf.channels);
    }
    if (_dsdLookahead) {
        VibeCopyDSDEdge(_dsdLookahead, _length * VibeDSDToPCMBytesPerFrame(_dsd), first, bytes, channels, _dsf.channels);
    }
    return YES;
}

// Feeds the converter `frames` frames from frame `feed`, writing each
// channel's output at `planes`, a channel to each or interleaved. Every
// channel's bytes are read before any is converted, so a failed read, NO,
// leaves the converter as it was.
- (BOOL)feedDSDFrames:(UInt32)frames from:(SInt64)feed into:(float *const *)planes interleaved:(BOOL)interleaved {
    unsigned perFrame = VibeDSDToPCMBytesPerFrame(_dsd);
    size_t bytes = (size_t)frames * perFrame;
    uint32_t count = _dsf.channels;
    uint8_t *channels[kVibeDSFMaxChannels];
    for (uint32_t c = 0; c < count; c++) {
        channels[c] = _dsdBytes + c * bytes;
    }
    if (![self readDSDBytes:channels from:feed * perFrame count:bytes]) {
        return NO;
    }
    for (uint32_t c = 0; c < count; c++) {
        float *out = interleaved ? planes[0] + c : planes[c];
        VibeDSDToPCMProcess(_dsd, c, channels[c], frames, out, interleaved ? count : 1);
    }
    return YES;
}

// Reads stop at the length, or where a WavPack file's decode ended short
// (_dsdBytesEnd), which a feed can find. Its last frames before that read the
// bytes after it as silence.
- (BOOL)readDSDIntoBuffer:(AVAudioPCMBuffer *)buffer frameCount:(AVAudioFrameCount)wanted error:(NSError **)error {
    if (_dop) {
        return [self readDoPIntoBuffer:buffer frameCount:wanted error:error];
    }
    enum { kDropped = kVibeDSDToPCMLeadFrames + kVibeDSDToPCMDelayFrames };
    BOOL interleaved = _processingFormat.isInterleaved;
    UInt32 channels = _dsf.channels;
    unsigned perFrame = VibeDSDToPCMBytesPerFrame(_dsd);
    float *const *planes = buffer.floatChannelData;
    // The length, or where a WavPack file's decode ended short, which a feed
    // can move. _dsdBytesEnd holds the length's bytes, or fewer.
    SInt64 end = _dsdBytesEnd / perFrame;
    AVAudioFrameCount done = 0;
    BOOL failed = NO;
    // After a restart, the lead's outputs go to a scratch buffer. Then the
    // feed runs kVibeDSDToPCMDelayFrames ahead of the frame delivered.
    if (_dsdRestarted && wanted > 0 && _dsdPosition < end) {
        float scratch[kDropped * kVibeDSFMaxChannels];
        float *scratchPlanes[1] = {scratch};
        failed = ![self feedDSDFrames:kDropped from:_dsdPosition - kVibeDSDToPCMLeadFrames into:scratchPlanes interleaved:YES];
        _dsdRestarted = failed;
        end = _dsdBytesEnd / perFrame;
    }
    while (!failed) {
        SInt64 left = MIN((SInt64)(wanted - done), end - _dsdPosition);
        if (left <= 0) {
            break;
        }
        UInt32 frames = (UInt32)MIN(left, (SInt64)kVibeDSDChunkFrames);
        float *at[kVibeDSFMaxChannels];
        for (UInt32 c = 0; c < (interleaved ? 1 : channels); c++) {
            at[c] = planes[c] + (size_t)done * (interleaved ? channels : 1);
        }
        failed = ![self feedDSDFrames:frames from:_dsdPosition + kVibeDSDToPCMDelayFrames into:at interleaved:interleaved];
        if (!failed) {
            // A decode that ended short in this chunk keeps the frames before it.
            end = _dsdBytesEnd / perFrame;
            UInt32 kept = (UInt32)MIN((SInt64)frames, MAX(0, end - _dsdPosition));
            done += kept;
            _dsdPosition += kept;
        }
    }
    buffer.frameLength = done;
    return [self finishReadFailed:failed error:error];
}

@end

@implementation AudioFileHandle (DSDSplice)

- (AVAudioFramePosition)dsdSpliceFrameBeforeEnd:(AVAudioFramePosition)end {
    if (_dop || (end > 0 && end < _length)) return -1; // DoP has no filter to carry over
    return _dsd ? MAX(0, _length - kVibeDSDToPCMDelayFrames) : -1;
}

- (NSData *)dsdEdgeFromFrame:(SInt64)frame count:(UInt32)frames forFile:(AudioFileHandle *)other {
    unsigned perFrame = VibeDSDToPCMBytesPerFrame(_dsd);
    size_t bytes = frames * perFrame;
    size_t totalBytes = _dsf.channels * bytes;
    NSMutableData *edge = [NSMutableData dataWithLength:totalBytes];
    uint8_t *channels[kVibeDSFMaxChannels];
    uint8_t *data = edge.mutableBytes;
    for (UInt32 c = 0; c < _dsf.channels; c++) channels[c] = data + c * bytes;
    if (![self readDSDBytes:channels from:frame * perFrame count:bytes]) return nil;
    if (_dsf.lsbFirst != other->_dsf.lsbFirst) {
        for (size_t i = 0; i < totalBytes; i++) data[i] = __builtin_bitreverse8(data[i]);
    }
    return edge;
}

- (BOOL)prepareDSDSpliceToFile:(AudioFileHandle *)next {
    if (self == next || !_dsd || !next->_dsd || _dop || next->_dop || _dsf.sampleRate != next->_dsf.sampleRate
            || _dsf.channels != next->_dsf.channels || _length == 0 || next.length == 0
            || (_dsdPosition > [self dsdSpliceFrameBeforeEnd:0] && !_dsdRestarted)) return NO;
    if (![next seekToFrame:0 error:NULL]) return NO;
    NSData *head = [next dsdEdgeFromFrame:0 count:kVibeDSDToPCMDelayFrames forFile:self];
    if (!head) return NO;
    NSData *tail = [self dsdEdgeFromFrame:_length - kVibeDSDToPCMLeadFrames count:kVibeDSDToPCMLeadFrames forFile:next];
    if (!tail || _dsdBytesEnd / VibeDSDToPCMBytesPerFrame(_dsd) < _length) return NO;
    next->_dsdLead = tail;
    _dsdLookahead = head;
    return YES;
}

@end
