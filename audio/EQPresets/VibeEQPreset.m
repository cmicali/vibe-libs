//
//  VibeEQPreset.m
//  vibe-libs
//

#import "VibeEQPreset.h"

static NSString *const kIdentifierKey = @"identifier";
static NSString *const kNameKey = @"name";
static NSString *const kKindKey = @"kind";
static NSString *const kSourceKey = @"source";
static NSString *const kBandsKey = @"bands";
static NSString *const kPreampKey = @"preampDB";

static NSString *const kShapeKey = @"filterOptions";
static const VibeEQOptions kShapeMask = VibeEQAdaptiveQ | VibeEQNaturalTreble;

@implementation VibeEQPreset {
    VibeEQOptions _shape;
}

- (instancetype)initWithIdentifier:(NSString *)identifier
                              name:(NSString *)name
                              kind:(VibeEQPresetKind)kind
                            source:(NSString *)source
                             bands:(NSArray<VibeEQBand *> *)bands
                          preampDB:(double)preampDB {
    self = [super init];
    if (self) {
        _identifier = [identifier copy];
        _name = [name copy];
        _kind = (kind >= VibeEQPresetKindBuiltIn && kind <= VibeEQPresetKindUser) ? kind : VibeEQPresetKindUser;
        _source = [source copy];
        _bands = bands.count > kVibeListeningMaxBands ? [bands subarrayWithRange:NSMakeRange(0, kVibeListeningMaxBands)]
                                                      : [bands copy];
        _preampDB = isfinite(preampDB) ? MIN(kVibeListeningPreampMaxDB, MAX(kVibeListeningPreampMinDB, preampDB)) : 0;
    }
    return self;
}

// The rate a preset's automatic preamp is saved at. It is fixed, so a preset
// saved while one rate plays is the same as one saved while another does, and
// an exported file doesn't depend on what was playing.
static const double kVibeEQPresetSavedRate = kVibeListeningPreviewRate;

+ (instancetype)presetWithName:(NSString *)name settings:(VibeListeningSettings *)settings {
    double preamp = settings.preampAutomatic ? [settings automaticPreampDBAtRate:kVibeEQPresetSavedRate]
                                             : settings.preampDB;
    VibeEQPreset *preset = [[self alloc] initWithIdentifier:[@"user." stringByAppendingString:NSUUID.UUID.UUIDString]
                                       name:name
                                       kind:VibeEQPresetKindUser
                                     source:nil
                                      bands:settings.bands
                                   preampDB:preamp];
    preset->_shape = settings.eqOptions & kShapeMask;
    return preset;
}

// Manual only when it cuts more than the automatic preamp would, both at the
// rate a preset is saved at and at this one. So a preset saved with the
// automatic preamp stays automatic at every rate. The margin covers a value an
// earlier search saved.
- (BOOL)appliesManualPreampForSettings:(VibeListeningSettings *)settings sampleRate:(double)sampleRate {
    // The automatic preamp is never above 0 dB.
    if (self.preampDB >= 0) {
        return NO;
    }
    double saved = [settings automaticPreampDBAtRate:kVibeEQPresetSavedRate];
    double rate = VibeListeningRateOrPreview(sampleRate);
    double automatic = rate == kVibeEQPresetSavedRate ? saved
                                                      : fmin(saved, [settings automaticPreampDBAtRate:rate]);
    return self.preampDB < automatic - 1e-6;
}

- (BOOL)matchesSettings:(VibeListeningSettings *)settings sampleRate:(double)sampleRate {
    if (self.kind != VibeEQPresetKindBuiltIn && (settings.eqOptions & kShapeMask) != _shape) return NO;
    if (!settings.eqEnabled || ![settings.bands isEqualToArray:self.bands]) {
        return NO;
    }
    // A manual preamp the preset saved matches too, though applying would turn
    // one that cuts less than the automatic preamp back to automatic.
    if (!settings.preampAutomatic && fabs(settings.preampDB - self.preampDB) < 1e-9) {
        return YES;
    }
    if ([self appliesManualPreampForSettings:settings sampleRate:sampleRate]) {
        return NO;
    }
    return settings.preampAutomatic ||
           fabs(settings.preampDB - [settings automaticPreampDBAtRate:sampleRate]) < 1e-9;
}

- (VibeListeningSettings *)applyingToSettings:(VibeListeningSettings *)settings sampleRate:(double)sampleRate {
    VibeMutableListeningSettings *applied = [settings mutableCopy];
    applied.bands = self.bands;
    // Imported curves have no shape options. Keep their specified Q.
    if (self.kind != VibeEQPresetKindBuiltIn) applied.eqOptions = (settings.eqOptions & ~kShapeMask) | _shape;
    applied.eqEnabled = YES;
    BOOL manual = [self appliesManualPreampForSettings:applied sampleRate:sampleRate];
    applied.preampAutomatic = !manual;
    if (manual) {
        applied.preampDB = self.preampDB;
    }
    return [applied copy];
}

