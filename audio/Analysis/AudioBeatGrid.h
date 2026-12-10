//
//  AudioBeatGrid.h
//  vibe-libs
//
//  A beat grid: where a track's beats fall, and which beat of its bar each
//  one is. It is a list of anchors, so a grid can change its tempo, as a live
//  drummer's does, or its meter. A steady grid is one anchor and a tempo,
//  which stays exact to its last beat.
//
//  Between two anchors the beats are spaced evenly. After the last anchor they
//  follow finalTempo. Before the first, they follow the first stretch's tempo,
//  which is finalTempo when there is one anchor. A bar starts on every beat
//  where the count from the anchor before it, plus that anchor's barBeat, is a
//  multiple of its beatsPerBar.
//
//  An analyzer makes one, an app may edit one by adding anchors, and an app
//  writes one to another format by reading each beat's time.
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface AudioBeatGridAnchor : NSObject <NSCopying>

// Nil unless time is finite, beatsPerBar is at least 1, and barBeat is in
// 0 ..< beatsPerBar.
- (nullable instancetype)initWithTime:(double)time
                                 beat:(NSInteger)beat
                              barBeat:(NSInteger)barBeat
                          beatsPerBar:(NSInteger)beatsPerBar NS_DESIGNATED_INITIALIZER;
- (instancetype)init NS_UNAVAILABLE;

// When this beat falls, in seconds from the first sample of the decode.
@property (nonatomic, readonly) double time;
// Its number, counted from the grid's first beat. It may be negative.
@property (nonatomic, readonly) NSInteger beat;
// Which beat of its bar it is: 0 for the first.
@property (nonatomic, readonly) NSInteger barBeat;
// The bar's length from this anchor on.
@property (nonatomic, readonly) NSInteger beatsPerBar;

@end

@interface AudioBeatGrid : NSObject <NSCopying>

// Nil unless there is at least one anchor, the anchors rise in both beat and
// time, finalTempo is positive and finite, and both confidences are in 0...1.
- (nullable instancetype)initWithAnchors:(NSArray<AudioBeatGridAnchor *> *)anchors
                              finalTempo:(double)finalTempo
                              confidence:(double)confidence
                           barConfidence:(double)barConfidence NS_DESIGNATED_INITIALIZER;

// A grid from what propertyList answered. Nil when it is not one, or is from
// a later version of this class.
- (nullable instancetype)initWithPropertyList:(id)propertyList;
- (instancetype)init NS_UNAVAILABLE;

// One or more, in order of beat and of time.
@property (nonatomic, readonly, copy) NSArray<AudioBeatGridAnchor *> *anchors;
// The tempo after the last anchor, in beats a minute. It is not rounded.
@property (nonatomic, readonly) double finalTempo;
// How well the beats fit the audio, from 0 to 1.
@property (nonatomic, readonly) double confidence;
// How sure the bars are, from 0 to 1. Below 0.5 the bar is a guess.
@property (nonatomic, readonly) double barConfidence;

// When a beat falls, in seconds. A beat before the first anchor may fall
// before 0.
- (double)timeOfBeat:(NSInteger)beat;

// The beat number at a time, with its fraction: 2.5 is halfway from beat 2
// to beat 3.
- (double)beatAtTime:(double)time;

// Which beat of its bar a beat is: 0 for the bar's first.
- (NSInteger)barBeatOfBeat:(NSInteger)beat;

// A dictionary of numbers and an array, with a version number of its own, so
// an app can keep it as it keeps any analysis result.
- (NSDictionary<NSString *, id> *)propertyList;

@end

NS_ASSUME_NONNULL_END
