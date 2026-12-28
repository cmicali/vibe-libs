//
//  OggFixtures.h
//  vibe-libs
//
//  Ogg pages, built by hand, since no Apple encoder writes Ogg.
//  VibeOggPage writes one page of whole packets. VibeOggTagFile is a Vorbis
//  or Opus stream whose audio packets TagLib never decodes, for the tag
//  writer's tests. VibeRepeatedOgg repeats a real stream's audio pages, for
//  a decodable file of any length: Tests/Fuzz's seeds are its sources.
//  VibeOggFLAC puts a native FLAC in Ogg.
//

#import <Foundation/Foundation.h>

static inline uint32_t VibeOggCRC(const uint8_t *bytes, size_t length) {
    static uint32_t table[256];
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        for (uint32_t i = 0; i < 256; i++) {
            uint32_t r = i << 24;
            for (int bit = 0; bit < 8; bit++) r = (r & 0x80000000u) ? (r << 1) ^ 0x04C11DB7u : r << 1;
            table[i] = r;
        }
    });
    uint32_t crc = 0;
    for (size_t i = 0; i < length; i++) crc = (crc << 8) ^ table[((crc >> 24) ^ bytes[i]) & 0xFF];
    return crc;
}

// Rewrites a page's sequence number, granule, and flags, then its CRC.
static inline void VibeOggRestamp(NSMutableData *page, uint32_t sequence, int64_t granule, uint8_t flags) {
    uint8_t *b = (uint8_t *)page.mutableBytes;
    b[5] = flags;
    memcpy(b + 6, &granule, 8);
    memcpy(b + 18, &sequence, 4);
    memset(b + 22, 0, 4);
    const uint32_t crc = VibeOggCRC(b, page.length);
    memcpy(b + 22, &crc, 4);
}

// One page of `body`, cut into the given lacing values.
static inline NSData *VibeOggPageOfSegments(NSData *lacing, NSData *body, uint8_t flags, int64_t granule, uint32_t sequence) {
    NSMutableData *page = [NSMutableData dataWithBytes:"OggS\0" length:5];
    [page increaseLengthBy:9];  // flags and granule, stamped below
    const uint32_t serial = 0x56494245;
    [page appendBytes:&serial length:4];
    [page increaseLengthBy:8];
    const uint8_t count = (uint8_t)lacing.length;
    [page appendBytes:&count length:1];
    [page appendData:lacing];
    [page appendData:body];
    VibeOggRestamp(page, sequence, granule, flags);
    return page;
}

// One page holding whole `packets`.
static inline NSData *VibeOggPage(NSArray<NSData *> *packets, uint8_t flags, int64_t granule, uint32_t sequence) {
    NSMutableData *lacing = [NSMutableData data];
    NSMutableData *body = [NSMutableData data];
    for (NSData *packet in packets) {
        NSUInteger left = packet.length;
        while (left >= 255) {
            const uint8_t full = 255;
            [lacing appendBytes:&full length:1];
            left -= 255;
        }
        const uint8_t last = (uint8_t)left;
        [lacing appendBytes:&last length:1];
        [body appendData:packet];
    }
    return VibeOggPageOfSegments(lacing, body, flags, granule, sequence);
}

static inline NSData *VibeOggBytes(const char *bytes, size_t length) {
    return [NSData dataWithBytes:bytes length:length];
}

// An Ogg Vorbis or Opus stream's headers and five audio pages. The audio
// packets are not decodable. TagLib reads only the headers and granules.
static inline NSData *VibeOggTagFile(BOOL opus) {
    NSMutableData *file = [NSMutableData data];
    if (opus) {
        [file appendData:VibeOggPage(@[VibeOggBytes("OpusHead\x01\x02\x38\x01\x80\xBB\x00\x00\x00\x00\x00", 19)],
                                     0x02, 0, 0)];
        [file appendData:VibeOggPage(@[VibeOggBytes("OpusTags\x04\0\0\0vibe\0\0\0\0", 20)], 0, 0, 1)];
    }
    else {
        [file appendData:VibeOggPage(@[VibeOggBytes("\x01vorbis\0\0\0\0\x02\x44\xAC\0\0\0\0\0\0\0\xF4\x01\0\0\0\0\0\xB8\x01",
                                                    30)], 0x02, 0, 0)];
        [file appendData:VibeOggPage(@[VibeOggBytes("\x03vorbis\x04\0\0\0vibe\0\0\0\0\x01", 20),
                                       VibeOggBytes("\x05vorbis\x00\x42\x43\x56\x01\x00\x00\x00", 15)], 0, 0, 1)];
    }
    for (uint32_t page = 0; page < 5; page++) {
        uint8_t packet[40];
        memset(packet, (int)(0x30 + page), sizeof packet);
        packet[0] = opus ? 0xF8 : 0x00;
        [file appendData:VibeOggPage(@[VibeOggBytes((const char *)packet, sizeof packet)], page == 4 ? 0x04 : 0,
                                     (int64_t)(page + 1) * 960, page + 2)];
    }
    return file;
}

