//
//  VibeEQPresetFile.m
//  vibe-libs
//

#import "VibeEQPresetFile.h"
#import "VibeListeningBiquad.h"

NSErrorDomain const VibeEQPresetFileErrorDomain = @"VibeEQPresetFileErrorDomain";

// A number with a point as the decimal mark, whatever the locale, or NO. A
// scanner's locale is nil unless set, which reads a point.
static BOOL ReadNumber(NSString *token, double *value) {
    NSScanner *scanner = [NSScanner scannerWithString:token];
    double read = 0;
    if (![scanner scanDouble:&read] || !scanner.isAtEnd || !isfinite(read)) {
        return NO;
    }
    *value = read;
    return YES;
}

static NSArray<NSString *> *Tokens(NSString *text) {
    NSMutableArray<NSString *> *tokens = [NSMutableArray array];
    for (NSString *part in [text componentsSeparatedByCharactersInSet:NSCharacterSet.whitespaceCharacterSet]) {
        if (part.length > 0) {
            [tokens addObject:part];
        }
    }
    return tokens;
}

static BOOL ReadType(NSString *token, VibeEQBandType *type) {
    static NSDictionary<NSString *, NSNumber *> *types;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        types = @{
            @"PK" : @(VibeEQBandTypePeak),      @"PEQ" : @(VibeEQBandTypePeak),
            @"LSC" : @(VibeEQBandTypeLowShelf), @"LS" : @(VibeEQBandTypeLowShelf),
            @"HSC" : @(VibeEQBandTypeHighShelf), @"HS" : @(VibeEQBandTypeHighShelf),
            @"LP" : @(VibeEQBandTypeLowPass),   @"LPQ" : @(VibeEQBandTypeLowPass),
            @"HP" : @(VibeEQBandTypeHighPass),  @"HPQ" : @(VibeEQBandTypeHighPass),
        };
    });
    NSNumber *found = types[token.uppercaseString];
    if (found == nil) {
        return NO;
    }
    *type = found.integerValue;
    return YES;
}

// "ON PK Fc 105 Hz Gain -3.1 dB Q 0.70", the part after "Filter 1:". A missing
// gain or Q stays NAN, which VibeEQBand reads as its default.
static VibeEQBand *ReadFilter(NSString *text) {
    NSArray<NSString *> *tokens = Tokens(text);
    if (tokens.count < 2) {
        return nil;
    }
    NSString *state = tokens[0].uppercaseString;
    if (![state isEqualToString:@"ON"] && ![state isEqualToString:@"OFF"]) {
        return nil;
    }
    VibeEQBandType type;
    if (!ReadType(tokens[1], &type)) {
        return nil;
    }
    double frequency = NAN, gain = NAN, q = NAN;
    for (NSUInteger i = 2; i + 1 < tokens.count; i++) {
        NSString *key = tokens[i].lowercaseString;
        double *slot = [key isEqualToString:@"fc"] ? &frequency
                     : [key isEqualToString:@"gain"] ? &gain
                     : [key isEqualToString:@"q"] ? &q
                     : NULL;
        if (slot != NULL && ReadNumber(tokens[i + 1], slot)) {
            i++;
        }
    }
    if (isnan(frequency)) {
        return nil;
    }
    return [[VibeEQBand alloc] initWithType:type
                                  frequency:frequency
                                     gainDB:gain
                                          q:q
                                    enabled:[state isEqualToString:@"ON"]];
}

// To three decimals, with no trailing zeros: 105, -3.1, 0.707.
static NSString *Number(double value) {
    NSString *text = [NSString stringWithFormat:@"%.3f", value];
    while ([text hasSuffix:@"0"]) {
        text = [text substringToIndex:text.length - 1];
    }
    if ([text hasSuffix:@"."]) {
        text = [text substringToIndex:text.length - 1];
    }
    return [text isEqualToString:@"-0"] ? @"0" : text;
}

@implementation VibeEQPresetFile

+ (VibeEQPreset *)presetFromEqualizerAPOText:(NSString *)text name:(NSString *)name error:(NSError **)error {
    // A file saved on Windows may start with a byte order mark.
    NSMutableCharacterSet *blank = [NSMutableCharacterSet whitespaceCharacterSet];
    [blank addCharactersInString:@"\uFEFF"];
    double preamp = 0;
    NSMutableArray<VibeEQBand *> *bands = [NSMutableArray array];
    for (NSString *rawLine in [text componentsSeparatedByCharactersInSet:NSCharacterSet.newlineCharacterSet]) {
        NSString *line = [rawLine stringByTrimmingCharactersInSet:blank];
        NSRange colon = [line rangeOfString:@":"];
        if (colon.location == NSNotFound) {
            continue;
        }
        NSString *label = [line substringToIndex:colon.location].lowercaseString;
        NSString *rest = [line substringFromIndex:NSMaxRange(colon)];
        if ([label isEqualToString:@"preamp"]) {
            NSString *value = Tokens(rest).firstObject;
            if (value != nil) {
                ReadNumber(value, &preamp);
            }
        } else if ([label hasPrefix:@"filter"]) {
            VibeEQBand *band = ReadFilter(rest);
            if (band != nil) {
                [bands addObject:band];
            }
        }
    }
    if (bands.count == 0) {
        if (error != NULL) {
            *error = [NSError errorWithDomain:VibeEQPresetFileErrorDomain
                                         code:VibeEQPresetFileErrorNoFilters
                                     userInfo:@{NSDebugDescriptionErrorKey : @"The text holds no filter to read."}];
        }
        return nil;
    }
    // The preset keeps the first 20 bands and holds the preamp to its range.
    return [[VibeEQPreset alloc] initWithIdentifier:[@"user." stringByAppendingString:NSUUID.UUID.UUIDString]
                                               name:name
                                               kind:VibeEQPresetKindUser
                                             source:nil
                                              bands:bands
                                           preampDB:preamp];
}

+ (NSString *)equalizerAPOTextForPreset:(VibeEQPreset *)preset {
    static NSString *const kTypeNames[] = {
        [VibeEQBandTypePeak] = @"PK",     [VibeEQBandTypeLowShelf] = @"LSC", [VibeEQBandTypeHighShelf] = @"HSC",
        [VibeEQBandTypeLowPass] = @"LPQ", [VibeEQBandTypeHighPass] = @"HPQ",
    };
    NSMutableString *text = [NSMutableString stringWithFormat:@"Preamp: %@ dB\n", Number(preset.preampDB)];
    unsigned long index = 0;
    for (VibeEQBand *band in preset.bands) {
        NSUInteger count = VibeEQSectionCount(band);
        NSString *frequency = Number(band.frequency);
        for (NSUInteger i = 0; i < count; i++) {
            [text appendFormat:@"Filter %lu: %@ %@ Fc %@ Hz", ++index, band.enabled ? @"ON" : @"OFF",
                               kTypeNames[band.type], frequency];
            if (!VibeBandTypeIsPass(band.type)) {
                [text appendFormat:@" Gain %@ dB", Number(band.gainDB)];
            }
            [text appendFormat:@" Q %@\n", Number(VibeEQSectionQ(band, i, count))];
        }
    }
    return text;
}

@end
