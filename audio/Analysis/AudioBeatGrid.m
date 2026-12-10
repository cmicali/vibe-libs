//
//  AudioBeatGrid.m
//  vibe-libs
//

#import "AudioBeatGrid.h"
#include <math.h>

static NSString *const kVersionKey = @"version";
static NSString *const kAnchorsKey = @"anchors";
static NSString *const kFinalTempoKey = @"finalTempo";
static NSString *const kConfidenceKey = @"confidence";
static NSString *const kBarConfidenceKey = @"barConfidence";
static NSString *const kTimeKey = @"time";
static NSString *const kBeatKey = @"beat";
static NSString *const kBarBeatKey = @"barBeat";
static NSString *const kBeatsPerBarKey = @"beatsPerBar";

// Raise it when the property list changes, so an older reader refuses a newer
// grid rather than misreading it.
static const NSInteger kPropertyListVersion = 1;

@implementation AudioBeatGridAnchor

- (nullable instancetype)initWithTime:(double)time
                                 beat:(NSInteger)beat
                              barBeat:(NSInteger)barBeat
                          beatsPerBar:(NSInteger)beatsPerBar {
    if (!isfinite(time) || beatsPerBar < 1 || barBeat < 0 || barBeat >= beatsPerBar) {
        return nil;
    }
    self = [super init];
    if (self) {
        _time = time;
        _beat = beat;
        _barBeat = barBeat;
        _beatsPerBar = beatsPerBar;
    }
    return self;
}

- (id)copyWithZone:(nullable NSZone *)zone {
    return self;
}

- (BOOL)isEqual:(id)object {
    if (![object isKindOfClass:[AudioBeatGridAnchor class]]) {
        return NO;
    }
    AudioBeatGridAnchor *other = object;
    return other.time == _time && other.beat == _beat && other.barBeat == _barBeat
        && other.beatsPerBar == _beatsPerBar;
}

- (NSUInteger)hash {
    return (NSUInteger)_beat ^ @(_time).hash;
}

- (NSString *)description {
    return [NSString stringWithFormat:@"<beat %ld at %.6f s, %ld of %ld>", (long)_beat, _time, (long)_barBeat,
                                      (long)_beatsPerBar];
}

@end

@implementation AudioBeatGrid

- (nullable instancetype)initWithAnchors:(NSArray<AudioBeatGridAnchor *> *)anchors
                              finalTempo:(double)finalTempo
                              confidence:(double)confidence
                           barConfidence:(double)barConfidence {
    if (anchors.count == 0 || !isfinite(finalTempo) || finalTempo <= 0 || !(confidence >= 0 && confidence <= 1)
        || !(barConfidence >= 0 && barConfidence <= 1)) {
        return nil;
    }
    for (NSUInteger i = 1; i < anchors.count; i++) {
        if (anchors[i].beat <= anchors[i - 1].beat || anchors[i].time <= anchors[i - 1].time) {
            return nil;
        }
    }
    self = [super init];
    if (self) {
        _anchors = [anchors copy];
        _finalTempo = finalTempo;
        _confidence = confidence;
        _barConfidence = barConfidence;
    }
    return self;
}

// A whole number a double holds exactly, so a beat's difference can't
// overflow. False for a fraction, NaN, or anything larger.
static BOOL VibeWholeNumber(NSNumber *number, NSInteger *value) {
    const double d = number.doubleValue;
    if (!(fabs(d) <= 9007199254740992.0) || d != floor(d)) {
        return NO;
    }
    *value = (NSInteger)d;
    return YES;
}

- (nullable instancetype)initWithPropertyList:(id)propertyList {
    if (![propertyList isKindOfClass:[NSDictionary class]]) {
        return nil;
    }
    NSDictionary *plist = propertyList;
    NSNumber *version = plist[kVersionKey];
    NSArray *anchorList = plist[kAnchorsKey];
    NSNumber *finalTempo = plist[kFinalTempoKey];
    NSNumber *confidence = plist[kConfidenceKey];
    NSNumber *barConfidence = plist[kBarConfidenceKey];
    if (![version isKindOfClass:[NSNumber class]] || version.doubleValue != kPropertyListVersion
        || ![anchorList isKindOfClass:[NSArray class]] || ![finalTempo isKindOfClass:[NSNumber class]]
        || ![confidence isKindOfClass:[NSNumber class]] || ![barConfidence isKindOfClass:[NSNumber class]]) {
        return nil;
    }
    NSMutableArray<AudioBeatGridAnchor *> *anchors = [NSMutableArray arrayWithCapacity:anchorList.count];
    for (NSDictionary *entry in anchorList) {
        if (![entry isKindOfClass:[NSDictionary class]]) {
            return nil;
        }
        NSNumber *time = entry[kTimeKey], *beat = entry[kBeatKey];
        NSNumber *barBeat = entry[kBarBeatKey], *beatsPerBar = entry[kBeatsPerBarKey];
        if (![time isKindOfClass:[NSNumber class]] || ![beat isKindOfClass:[NSNumber class]]
            || ![barBeat isKindOfClass:[NSNumber class]] || ![beatsPerBar isKindOfClass:[NSNumber class]]) {
            return nil;
        }
        NSInteger beatValue, barBeatValue, beatsPerBarValue;
        if (!VibeWholeNumber(beat, &beatValue) || !VibeWholeNumber(barBeat, &barBeatValue)
            || !VibeWholeNumber(beatsPerBar, &beatsPerBarValue)) {
            return nil;
        }
        AudioBeatGridAnchor *anchor = [[AudioBeatGridAnchor alloc] initWithTime:time.doubleValue
                                                                           beat:beatValue
                                                                        barBeat:barBeatValue
                                                                    beatsPerBar:beatsPerBarValue];
        if (!anchor) {
            return nil;
        }
        [anchors addObject:anchor];
    }
    return [self initWithAnchors:anchors
                      finalTempo:finalTempo.doubleValue
                      confidence:confidence.doubleValue
                   barConfidence:barConfidence.doubleValue];
}

