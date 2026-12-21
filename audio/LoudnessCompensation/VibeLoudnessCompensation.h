//
//  VibeLoudnessCompensation.h
//  vibe-libs
//
//  ISO 226:2023 compensation compares the listening contour with 83 phon,
//  matched at 1 kHz. The curve stops at 20 phon (63 dB down). Strength
//  scales the correction in dB. The volume cut limits the boost, and the
//  usual ceiling is +12 dB. No Cap lifts only that ceiling and rolls the
//  boost back to unity below 20 Hz. Each program cuts its input by the
//  missing headroom for the capped curve. No Cap can trigger peak protection.
//
//  At full volume the settled stage passes samples through unchanged.
//  App volume and changing headroom ramp together over one slice. Other
//  volume changes fade over 10 ms. Switching between active filter shapes
//  takes 600 ms so the new bank can start at rest and settle.
//
//  The queue half creates the stage and sets the attenuation from one thread
//  at a time. The audio-thread half renders slices in place.
//

#import <Foundation/Foundation.h>
#import <CoreAudio/CoreAudioTypes.h>

NS_ASSUME_NONNULL_BEGIN

#ifdef __cplusplus
extern "C" {
#endif

typedef struct VibeLoudnessCompensation VibeLoudnessCompensation;

// The most channels a stage takes.
enum { kVibeLoudnessCompensationMaxChannels = 8 };
// The filters that play the boost.
enum { kVibeLoudnessCompensationBands = 15 };

// The level full volume is taken to be, in phon.
static const double kVibeLoudnessCompensationReferencePhon = 83;
// Deepest cut used to choose a contour (83 minus 20 phon).
static const double kVibeLoudnessCompensationMaxCurveCutDB = 63;
// Finite stand-in for a muted volume control.
static const double kVibeLoudnessCompensationMaxAttenuationDB = 83;
// Default boost ceiling before scaling by strength, in dB.
static const double kVibeLoudnessCompensationMaxBoostDB = 12;
// The frequency the bass boost is reported at.
static const double kVibeLoudnessCompensationBassHz = 50;

#pragma mark - The queue

// A stage at no attenuation for `channels` (1 to 8) at `sampleRate` (8 kHz or
// more). NULL when the arguments are out of range or it cannot be allocated.
VibeLoudnessCompensation *_Nullable VibeLoudnessCompensationCreate(uint32_t channels, double sampleRate);
// With no render inside it.
void VibeLoudnessCompensationFree(VibeLoudnessCompensation *_Nullable stage);

// SetAttenuation is for a cut made entirely by the app, at full strength
// with the ceiling. The setters publish on one thread and reclaim retired
// programs. On allocation failure they return NO and keep the last program.
BOOL VibeLoudnessCompensationSetAttenuation(VibeLoudnessCompensation *stage, double attenuationDB);
// attenuationDB is the combined app and device cut before headroom. appCutDB
// is the part supplied by the app fader. Nonpositive or nonfinite cuts count
// as zero. Strength scales correction in dB from 0 to 1. All levels fit at the
// listening cut, including headroom calculated with the ceiling in place.
BOOL VibeLoudnessCompensationSetCurve(VibeLoudnessCompensation *stage, double attenuationDB, double appCutDB,
                                      double strength, BOOL uncapped);
// The player supplies its cube-law volume control (0 to 1) and the device
// cut in dB. With a device cut the fader target travels with the filters.
BOOL VibeLoudnessCompensationSetPlayerVolume(VibeLoudnessCompensation *stage, float volume, double deviceCutDB,
                                             double strength, BOOL uncapped);
// Read the fixed input cut on the publishing queue.
double VibeLoudnessCompensationHeadroomDB(const VibeLoudnessCompensation *stage);
// The published listening cut including headroom, even past the 20-phon floor.
double VibeLoudnessCompensationAttenuationDB(const VibeLoudnessCompensation *stage);
// The last published boost at 50 Hz, as its filters play it, in dB. 0 at no attenuation.
double VibeLoudnessCompensationBassBoostDB(const VibeLoudnessCompensation *stage);
// Call on the publishing queue. Reads the fitted filters without refitting or touching render state.
double VibeLoudnessCompensationPublishedResponseDB(const VibeLoudnessCompensation *stage, double frequency);
// The bass boost of the last render, including a transition between settings.
double VibeLoudnessCompensationRenderedBassBoostDB(const VibeLoudnessCompensation *stage);

// From any thread, the audio thread included: fixed at create.
uint32_t VibeLoudnessCompensationChannels(const VibeLoudnessCompensation *stage) CA_REALTIME_API;
double VibeLoudnessCompensationSampleRate(const VibeLoudnessCompensation *stage);
// In the signal path: a boost that changes samples, or a crossfade.
BOOL VibeLoudnessCompensationEngaged(const VibeLoudnessCompensation *stage) CA_REALTIME_API;
uint64_t VibeLoudnessCompensationRenders(const VibeLoudnessCompensation *stage);  // slices it processed

#pragma mark - The audio thread

// `frames` of `channels`, the stage's channel count of buffers, in place.
void VibeLoudnessCompensationRender(VibeLoudnessCompensation *stage, float *_Nonnull const *_Nonnull channels,
                                    uint32_t frames) CA_REALTIME_API;

// On the render thread after Render, use the target for this slice or the
// requested gain when the app alone supplies the cut.
float VibeLoudnessCompensationFaderGain(const VibeLoudnessCompensation *stage, float requested) CA_REALTIME_API;

// After the fader, before dither. Linked gain protects the software output and
// releases even after the filters have faded to neutral. YES if it applied gain.
BOOL VibeLoudnessCompensationProtectOutput(VibeLoudnessCompensation *stage, float *_Nonnull const *_Nonnull channels,
                                           uint32_t frames) CA_REALTIME_API;

#pragma mark - The math

// The boost derived from ISO 226:2023 at `frequency`, at `attenuationDB` under
// 83 phon, matched at 1 kHz, before the cap. Between the standard's
// frequencies it is interpolated on a log scale. The raw target holds 20 Hz below the table,
// and over 12.5 kHz, the standard's last, 12.5 kHz's.
double VibeLoudnessCompensationISOBoostDB(double frequency, double attenuationDB);
// The boost the stage aims for: the ISO boost, held under +12 dB or the
// attenuation, whichever is smaller.
double VibeLoudnessCompensationTargetDB(double frequency, double attenuationDB);
// The fitted filters' response, in dB, at `frequency` and `sampleRate`: what
// the stage plays at `attenuationDB`.
double VibeLoudnessCompensationResponseDB(double frequency, double attenuationDB, double sampleRate);

#ifdef __cplusplus
}
#endif

NS_ASSUME_NONNULL_END
