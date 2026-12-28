//
//  AudioFileFormat.m
//  vibe-libs
//

#import "AudioFileFormat.h"

VibeAudioFileFormat const VibeAudioFileFormatMP3 = @"MP3";
VibeAudioFileFormat const VibeAudioFileFormatMP2 = @"MP2";
VibeAudioFileFormat const VibeAudioFileFormatMP1 = @"MP1";
VibeAudioFileFormat const VibeAudioFileFormatAAC = @"AAC";
VibeAudioFileFormat const VibeAudioFileFormatAC3 = @"AC-3";
VibeAudioFileFormat const VibeAudioFileFormatEAC3 = @"E-AC-3";
VibeAudioFileFormat const VibeAudioFileFormatFLAC = @"FLAC";
VibeAudioFileFormat const VibeAudioFileFormatMP4 = @"MP4";
VibeAudioFileFormat const VibeAudioFileFormatALAC = @"ALAC";
VibeAudioFileFormat const VibeAudioFileFormatAIFF = @"AIFF";
VibeAudioFileFormat const VibeAudioFileFormatWAV = @"WAV";
VibeAudioFileFormat const VibeAudioFileFormatW64 = @"W64";
VibeAudioFileFormat const VibeAudioFileFormatCAF = @"CAF";
VibeAudioFileFormat const VibeAudioFileFormatAU = @"AU";
VibeAudioFileFormat const VibeAudioFileFormatVorbis = @"Vorbis";
VibeAudioFileFormat const VibeAudioFileFormatOpus = @"Opus";
VibeAudioFileFormat const VibeAudioFileFormatWavPack = @"WavPack";
VibeAudioFileFormat const VibeAudioFileFormatMonkeysAudio = @"Monkey's Audio";
VibeAudioFileFormat const VibeAudioFileFormatDSD = @"DSD";

VibeAudioFileFormat _Nullable VibeAudioFileFormatForCodec(AudioFormatID codec) {
    switch (codec) {
        case kAudioFormatMPEGLayer3:    return VibeAudioFileFormatMP3;
        case kAudioFormatMPEGLayer2:    return VibeAudioFileFormatMP2;
        case kAudioFormatMPEGLayer1:    return VibeAudioFileFormatMP1;
        case kAudioFormatMPEG4AAC:      return VibeAudioFileFormatAAC;
        case kAudioFormatAC3:           return VibeAudioFileFormatAC3;
        case kAudioFormatEnhancedAC3:   return VibeAudioFileFormatEAC3;
        case kAudioFormatFLAC:          return VibeAudioFileFormatFLAC;
        case kAudioFormatAppleLossless: return VibeAudioFileFormatALAC;
        case kAudioFormatOpus:          return VibeAudioFileFormatOpus;
        case 'vorb':                    return VibeAudioFileFormatVorbis; // the SDK names no constant
        case 'wvpk':                    return VibeAudioFileFormatWavPack; // nor here: AudioFileHandle's own
        case kVibeAudioFormatMonkeysAudio: return VibeAudioFileFormatMonkeysAudio;
        default:                        return nil;
    }
}