#pragma mark - Equality

- (BOOL)isEqual:(id)object {
    if (object == self) {
        return YES;
    }
    if (![object isKindOfClass:[VibeEQPreset class]]) {
        return NO;
    }
    VibeEQPreset *other = object;
    return _shape == other->_shape && [self.identifier isEqualToString:other.identifier] && [self.name isEqualToString:other.name] &&
           self.kind == other.kind && (self.source == other.source || [self.source isEqualToString:other.source]) &&
           [self.bands isEqualToArray:other.bands] && self.preampDB == other.preampDB;
}

- (NSUInteger)hash {
    return self.identifier.hash ^ self.name.hash;
}

#pragma mark - Property lists

static NSString *const kKindNames[] = {
    [VibeEQPresetKindBuiltIn] = @"builtIn", [VibeEQPresetKindHeadphone] = @"headphone", [VibeEQPresetKindUser] = @"user"};

- (NSDictionary<NSString *, id> *)propertyList {
    VibeMutableListeningSettings *settings = [[VibeListeningSettings neutralSettings] mutableCopy];
    settings.bands = self.bands;
    NSMutableDictionary *plist = [@{
        kIdentifierKey : self.identifier,
        kNameKey : self.name,
        kKindKey : kKindNames[self.kind],
        kBandsKey : settings.propertyList[@"bands"],
        kPreampKey : @(self.preampDB),
    } mutableCopy];
    plist[kSourceKey] = self.source;
    if (_shape) plist[kShapeKey] = @(_shape);
    return [plist copy];
}

- (instancetype)initWithPropertyList:(id)propertyList {
    if (![propertyList isKindOfClass:[NSDictionary class]]) {
        return nil;
    }
    NSDictionary *plist = propertyList;
    id identifier = plist[kIdentifierKey], name = plist[kNameKey], source = plist[kSourceKey], preamp = plist[kPreampKey];
    id kindName = plist[kKindKey];
    NSInteger kind = -1;
    for (NSInteger i = VibeEQPresetKindBuiltIn; i <= VibeEQPresetKindUser && kind < 0; i++) {
        if ([kKindNames[i] isEqual:kindName]) {
            kind = i;
        }
    }
    if (![identifier isKindOfClass:[NSString class]] || ![name isKindOfClass:[NSString class]] || kind < 0) {
        return nil;
    }
    // The settings read the same "bands" key, and never throw.
    self = [self initWithIdentifier:identifier
                               name:name
                               kind:kind
                             source:[source isKindOfClass:[NSString class]] ? source : nil
                              bands:[[VibeListeningSettings alloc] initWithPropertyList:plist].bands
                           preampDB:[preamp isKindOfClass:[NSNumber class]] ? [preamp doubleValue] : 0];
    if (self && [plist[kShapeKey] isKindOfClass:NSNumber.class]) _shape = [plist[kShapeKey] unsignedIntegerValue] & kShapeMask;
    return self;
}

#pragma mark - Coding

+ (BOOL)supportsSecureCoding {
    return YES;
}

- (void)encodeWithCoder:(NSCoder *)coder {
    [coder encodeObject:self.identifier forKey:kIdentifierKey];
    [coder encodeObject:self.name forKey:kNameKey];
    [coder encodeInteger:self.kind forKey:kKindKey];
    [coder encodeObject:self.source forKey:kSourceKey];
    [coder encodeObject:self.bands forKey:kBandsKey];
    [coder encodeDouble:self.preampDB forKey:kPreampKey];
    [coder encodeInteger:_shape forKey:kShapeKey];
}

- (instancetype)initWithCoder:(NSCoder *)coder {
    NSString *identifier = [coder decodeObjectOfClass:[NSString class] forKey:kIdentifierKey];
    NSString *name = [coder decodeObjectOfClass:[NSString class] forKey:kNameKey];
    NSArray *bands = [coder decodeArrayOfObjectsOfClass:[VibeEQBand class] forKey:kBandsKey];
    if (identifier == nil || name == nil || bands == nil) {
        return nil;
    }
    self = [self initWithIdentifier:identifier
                               name:name
                               kind:[coder decodeIntegerForKey:kKindKey]
                             source:[coder decodeObjectOfClass:[NSString class] forKey:kSourceKey]
                              bands:bands
                           preampDB:[coder decodeDoubleForKey:kPreampKey]];
    if (self && [coder containsValueForKey:kShapeKey]) _shape = [coder decodeIntegerForKey:kShapeKey] & kShapeMask;
    return self;
}

@end
