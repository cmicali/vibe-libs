//
//  VibeListeningSettings.h
//  vibe-libs
//
//  What the listening stage plays: an EQ of up to 20 bands, a preamp, headphone
//  crossfeed, and the channel tools (swap, mono, and balance). The values are
//  immutable and compare by content. VibeMutableListeningSettings edits a copy.
//  Every setter holds its value to its range, so a bad value never reaches the
//  render.
//

#import <Foundation/Foundation.h>
#include <math.h>

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(NSInteger, VibeEQBandType) {
    VibeEQBandTypePeak,
    VibeEQBandTypeLowShelf,
    VibeEQBandTypeHighShelf,
    VibeEQBandTypeLowPass,
    VibeEQBandTypeHighPass,
};

static inline BOOL VibeBandTypeIsPass(VibeEQBandType type) {
    return type == VibeEQBandTypeLowPass || type == VibeEQBandTypeHighPass;
}

// One filter of the EQ.
@interface VibeEQBand : NSObject <NSCopying, NSSecureCoding>

@property (nonatomic, readonly) VibeEQBandType type;
@property (nonatomic, readonly) double frequency;  // Hz, 20 to 20000
@property (nonatomic, readonly) double gainDB;     // -24 to +24; the pass filters ignore it
@property (nonatomic, readonly) double q;          // 0.1 to 10
@property (nonatomic, readonly) BOOL enabled;
// Pass filters use 12, 24, 36, or 48 dB per octave. The default is 12.
@property (nonatomic, readonly) NSInteger slopeDBPerOctave;

// Enabled. Each value is held to its range, and a value that isn't a number
// takes the default: 1000 Hz, 0 dB, and a Q of 0.707.
+ (instancetype)bandWithType:(VibeEQBandType)type frequency:(double)frequency gainDB:(double)gainDB q:(double)q;
- (instancetype)initWithType:(VibeEQBandType)type
                   frequency:(double)frequency
                      gainDB:(double)gainDB
                           q:(double)q
                     enabled:(BOOL)enabled;
- (instancetype)initWithType:(VibeEQBandType)type
                   frequency:(double)frequency
                      gainDB:(double)gainDB
                           q:(double)q
                     enabled:(BOOL)enabled
            slopeDBPerOctave:(NSInteger)slope NS_DESIGNATED_INITIALIZER;
- (instancetype)init NS_UNAVAILABLE;

// A copy with one field changed.
- (instancetype)bandWithEnabled:(BOOL)enabled;
- (instancetype)bandWithGainDB:(double)gainDB;

// Changes no sample: off, or a peak or shelf at 0 dB.
@property (nonatomic, readonly, getter=isNeutral) BOOL neutral;

@end

typedef NS_ENUM(NSInteger, VibeCrossfeed) {
    VibeCrossfeedOff,
    VibeCrossfeedLight,
    VibeCrossfeedMedium,
    VibeCrossfeedStrong,
};

// The most bands an EQ holds. A longer array is cut to this.
enum { kVibeListeningMaxBands = 20 };
// The manual preamp's range, in dB.
static const double kVibeListeningPreampMinDB = -24;
static const double kVibeListeningPreampMaxDB = 0;

typedef NS_OPTIONS(NSUInteger, VibeEQOptions) {
    VibeEQAdaptiveQ = 1,
    VibeEQNaturalTreble = 2,
    VibeEQPeakLimiter = 4,
};

typedef struct {
    // Linear amplitudes. The first two channels are L and R. Mono repeats L.
    float sample[2], rms[2], truePeak[2];
    float peak, gainReductionDB;
} VibeOutputLevels;

@interface VibeListeningSettings : NSObject <NSCopying, NSMutableCopying, NSSecureCoding>

