//
//  VibeDetentSlider.h
//  vibe-libs
//

#import <Cocoa/Cocoa.h>

NS_ASSUME_NONNULL_BEGIN

// Double-click to return to the marked value and send the slider's action.
@interface VibeDetentSlider : NSSlider
@property (nonatomic) double detentValue;
// Optional mouse snap distance in slider units. Keyboard steps stay precise.
@property (nonatomic) double detentTolerance;
@end

NS_ASSUME_NONNULL_END
