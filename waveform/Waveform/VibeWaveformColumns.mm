//
//  VibeWaveformColumns.mm
//  vibe-libs
//

#import "VibeWaveformColumns.h"

#include "WaveformColumns.hpp"

#include <memory>

@implementation VibeWaveformColumnBand

+ (instancetype)bandFrom:(double)lowHz to:(double)highHz {
    return [self bandFrom:lowHz to:highHz order:1];
}

+ (instancetype)bandFrom:(double)lowHz to:(double)highHz order:(NSUInteger)order {
    VibeWaveformColumnBand *band = [super new];
    band->_lowHz = lowHz;
    band->_highHz = highHz;
    band->_order = order;
    return band;
}

@end

@implementation VibeWaveformColumns {
    wavecore::ColumnPlanes _planes;
    // Where each set's bands start in the planes, and where the last ends.
    std::vector<NSUInteger> _setBounds;
    BOOL _hasLowPass;
}

- (instancetype)initWithPlanes:(wavecore::ColumnPlanes &&)planes
                       builder:(const wavecore::ColumnBuilder &)builder
                     setBounds:(const std::vector<NSUInteger> &)setBounds {
    self = [super init];
    if (self) {
        _planes = std::move(planes);
        _columnsPerSecond = builder.columnsPerSecond();
        _sampleRate = (double)builder.sampleRate();
        _hasLowPass = builder.hasLowPass();
        _setBounds = setBounds;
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

- (const float *)leadOfBand:(NSUInteger)band inSet:(NSUInteger)set {
    return [self band:band inSet:set].lead.data();
}

@end

@implementation VibeWaveformColumnBuilder {
    std::unique_ptr<wavecore::ColumnBuilder> _builder;
    std::vector<NSUInteger> _setBounds;
}

- (instancetype)initWithSampleRate:(double)sampleRate
                  columnsPerSecond:(NSUInteger)columnsPerSecond
                         lowPassHz:(double)lowPassHz
                          bandSets:(NSArray<NSArray<VibeWaveformColumnBand *> *> *)bandSets {
    return [self initWithSampleRate:sampleRate
                   columnsPerSecond:columnsPerSecond
                          lowPassHz:lowPassHz
                           bandSets:bandSets
                               lead:VibeWaveformColumnLeadMagnitude
                louderChannelWithin:0];
}

- (instancetype)initWithSampleRate:(double)sampleRate
                  columnsPerSecond:(NSUInteger)columnsPerSecond
                         lowPassHz:(double)lowPassHz
                          bandSets:(NSArray<NSArray<VibeWaveformColumnBand *> *> *)bandSets
                              lead:(VibeWaveformColumnLead)lead
               louderChannelWithin:(float)louderChannelWithin {
    self = [super init];
    if (self) {
        wavecore::ColumnSpec spec;
        spec.columnsPerSecond = (uint32_t)MIN(columnsPerSecond, (NSUInteger)UINT32_MAX);
        spec.lowPassHz = lowPassHz;
        spec.lead = lead == VibeWaveformColumnLeadSignedValue ? wavecore::ColumnLead::SignedValue
                                                              : wavecore::ColumnLead::Magnitude;
        spec.louderChannelWithin = louderChannelWithin;
        _setBounds.push_back(0);
        for (NSArray<VibeWaveformColumnBand *> *set in bandSets) {
            wavecore::ColumnBandSet bands;
            for (VibeWaveformColumnBand *band in set) {
                bands.push_back({band.lowHz, band.highHz, (int)MIN(band.order, (NSUInteger)INT_MAX)});
            }
            spec.bandSets.push_back(bands);
            _setBounds.push_back(_setBounds.back() + set.count);
        }
        _builder = std::make_unique<wavecore::ColumnBuilder>(spec, sampleRate);
    }
    return self;
}

- (void)appendMonoSamples:(const float *)samples frameCount:(NSUInteger)frameCount {
    _builder->append(samples, frameCount);
}

- (void)appendInterleavedSamples:(const float *)samples
                      frameCount:(NSUInteger)frameCount
                    channelCount:(NSUInteger)channelCount {
    _builder->appendInterleaved(samples, frameCount, (uint32_t)MIN(channelCount, (NSUInteger)UINT32_MAX));
}

- (VibeWaveformColumns *)takeColumns {
    return [[VibeWaveformColumns alloc] initWithPlanes:_builder->take() builder:*_builder setBounds:_setBounds];
}

- (VibeWaveformColumns *)finish {
    return [[VibeWaveformColumns alloc] initWithPlanes:_builder->finish() builder:*_builder setBounds:_setBounds];
}

@end
