//
//  VibePlaylistFile+SACD.m
//  vibe-libs
//
//  An SACD image's tracks, as windows of the image. audio/AudioTypes/VibeSACD.h
//  reads the disc.
//

#import "VibePlaylistEntry.h"
#import "VibePlaylistFile.h"
#import "VibeSACD.h"

#include <fcntl.h>
#include <sys/stat.h>
#include <unistd.h>

static ssize_t VibeSACDReadDescriptor(void *user, uint64_t offset, void *buffer, size_t count) {
    return offset > INT64_MAX ? -1 : pread(*(int *)user, buffer, count, (off_t)offset);
}

// The disc's text, or nil for none.
static NSString *VibeSACDString(const char *text, uint8_t characterSet) {
    CFStringEncoding encoding = kCFStringEncodingISOLatin1;
    switch (characterSet) {
        case 3: encoding = kCFStringEncodingShiftJIS; break;
        case 4: encoding = kCFStringEncodingEUC_KR; break;
        case 5: encoding = kCFStringEncodingEUC_CN; break;
        case 6: encoding = kCFStringEncodingBig5; break;
    }
    NSString *string = [NSString stringWithCString:text encoding:CFStringConvertEncodingToNSStringEncoding(encoding)]
            ?: [NSString stringWithCString:text encoding:NSISOLatin1StringEncoding];
    string = [string stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    return string.length > 0 ? string : nil;
}

@implementation VibePlaylistFile (SACD)

+ (BOOL)readSACDImageAtURL:(NSURL *)url into:(VibeSACDArea *)area {
    // TRAP: without O_NONBLOCK, opening a FIFO waits for a writer that never comes.
    int descriptor = open(url.fileSystemRepresentation, O_RDONLY | O_NONBLOCK | O_CLOEXEC);
    if (descriptor < 0) {
        return NO;
    }
    struct stat info;
    BOOL opened = fstat(descriptor, &info) == 0 && S_ISREG(info.st_mode) && info.st_size > 0
            && VibeSACDOpen(VibeSACDReadDescriptor, &descriptor, (uint64_t)info.st_size, area);
    close(descriptor);
    return opened;
}

+ (BOOL)isSACDImageAtURL:(NSURL *)url {
    VibeSACDArea *area = malloc(sizeof *area);
    BOOL opened = area && [self readSACDImageAtURL:url into:area];
    free(area);
    return opened;
}

+ (NSArray<VibePlaylistEntry *> *)entriesOfSACDImageAtURL:(NSURL *)url {
    NSMutableArray<VibePlaylistEntry *> *entries = [NSMutableArray array];
    VibeSACDArea *area = malloc(sizeof *area);
    if (area && [self readSACDImageAtURL:url into:area]) {
        NSString *artist = VibeSACDString(area->artist, area->characterSet);
        for (uint32_t t = 0; t < area->trackCount; t++) {
            const VibeSACDTrack *track = &area->tracks[t];
            if (track->end <= track->start) {
                continue;
            }
            [entries addObject:[[VibePlaylistEntry alloc] initWithURL:url cueStart:track->start cueEnd:track->end
                                                                title:VibeSACDString(track->title, area->characterSet)
                                                            performer:VibeSACDString(track->performer, area->characterSet) ?: artist
                                                                sheet:url trackNumber:t + 1]];
        }
    }
    free(area);
    return entries;
}

@end
