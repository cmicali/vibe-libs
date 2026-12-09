//
//  VibeWaveformColumns.mm
//  vibe-libs
//

#import "VibeWaveformColumns.h"

#include "WaveformColumns.hpp"

#include <algorithm>
#include <cmath>
#include <cstring>
#include <memory>

// The property list's version. A reader refuses another.
static const NSInteger kVibeWaveformColumnsFormat = 1;

@implementation VibeWaveformColumnBand

+ (instancetype)bandFrom:(double)lowHz to:(double)highHz {
    return [self bandFrom:lowHz to:highHz order:1];
}

+ (instancetype)bandFrom:(double)lowHz to:(double)highHz order:(NSUInteger)order {
    VibeWaveformColumnBand *band = [super new];
    band->_lowHz = lowHz;
    band->_highHz = highHz;
    band->_order = MAX(order, (NSUInteger)1);
    return band;
}

@end

@implementation VibeWaveformColumns {
    wavecore::ColumnPlanes _planes;
    std::vector<NSUInteger> _setBounds;
    @package
    BOOL _hasLowPass;
}

- (instancetype)initWithPlanes:(wavecore::ColumnPlanes &&)planes
              columnsPerSecond:(NSUInteger)columnsPerSecond
                    sampleRate:(double)sampleRate
                     setBounds:(std::vector<NSUInteger>)setBounds {
    self = [super init];
    if (self) {
        _planes = std::move(planes);
        _columnsPerSecond = columnsPerSecond;
        _sampleRate = sampleRate;
        _setBounds = std::move(setBounds);
    }
    return self;
}

- (NSUInteger)firstColumn {
    return (NSUInteger)_planes.first;
}

- (NSUInteger)count {
    return _planes.count();
}

- (NSUInteger)bandSetCount {
    return _setBounds.size() - 1;
}

- (NSUInteger)bandCountInSet:(NSUInteger)set {
    NSParameterAssert(set + 1 < _setBounds.size());
    return _setBounds[set + 1] - _setBounds[set];
}

- (const uint32_t *)frames {
    return _planes.frames.data();
}

- (const float *)mixHigh {
    return _planes.mixHigh.data();
}

- (const float *)mixLow {
    return _planes.mixLow.data();
}

- (const float *)lowPass {
    return _hasLowPass ? _planes.lowPass.data() : nullptr;
}

- (const wavecore::ColumnPlanes::Band &)band:(NSUInteger)band inSet:(NSUInteger)set {
    NSParameterAssert(band < [self bandCountInSet:set]);
    return _planes.bands[_setBounds[set] + band];
}

- (const float *)peakOfBand:(NSUInteger)band inSet:(NSUInteger)set {
    return [self band:band inSet:set].peak.data();
}

- (const float *)meanOfBand:(NSUInteger)band inSet:(NSUInteger)set {
    return [self band:band inSet:set].mean.data();
}

- (const float *)leadOfBand:(NSUInteger)band inSet:(NSUInteger)set {
    return [self band:band inSet:set].lead.data();
}

#pragma mark - The property list

template <typename T>
static NSData *PlaneData(const std::vector<T> &plane) {
    return [NSData dataWithBytes:plane.data() length:plane.size() * sizeof(T)];
}

template <typename T>
static BOOL ReadPlane(id data, size_t count, std::vector<T> &plane) {
    // Compared by division, so a huge count can't wrap the product.
    if (![data isKindOfClass:NSData.class] || [(NSData *)data length] % sizeof(T) != 0
            || [(NSData *)data length] / sizeof(T) != count) {
        return NO;
    }
    plane.resize(count);
    memcpy(plane.data(), [(NSData *)data bytes], count * sizeof(T));
    return YES;
}

- (NSDictionary<NSString *, id> *)propertyList {
    NSMutableArray *sets = [NSMutableArray arrayWithCapacity:self.bandSetCount];
    for (NSUInteger set = 0; set < self.bandSetCount; set++) {
        NSMutableArray *bands = [NSMutableArray array];
        for (NSUInteger b = 0; b < [self bandCountInSet:set]; b++) {
            const wavecore::ColumnPlanes::Band &band = [self band:b inSet:set];
            [bands addObject:@{@"peak": PlaneData(band.peak), @"mean": PlaneData(band.mean),
                               @"lead": PlaneData(band.lead)}];
        }
        [sets addObject:bands];
    }
    NSMutableDictionary *list = [@{
        @"format": @(kVibeWaveformColumnsFormat),
        @"first": @(_planes.first),
        @"count": @(_planes.count()),
        @"columnsPerSecond": @(_columnsPerSecond),
        @"sampleRate": @(_sampleRate),
        @"frames": PlaneData(_planes.frames),
        @"mixHigh": PlaneData(_planes.mixHigh),
        @"mixLow": PlaneData(_planes.mixLow),
        @"sets": sets,
    } mutableCopy];
    if (_hasLowPass) {
        list[@"lowPass"] = PlaneData(_planes.lowPass);
    }
    return list;
}

