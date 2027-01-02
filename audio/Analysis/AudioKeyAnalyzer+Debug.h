//
//  AudioKeyAnalyzer+Debug.h
//  vibe-libs
//
//  What a fit of the note weights reads. AudioKeyAnalyzer.mm implements it in
//  debug builds.
//

#import "AudioKeyAnalyzer.h"

NS_ASSUME_NONNULL_BEGIN

@interface AudioKeyAnalyzer (Debug)

// Valid after finish: each note's summed energy, six octaves from A1, each
// from its C to its B by pitch class.
@property (readonly) NSArray<NSNumber *> *debugNoteEnergies;

@end

NS_ASSUME_NONNULL_END