// The pages of an Ogg stream with one logical stream, in order.
static inline NSArray<NSData *> *VibeOggPages(NSData *file) {
    NSMutableArray<NSData *> *pages = [NSMutableArray array];
    const uint8_t *b = (const uint8_t *)file.bytes;
    for (NSUInteger at = 0; at + 27 <= file.length;) {
        if (memcmp(b + at, "OggS", 4) != 0) break;
        const NSUInteger segments = b[at + 26];
        NSUInteger length = 27 + segments;
        for (NSUInteger i = 0; i < segments; i++) length += b[at + 27 + i];
        if (at + length > file.length) break;
        [pages addObject:[file subdataWithRange:NSMakeRange(at, length)]];
        at += length;
    }
    return pages;
}

// `source`'s header pages, then its audio pages, the ones past granule 0,
// `repeats` times, each granule moved on by the source's audio length. The
// last page ends the stream. Opus counts its pre-skip in its granules, so
// the length is the last granule less the pre-skip.
static inline NSData *VibeRepeatedOgg(NSData *source, NSUInteger repeats) {
    NSArray<NSData *> *pages = VibeOggPages(source);
    NSMutableData *file = [NSMutableData data];
    NSMutableArray<NSData *> *audio = [NSMutableArray array];
    uint32_t sequence = 0;
    int64_t preSkip = 0;
    for (NSData *page in pages) {
        int64_t granule;
        memcpy(&granule, (const uint8_t *)page.bytes + 6, 8);
        const uint8_t *body = (const uint8_t *)page.bytes + 27 + ((const uint8_t *)page.bytes)[26];
        if (granule == 0 && audio.count == 0) {
            if (memcmp(body, "OpusHead", 8) == 0) preSkip = body[10] | body[11] << 8;
            [file appendData:page];
            sequence++;
        }
        else {
            [audio addObject:page];
        }
    }
    int64_t last;
    memcpy(&last, (const uint8_t *)audio.lastObject.bytes + 6, 8);
    const int64_t length = last - preSkip;
    for (NSUInteger repeat = 0; repeat < repeats; repeat++) {
        for (NSUInteger i = 0; i < audio.count; i++) {
            NSMutableData *page = [audio[i] mutableCopy];
            int64_t granule;
            memcpy(&granule, (const uint8_t *)page.bytes + 6, 8);
            const BOOL end = repeat + 1 == repeats && i + 1 == audio.count;
            const uint8_t flags = (uint8_t)((((const uint8_t *)page.bytes)[5] & ~0x04) | (end ? 0x04 : 0));
            VibeOggRestamp(page, sequence++, granule + (int64_t)repeat * length, flags);
            [file appendData:page];
        }
    }
    return file;
}

// The size of the FLAC frame header at `b`, or 0 when its bytes, its frame
// number, or its CRC-8 say it is none.
static inline NSUInteger VibeFLACFrameHeaderBytes(const uint8_t *b, NSUInteger room, uint32_t number) {
    if (room < 16 || b[0] != 0xFF || b[1] != 0xF8) return 0;
    NSUInteger at = 5;
    uint32_t value = b[4];
    if (value >= 0xE0) { value = (value & 0x0F) << 12 | (uint32_t)(b[5] & 0x3F) << 6 | (b[6] & 0x3F); at = 7; }
    else if (value >= 0xC0) { value = (value & 0x1F) << 6 | (b[5] & 0x3F); at = 6; }
    if (value != number) return 0;
    const uint8_t block = b[2] >> 4, rate = b[2] & 15;
    at += block == 6 ? 1 : block == 7 ? 2 : 0;
    at += rate == 12 ? 1 : rate >= 13 ? 2 : 0;
    uint8_t crc = 0;
    for (NSUInteger i = 0; i < at; i++) {
        crc ^= b[i];
        for (int bit = 0; bit < 8; bit++) crc = (uint8_t)(crc & 0x80 ? crc << 1 ^ 7 : crc << 1);
    }
    return crc == b[at] ? at + 1 : 0;
}

