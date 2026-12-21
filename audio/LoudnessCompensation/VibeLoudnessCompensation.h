//
//  VibeLoudnessCompensation.h
//  vibe-libs
//
//  ISO 226:2023 compensation compares the listening contour with 83 phon,
//  matched at 1 kHz. The curve stops at 20 phon (63 dB down). Strength
//  scales the correction in dB. The volume cut limits the boost, and the
//  usual ceiling is +12 dB. No Cap lifts only that ceiling and rolls the
//  boost back to unity below 20 Hz. Output peak protection stays on.
//
//  At full volume the settled stage passes samples through unchanged.
//  Volume changes fade over 10 ms. Switching between active filter shapes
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

// How far under full volume the listener hears, in dB, 0 or more: the
// app's volume cut plus the device's. 0, a negative value, or one that
// isn't finite is none. Fits the boost and publishes it. The render
// crossfades to it at its next slice, or once a fade under way ends. One
// thread at a time. It frees what the render has left. NO when it can't
// allocate: the last boost plays on.
BOOL VibeLoudnessCompensationSetAttenuation(VibeLoudnessCompensation *stage, double attenuationDB);
// Scale the correction in dB by strength (0 to 1). SetAttenuation uses 1.
// Uncapped skips the 12 dB ceiling but keeps the attenuation limit and peak protection.
BOOL VibeLoudnessCompensationSetCurve(VibeLoudnessCompensation *stage, double attenuationDB, double strength, BOOL uncapped);
// The published cut in dB, including any cut beyond the 20-phon floor.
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
