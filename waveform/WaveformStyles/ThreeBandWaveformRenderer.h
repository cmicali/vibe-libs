//
//  ThreeBandWaveformRenderer.h
//  vibe-libs
//

#import <Foundation/Foundation.h>
#import "WaveformRenderer.h"

// Nested low, mid and high envelopes in the theme’s bandColors.
@interface ThreeBandWaveformRenderer : WaveformRenderer
// Call before the first waveform on a centered view that loads detail blocks.
- (void)enableSampleTrace;
@property (nonatomic, readonly) BOOL readsSampleTrace;
@end

// Shares 3-Band’s geometry; fills it with per-bar mixes of spectrumColors.
@interface SpectrumWaveformRenderer : ThreeBandWaveformRenderer
@end

// By section's sections, in order from frame 0: where each starts and the
// band mean squares it is colored by.
struct VibeSpectrumSection {
    double start;
    float meanSquares[wavecore::kBandCount];
};
std::vector<VibeSpectrumSection> VibeSpectrumSections(AudioWaveform *waveform);