// `flac`, a native FLAC of fixed blocks under 65,536 frames long each, in Ogg
// (mapping 1.0). Each metadata block and frame is a packet. A page holds
// `segments` lacing values, so a small count spreads a frame over pages that
// end no packet. `stated` NO leaves STREAMINFO's length unknown, as an encoder
// to a pipe does. `blocks` are the metadata blocks after it, their headers with
// them. The mapping asks for a comment first, so none is an empty comment.
static inline NSData *VibeOggFLAC(NSData *flac, NSUInteger segments, BOOL stated, NSArray<NSData *> *blocks) {
    const uint8_t *b = (const uint8_t *)flac.bytes;
    NSMutableData *info = [flac subdataWithRange:NSMakeRange(4, 38)].mutableCopy;
    uint8_t *stream = (uint8_t *)info.mutableBytes + 4;
    const uint32_t blockFrames = (uint32_t)(stream[2] << 8 | stream[3]);
    uint32_t low = 0;
    memcpy(&low, stream + 14, sizeof low);  // unaligned
    const uint64_t total = (uint64_t)(stream[13] & 15) << 32 | CFSwapInt32BigToHost(low);
    if (!stated) {
        stream[13] &= 0xF0;
        memset(stream + 14, 0, 4);
    }
    if (blocks.count == 0) {
        blocks = @[[NSData dataWithBytes:"\x04\0\0\x0C" "\x04\0\0\0vibe" "\0\0\0\0" length:16]];
    }
    ((uint8_t *)info.mutableBytes)[0] = 0;
    NSMutableData *first = [NSMutableData dataWithBytes:"\x7F" "FLAC\x01\x00\x00" length:8];
    const uint8_t following = (uint8_t)blocks.count;
    [first appendBytes:&following length:1];
    [first appendBytes:"fLaC" length:4];
    [first appendData:info];

    NSMutableData *file = [VibeOggPage(@[first], 0x02, 0, 0) mutableCopy];
    __block uint32_t sequence = 1;
    __block NSMutableData *lacing = [NSMutableData data], *body = [NSMutableData data];
    __block int64_t granule = -1;
    __block BOOL inside = NO;
    void (^flush)(uint8_t) = ^(uint8_t flags) {
        const BOOL cut = ((const uint8_t *)lacing.bytes)[lacing.length - 1] == 255;
        [file appendData:VibeOggPageOfSegments(lacing, body, flags | (inside ? 1 : 0), granule, sequence++)];
        inside = cut;
        lacing = [NSMutableData data];
        body = [NSMutableData data];
        granule = -1;
    };
    void (^add)(NSData *, int64_t, NSUInteger) = ^(NSData *packet, int64_t end, NSUInteger room) {
        for (NSUInteger at = 0; at <= packet.length; at += 255) {
            if (lacing.length == room) flush(0);
            const uint8_t size = (uint8_t)MIN(packet.length - at, 255u);
            [lacing appendBytes:&size length:1];
            [body appendData:[packet subdataWithRange:NSMakeRange(at, size)]];
        }
        granule = end;
    };
    for (NSUInteger i = 0; i < blocks.count; i++) {
        NSMutableData *block = [blocks[i] mutableCopy];
        if (i + 1 == blocks.count) ((uint8_t *)block.mutableBytes)[0] |= 0x80;
        add(block, 0, 255);
        flush(0);
    }
    NSUInteger at = 4;
    for (BOOL last = NO; !last; at += 4 + ((NSUInteger)b[at + 1] << 16 | (NSUInteger)b[at + 2] << 8 | b[at + 3])) last = (b[at] & 0x80) != 0;
    uint32_t number = 0;
    while (at < flac.length) {
        NSUInteger next = at + 8;
        while (next < flac.length && !VibeFLACFrameHeaderBytes(b + next, flac.length - next, number + 1)) next++;
        number++;
        add([flac subdataWithRange:NSMakeRange(at, next - at)], (int64_t)MIN(total, (uint64_t)number * blockFrames), segments);
        at = next;
    }
    flush(0x04);
    return file;
}
