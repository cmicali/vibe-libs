#import <AudioToolbox/AudioToolbox.h>

// Add to the first frames of each non-interleaved float buffer. Position is
// the first frame's track time, before varispeed. Return YES for a change.
// The bytes are immutable. The render may neither block nor allocate.
typedef bool (*VibeAudioOverlay)(const void *data, double position, double sampleRate,
                                 UInt32 frames, AudioBufferList *output) CA_REALTIME_API;
