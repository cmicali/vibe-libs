// A lyrics file's bytes, in any format, as an app reads a song's lyrics
// (+[VibeLyricsReader lyricsFromData:]), then every time a view asks of each
// line and word.

#import <Foundation/Foundation.h>

#import "VibeLyrics.h"
#import "VibeLyricsReader.h"

int LLVMFuzzerTestOneInput(const uint8_t *bytes, size_t size) {
    @autoreleasepool {
        NSData *data = [NSData dataWithBytesNoCopy:(void *)bytes length:size freeWhenDone:NO];
        VibeLyrics *lyrics = [VibeLyricsReader lyricsFromData:data];
        NSTimeInterval duration = size % 2 ? 300 : 0;
        for (NSUInteger index = 0; index < lyrics.lines.count; index++) {
            VibeLyricsLine *line = lyrics.lines[index];
            (void)[lyrics lineIndexAtTime:line.time];
            (void)[lyrics endOfLineAtIndex:index duration:duration];
            (void)[lyrics lightsWordByWordAtIndex:index duration:duration];
            for (NSUInteger word = 0; word < line.words.count; word++) {
                (void)[line.text substringWithRange:[line.words rangeAtIndex:word]];
                (void)[lyrics startOfWord:word inLineAtIndex:index];
                (void)[lyrics endOfWord:word inLineAtIndex:index duration:duration];
            }
        }
    }
    return 0;
}