- (id)copyWithZone:(nullable NSZone *)zone {
    return self;
}

- (BOOL)isEqual:(id)object {
    if (![object isKindOfClass:[AudioBeatGrid class]]) {
        return NO;
    }
    AudioBeatGrid *other = object;
    return [other.anchors isEqualToArray:_anchors] && other.finalTempo == _finalTempo
        && other.confidence == _confidence && other.barConfidence == _barConfidence;
}

- (NSUInteger)hash {
    return _anchors.firstObject.hash ^ @(_finalTempo).hash;
}

- (NSString *)description {
    return [NSString stringWithFormat:@"<%@: %.4f BPM, confidence %.2f, bar %.2f, %@>", self.class, _finalTempo,
                                      _confidence, _barConfidence, _anchors];
}

// The anchor a beat counts from: the last at or before it, or the first.
- (NSUInteger)anchorIndexForBeat:(NSInteger)beat {
    NSUInteger lo = 0, hi = _anchors.count;
    while (hi - lo > 1) {
        NSUInteger mid = (lo + hi) / 2;
        if (_anchors[mid].beat <= beat) {
            lo = mid;
        } else {
            hi = mid;
        }
    }
    return lo;
}

// The anchor a time counts from: the last at or before it, or the first.
- (NSUInteger)anchorIndexForTime:(double)time {
    NSUInteger lo = 0, hi = _anchors.count;
    while (hi - lo > 1) {
        NSUInteger mid = (lo + hi) / 2;
        if (_anchors[mid].time <= time) {
            lo = mid;
        } else {
            hi = mid;
        }
    }
    return lo;
}

// The seconds a beat lasts in the stretch that starts at anchor i.
- (double)periodFromAnchor:(NSUInteger)i {
    if (i + 1 >= _anchors.count) {
        return 60.0 / _finalTempo;
    }
    AudioBeatGridAnchor *a = _anchors[i], *b = _anchors[i + 1];
    return (b.time - a.time) / (double)(b.beat - a.beat);
}

- (double)timeOfBeat:(NSInteger)beat {
    NSUInteger i = [self anchorIndexForBeat:beat];
    AudioBeatGridAnchor *anchor = _anchors[i];
    return anchor.time + (double)(beat - anchor.beat) * [self periodFromAnchor:i];
}

- (double)beatAtTime:(double)time {
    NSUInteger i = [self anchorIndexForTime:time];
    AudioBeatGridAnchor *anchor = _anchors[i];
    return (double)anchor.beat + (time - anchor.time) / [self periodFromAnchor:i];
}

- (NSInteger)barBeatOfBeat:(NSInteger)beat {
    AudioBeatGridAnchor *anchor = _anchors[[self anchorIndexForBeat:beat]];
    NSInteger count = (beat - anchor.beat + anchor.barBeat) % anchor.beatsPerBar;
    return count < 0 ? count + anchor.beatsPerBar : count;
}

- (NSDictionary<NSString *, id> *)propertyList {
    NSMutableArray *anchors = [NSMutableArray arrayWithCapacity:_anchors.count];
    for (AudioBeatGridAnchor *anchor in _anchors) {
        [anchors addObject:@{
            kTimeKey : @(anchor.time),
            kBeatKey : @(anchor.beat),
            kBarBeatKey : @(anchor.barBeat),
            kBeatsPerBarKey : @(anchor.beatsPerBar),
        }];
    }
    return @{
        kVersionKey : @(kPropertyListVersion),
        kAnchorsKey : anchors,
        kFinalTempoKey : @(_finalTempo),
        kConfidenceKey : @(_confidence),
        kBarConfidenceKey : @(_barConfidence),
    };
}

@end