- (instancetype)initWithPropertyList:(NSDictionary<NSString *, id> *)list {
    NSNumber *format = list[@"format"], *first = list[@"first"], *count = list[@"count"];
    NSNumber *rate = list[@"columnsPerSecond"], *sampleRate = list[@"sampleRate"];
    NSArray *sets = list[@"sets"];
    if (![format isKindOfClass:NSNumber.class] || format.integerValue != kVibeWaveformColumnsFormat
            || ![first isKindOfClass:NSNumber.class] || ![count isKindOfClass:NSNumber.class]
            || ![rate isKindOfClass:NSNumber.class] || ![sampleRate isKindOfClass:NSNumber.class]
            || ![sets isKindOfClass:NSArray.class]) {
        return nil;
    }
    const size_t n = count.unsignedLongLongValue;
    wavecore::ColumnPlanes planes;
    planes.first = first.longLongValue;
    if (!ReadPlane(list[@"frames"], n, planes.frames) || !ReadPlane(list[@"mixHigh"], n, planes.mixHigh)
            || !ReadPlane(list[@"mixLow"], n, planes.mixLow)) {
        return nil;
    }
    BOOL hasLowPass = list[@"lowPass"] != nil;
    if (hasLowPass && !ReadPlane(list[@"lowPass"], n, planes.lowPass)) {
        return nil;
    }
    std::vector<NSUInteger> bounds = {0};
    for (NSArray *set in sets) {
        if (![set isKindOfClass:NSArray.class]) {
            return nil;
        }
        for (NSDictionary *band in set) {
            wavecore::ColumnPlanes::Band plane;
            if (![band isKindOfClass:NSDictionary.class] || !ReadPlane(band[@"peak"], n, plane.peak)
                    || !ReadPlane(band[@"mean"], n, plane.mean) || !ReadPlane(band[@"lead"], n, plane.lead)) {
                return nil;
            }
            planes.bands.push_back(std::move(plane));
        }
        bounds.push_back(planes.bands.size());
    }
    self = [self initWithPlanes:std::move(planes) columnsPerSecond:rate.unsignedIntegerValue
                     sampleRate:sampleRate.doubleValue setBounds:bounds];
    if (self) {
        _hasLowPass = hasLowPass;
    }
    return self;
}

@end

@implementation VibeWaveformColumnBuilder {
    std::unique_ptr<wavecore::ColumnBuilder> _builder;
    NSUInteger _columnsPerSecond;
    double _sampleRate;
    BOOL _hasLowPass;
    std::vector<NSUInteger> _setBounds;
}

- (instancetype)initWithSampleRate:(double)sampleRate
                  columnsPerSecond:(NSUInteger)columnsPerSecond
                         lowPassHz:(double)lowPassHz
                          bandSets:(NSArray<NSArray<VibeWaveformColumnBand *> *> *)bandSets {
    self = [super init];
    if (self) {
        wavecore::ColumnSpec spec;
        spec.columnsPerSecond = (uint32_t)MIN(columnsPerSecond, (NSUInteger)UINT32_MAX);
        spec.lowPassHz = lowPassHz;
        _setBounds.push_back(0);
        for (NSArray<VibeWaveformColumnBand *> *set in bandSets) {
            wavecore::ColumnBandSet bands;
            for (VibeWaveformColumnBand *band in set) {
                bands.push_back({band.lowHz, band.highHz, (int)band.order});
            }
            spec.bandSets.push_back(bands);
            _setBounds.push_back(_setBounds.back() + set.count);
        }
        _builder = std::make_unique<wavecore::ColumnBuilder>(spec, sampleRate);
        _sampleRate = (double)std::max<long long>(1, std::llround(sampleRate));
        _columnsPerSecond = (NSUInteger)std::clamp<long long>((long long)columnsPerSecond, 1, (long long)_sampleRate);
        _hasLowPass = lowPassHz > 0 && lowPassHz < _sampleRate / 2;
    }
    return self;
}

- (void)appendMonoSamples:(const float *)samples frameCount:(NSUInteger)frameCount {
    _builder->append(samples, frameCount);
}

- (VibeWaveformColumns *)columnsOf:(wavecore::ColumnPlanes &&)planes {
    VibeWaveformColumns *columns = [[VibeWaveformColumns alloc] initWithPlanes:std::move(planes)
                                                              columnsPerSecond:_columnsPerSecond
                                                                    sampleRate:_sampleRate
                                                                     setBounds:_setBounds];
    columns->_hasLowPass = _hasLowPass;
    return columns;
}

- (VibeWaveformColumns *)takeColumns {
    return [self columnsOf:_builder->take()];
}

- (VibeWaveformColumns *)finish {
    return [self columnsOf:_builder->finish()];
}

@end
