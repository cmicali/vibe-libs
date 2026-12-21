//
//  AudioDevice.m
//  vibe-libs
//

#import "AudioDevice.h"
#import <CoreAudio/CoreAudio.h>


@implementation AudioDevice

- (instancetype)initWithName:(NSString *)name
                         uid:(NSString *)uid
                    deviceId:(NSInteger)deviceId
             isSystemDefault:(BOOL)isSystemDefault
               transportType:(UInt32)transportType {
    return [self initWithName:name uid:uid modelUID:@"" deviceId:deviceId
              isSystemDefault:isSystemDefault transportType:transportType];
}

- (instancetype)initWithName:(NSString *)name
                         uid:(NSString *)uid
                    modelUID:(NSString *)modelUID
                    deviceId:(NSInteger)deviceId
             isSystemDefault:(BOOL)isSystemDefault
               transportType:(UInt32)transportType {
    return [self initWithName:name uid:uid modelUID:modelUID deviceId:deviceId
              isSystemDefault:isSystemDefault transportType:transportType outputDataSource:0];
}

- (instancetype)initWithName:(NSString *)name
                         uid:(NSString *)uid
                    modelUID:(NSString *)modelUID
                    deviceId:(NSInteger)deviceId
             isSystemDefault:(BOOL)isSystemDefault
               transportType:(UInt32)transportType
            outputDataSource:(UInt32)outputDataSource {
    self = [super init];
    if (self) {
        _name = [name copy];
        _uid = [uid copy];
        _modelUID = [modelUID copy] ?: @"";
        _deviceId = deviceId;
        _isSystemDefault = isSystemDefault;
        _transportType = transportType;
        _outputDataSource = outputDataSource;
    }
    return self;
}

- (BOOL)isBuiltInSpeaker {
    return _transportType == kAudioDeviceTransportTypeBuiltIn && _outputDataSource == 'ispk';
}

- (BOOL)isEqual:(id)object {
    if (self == object) return YES;
    if (![object isKindOfClass:[AudioDevice class]]) return NO;
    return self.deviceId == ((AudioDevice *)object).deviceId;
}

- (NSUInteger)hash {
    return (NSUInteger)self.deviceId;
}

@end
