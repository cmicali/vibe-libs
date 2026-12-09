//
//  VibeWaveformColumns.h
//  vibe-libs
//
//  Measurements at a fixed rate from a decode's mono mix, a column each:
//  the mix's highest and lowest sample, a low-passed peak, and each band's
//  peak and lead, for bands the caller gives. These are not a display's
//  columns. Plain Objective-C, so an app binds it to a decode as an observer
//  from any file (this piece's AGENTS.md).
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

// A high-pass at lowHz into a low-pass at highHz, each edge `order`
// 2nd-order Butterworth biquads in series, from 1 to 4. 0 leaves an edge
// out.
@interface VibeWaveformColumnBand : NSObject

+ (instancetype)bandFrom:(double)lowHz to:(double)highHz;
+ (instancetype)bandFrom:(double)lowHz to:(double)highHz order:(NSUInteger)order;
- (instancetype)init NS_UNAVAILABLE;

@property (nonatomic, readonly) double lowHz;
@property (nonatomic, readonly) double highHz;
@property (nonatomic, readonly) NSUInteger order;

@end

// A run of columns, firstColumn to firstColumn + count - 1. Each plane holds
// count floats, every one finite. A band's planes are named by its set and
// its place in it. An observer's sink may give one as its result, since an
// observer that files nothing may give any object.
@interface VibeWaveformColumns : NSObject

@property (nonatomic, readonly) NSUInteger firstColumn;
@property (nonatomic, readonly) NSUInteger count;
@property (nonatomic, readonly) NSUInteger columnsPerSecond;
@property (nonatomic, readonly) double sampleRate;
@property (nonatomic, readonly) NSUInteger bandSetCount;
- (NSUInteger)bandCountInSet:(NSUInteger)set;

// The frames each column covers.
@property (nonatomic, readonly) const uint32_t *frames NS_RETURNS_INNER_POINTER;
// The mix's highest and lowest sample, signed.
@property (nonatomic, readonly) const float *mixHigh NS_RETURNS_INNER_POINTER;
@property (nonatomic, readonly) const float *mixLow NS_RETURNS_INNER_POINTER;
// The low-passed mix's peak magnitude. NULL with no low-pass.
@property (nonatomic, readonly, nullable) const float *lowPass NS_RETURNS_INNER_POINTER;

// The band's peak magnitude, and the share of the column's frames where it
// was larger than every other band of its set. A tie leads for no band. A
// band alone in its set leads every frame.
- (const float *)peakOfBand:(NSUInteger)band inSet:(NSUInteger)set NS_RETURNS_INNER_POINTER;
- (const float *)leadOfBand:(NSUInteger)band inSet:(NSUInteger)set NS_RETURNS_INNER_POINTER;

- (instancetype)init NS_UNAVAILABLE;

@end

// Fed a mono stream in order, in blocks of any size, on one thread at a
// time. Column k starts at frame ceil(k × sampleRate / columnsPerSecond), so
// the blocks never change a value and the rate never drifts.
@interface VibeWaveformColumnBuilder : NSObject

// The sample rate is rounded to a whole number, and columnsPerSecond is
// clamped to 1 to it. lowPassHz 0 is none. Each band set is measured on its
// own.
- (instancetype)initWithSampleRate:(double)sampleRate
                  columnsPerSecond:(NSUInteger)columnsPerSecond
                         lowPassHz:(double)lowPassHz
                          bandSets:(NSArray<NSArray<VibeWaveformColumnBand *> *> *)bandSets NS_DESIGNATED_INITIALIZER;
- (instancetype)init NS_UNAVAILABLE;

- (void)appendMonoSamples:(const float *)samples frameCount:(NSUInteger)frameCount;

// The columns completed since the last take, which the builder lets go. A
// sink that maps them as they come holds only what it keeps: an hour at
// 1,000 a second is hundreds of megabytes held whole.
- (VibeWaveformColumns *)takeColumns;

// Closes the last column, which may be short, and returns every column not
// yet taken. A stream of n frames gives every column that starts before its
// end: floor((n - 1) × columnsPerSecond / sampleRate) + 1, none for an empty
// stream. Nothing appends after it.
- (VibeWaveformColumns *)finish;

@end

NS_ASSUME_NONNULL_END
