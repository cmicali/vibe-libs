#import <Foundation/Foundation.h>

static inline BOOL VibeShouldPauseForSpeakerFallback(BOOL wasSpeaker, BOOL isSpeaker, BOOL userSelected) {
    return !userSelected && !wasSpeaker && isSpeaker;
}
