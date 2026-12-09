//
//  AudioWaveformObserver.m
//  vibe-libs
//

#import "AudioWaveformObserver.h"

@implementation AudioWaveformObserver {
    AudioWaveformSinkFactory _sinkFactory;
}

- (instancetype)initWithIdentifier:(NSString *)identifier sinkFactory:(AudioWaveformSinkFactory)sinkFactory {
    return [self initWithIdentifier:identifier filesResult:YES sinkFactory:sinkFactory];
}

- (instancetype)initWithIdentifier:(NSString *)identifier
                       filesResult:(BOOL)filesResult
                       sinkFactory:(AudioWaveformSinkFactory)sinkFactory {
    self = [super init];
    if (self) {
        _identifier = [identifier copy];
        _filesResult = filesResult;
        _sinkFactory = [sinkFactory copy];
    }
    return self;
}

- (id<AudioWaveformSink>)sinkForSampleRate:(double)sampleRate window:(NSRange)window {
    return _sinkFactory(sampleRate, window);
}

@end
