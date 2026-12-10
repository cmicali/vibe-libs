//
//  AudioWaveformObserver.m
//  vibe-libs
//

#import "AudioWaveformObserver.h"

@implementation AudioWaveformDecodeStart

- (instancetype)initWithLeadingFrames:(int64_t)leadingFrames
                    headerFrameLength:(uint32_t)headerFrameLength
                   headerFrameEncoder:(NSString *)headerFrameEncoder {
    self = [super init];
    if (self) {
        _leadingFrames = leadingFrames;
        _headerFrameLength = headerFrameLength;
        _headerFrameEncoder = [headerFrameEncoder copy];
    }
    return self;
}

@end

@implementation AudioWaveformObserver {
    AudioWaveformStartSinkFactory _sinkFactory;
}

- (instancetype)initWithIdentifier:(NSString *)identifier sinkFactory:(AudioWaveformSinkFactory)sinkFactory {
    return [self initWithIdentifier:identifier filesResult:YES sinkFactory:sinkFactory];
}

- (instancetype)initWithIdentifier:(NSString *)identifier
                       filesResult:(BOOL)filesResult
                       sinkFactory:(AudioWaveformSinkFactory)sinkFactory {
    AudioWaveformSinkFactory factory = [sinkFactory copy];
    return [self initWithIdentifier:identifier
                        filesResult:filesResult
                   startSinkFactory:^id<AudioWaveformSink>(double sampleRate, NSRange window, AudioWaveformDecodeStart *start) {
                       return factory(sampleRate, window);
                   }];
}

- (instancetype)initWithIdentifier:(NSString *)identifier
                       filesResult:(BOOL)filesResult
                  startSinkFactory:(AudioWaveformStartSinkFactory)sinkFactory {
    self = [super init];
    if (self) {
        _identifier = [identifier copy];
        _filesResult = filesResult;
        _sinkFactory = [sinkFactory copy];
    }
    return self;
}

- (id<AudioWaveformSink>)sinkForSampleRate:(double)sampleRate window:(NSRange)window start:(AudioWaveformDecodeStart *)start {
    return _sinkFactory(sampleRate, window, start);
}

- (id<AudioWaveformSink>)sinkForSampleRate:(double)sampleRate window:(NSRange)window {
    AudioWaveformDecodeStart *start = [[AudioWaveformDecodeStart alloc] initWithLeadingFrames:0
                                                                            headerFrameLength:0
                                                                           headerFrameEncoder:nil];
    return [self sinkForSampleRate:sampleRate window:window start:start];
}

@end