@property (nonatomic, readonly) BOOL eqEnabled;
@property (nonatomic, readonly) VibeEQOptions eqOptions;
- (double)automaticPreampDBAtRate:(double)rate;
@property (nonatomic, readonly, copy) NSArray<VibeEQBand *> *bands;  // at most 20
@property (nonatomic, readonly) BOOL preampAutomatic;                // YES by default
@property (nonatomic, readonly) double preampDB;                     // the manual value, 0 to -24
@property (nonatomic, readonly) VibeCrossfeed crossfeed;
@property (nonatomic, readonly) BOOL mono;
@property (nonatomic, readonly) BOOL swapChannels;
@property (nonatomic, readonly) double balance;                      // -1 full left to +1 full right

// Everything off, with the automatic preamp. The same as -init.
+ (instancetype)neutralSettings;

// Nothing would change a sample, so a stage can pass the signal through.
@property (nonatomic, readonly, getter=isNeutral) BOOL neutral;
// The two parts of the listening stage can change the signal independently.
@property (nonatomic, readonly) BOOL eqChangesSamples;
@property (nonatomic, readonly) BOOL channelsChangeSamples;
// These settings with crossfeed, mono, swap, and balance off: what a bus with
// more than two channels plays, since those tools are stereo only. Self when
// they are already off.
- (VibeListeningSettings *)settingsWithoutChannelTools;
// The automatic preamp at the playback rate, or the manual preamp, in dB; 0
// when the EQ is off.
- (double)effectivePreampDBAtRate:(double)sampleRate;

// A dictionary of plists, for an app's defaults. A missing or bad value reads
// as neutral, and -initWithPropertyList: never throws.
- (NSDictionary<NSString *, id> *)propertyList;
- (instancetype)initWithPropertyList:(nullable id)propertyList;

// The graphic face's ten bands: peaks at these centers, with a Q of 1.41.
+ (NSArray<NSNumber *> *)graphicFrequencies;
// Ten gains in dB, in the order of graphicFrequencies. A missing or bad gain
// reads as 0 dB, and gains past the tenth are ignored.
+ (NSArray<VibeEQBand *> *)graphicBandsWithGains:(NSArray<NSNumber *> *)gains;
// The bands are exactly the graphic layout, every one enabled.
@property (nonatomic, readonly, getter=isGraphic) BOOL graphic;

@end

@interface VibeMutableListeningSettings : VibeListeningSettings

@property (nonatomic) BOOL eqEnabled;
@property (nonatomic) VibeEQOptions eqOptions;
@property (nonatomic, copy) NSArray<VibeEQBand *> *bands;
@property (nonatomic) BOOL preampAutomatic;
@property (nonatomic) double preampDB;
@property (nonatomic) VibeCrossfeed crossfeed;
@property (nonatomic) BOOL mono;
@property (nonatomic) BOOL swapChannels;
@property (nonatomic) double balance;

@end

#ifdef __cplusplus
extern "C" {
#endif

// The combined magnitude, in dB, of the enabled bands at `frequency`, as the
// stage plays them at `sampleRate`.
double VibeListeningResponseDB(NSArray<VibeEQBand *> *bands, double frequency, double sampleRate);
double VibeListeningResponseDBWithOptions(NSArray<VibeEQBand *> *bands, double frequency, double sampleRate,
                                          VibeEQOptions options);

// Used for a preview before the host has a playback format.
static const double kVibeListeningPreviewRate = 48000;
// The lowest rate a stage plays at.
static const double kVibeListeningMinRate = 8000;

// The rate itself when a stage could play at it, else the preview rate.
static inline double VibeListeningRateOrPreview(double rate) {
    return isfinite(rate) && rate >= kVibeListeningMinRate ? rate : kVibeListeningPreviewRate;
}

// Minus the highest boost from DC to Nyquist at the playback rate.
double VibeListeningAutomaticPreampDBAtRate(NSArray<VibeEQBand *> *bands, double sampleRate);

#ifdef __cplusplus
}
#endif

NS_ASSUME_NONNULL_END
