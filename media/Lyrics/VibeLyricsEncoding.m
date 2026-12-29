//
//  VibeLyricsEncoding.m
//  vibe-libs
//

#import "VibeLyricsEncoding.h"

#import "VibeTextDecoding.h"

static NSString *TextIn(NSData *data, NSStringEncoding encoding) {
    return [[NSString alloc] initWithData:data encoding:encoding];
}

static NSStringEncoding Encoding(CFStringEncoding encoding) {
    return CFStringConvertEncodingToNSStringEncoding(encoding);
}

// The bytes of a well formed UTF-8 character at p, or 0.
static NSUInteger UTF8Length(const uint8_t *b, NSUInteger p, NSUInteger length) {
    uint8_t first = b[p];
    if (first < 0x80) {
        return 1;
    }
    NSUInteger count = first >= 0xC2 && first <= 0xDF ? 2 : (first & 0xF0) == 0xE0 ? 3
        : first >= 0xF0 && first <= 0xF4 ? 4 : 0;
    if (count == 0 || p + count > length) {
        return 0;
    }
    for (NSUInteger index = 1; index < count; index++) {
        if ((b[p + index] & 0xC0) != 0x80) {
            return 0;
        }
    }
    uint8_t second = b[p + 1];
    BOOL overlong = (first == 0xE0 && second < 0xA0) || (first == 0xF0 && second < 0x90);
    BOOL outside = (first == 0xED && second > 0x9F) || (first == 0xF4 && second > 0x8F);
    return overlong || outside ? 0 : count;
}

// UTF-8 with a few damaged bytes, each shown as U+FFFD, so one bad byte
// doesn't turn the whole file into another encoding's letters. nil unless
// well formed characters far outnumber the damage, as no other encoding's do.
static NSString *DamagedUTF8Text(NSData *data) {
    const uint8_t *b = data.bytes;
    NSUInteger characters = 0, damaged = 0;
    NSMutableData *repaired = [NSMutableData dataWithCapacity:data.length];
    for (NSUInteger p = 0; p < data.length;) {
        NSUInteger count = UTF8Length(b, p, data.length);
        if (count == 0) {
            damaged++;
            // One mark for a run, so a cut character is one.
            p++;
            while (p < data.length && (b[p] & 0xC0) == 0x80) {
                p++;
            }
            [repaired appendBytes:"\xEF\xBF\xBD" length:3];
            continue;
        }
        characters += count > 1;
        [repaired appendBytes:b + p length:count];
        p += count;
    }
    return characters > damaged * 4 ? TextIn(repaired, NSUTF8StringEncoding) : nil;
}

// The text in the encoding an XML declaration names. Unicode ones are read by
// the checks before, whatever a declaration says.
static NSString *DeclaredText(NSData *data) {
    NSData *head = [data subdataWithRange:NSMakeRange(0, MIN(data.length, 200u))];
    NSString *text = TextIn(head, NSISOLatin1StringEncoding);
    NSRange declaration = [text rangeOfString:@"^\\s*<\\?xml[^>]*encoding\\s*=\\s*[\"'][A-Za-z0-9._:-]+"
                                      options:NSRegularExpressionSearch];
    if (declaration.location == NSNotFound) {
        return nil;
    }
    NSString *name = [[text substringWithRange:declaration]
        componentsSeparatedByCharactersInSet:[NSCharacterSet characterSetWithCharactersInString:@"\"'"]].lastObject;
    CFStringEncoding encoding = CFStringConvertIANACharSetNameToEncoding((__bridge CFStringRef)name);
    return encoding == kCFStringEncodingInvalidId ? nil : TextIn(data, Encoding(encoding));
}

// How much of the text's letters past ASCII are the commonest Cyrillic ones,
// in lower case. Only the right encoding makes most of them so. 0 for too few
// letters to tell.
static double CyrillicShare(NSString *text) {
    static NSCharacterSet *letters;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        letters = NSCharacterSet.letterCharacterSet;
    });
    NSUInteger total = 0, common = 0;
    for (NSUInteger index = 0; index < text.length; index++) {
        unichar c = [text characterAtIndex:index];
        // A box or a symbol where a letter should be counts against it too.
        if (c >= 0x80 && ([letters characterIsMember:c] || (c >= 0x2500 && c < 0x2600))) {
            total++;
            // о е а и н т с р в л
            common += c == 0x43E || c == 0x435 || c == 0x430 || c == 0x438 || c == 0x43D || c == 0x442 || c == 0x441
                || c == 0x440 || c == 0x432 || c == 0x43B;
        }
    }
    return total < 6 ? 0 : (double)common / total;
}

// YES for bytes that read as Windows-1255 Hebrew: every byte from 0xC0 is a
// Hebrew letter, and they outnumber ASCII letters outside the brackets, as no
// Latin text's accents do.
static BOOL LooksHebrew(NSData *data) {
    const uint8_t *b = data.bytes;
    NSUInteger hebrew = 0, ascii = 0;
    BOOL inside = NO;
    for (NSUInteger p = 0; p < data.length; p++) {
        inside = b[p] == '[' || b[p] == '<' || (inside && b[p] != ']' && b[p] != '>' && b[p] != '\n');
        if (b[p] >= 0xE0 && b[p] <= 0xFA) {
            hebrew++;
        } else if (b[p] >= 0x80 && b[p] != 0x91 && b[p] != 0x92 && b[p] != 0x93 && b[p] != 0x94 && b[p] != 0x96
                   && b[p] != 0x97 && b[p] != 0x85) {
            return NO;
        }
        ascii += !inside && ((b[p] | 0x20) >= 'a' && (b[p] | 0x20) <= 'z');
    }
    return hebrew >= 6 && hebrew > ascii;
}

static BOOL HasEastAsianText(NSString *text) {
    return [text rangeOfString:@"[\\u3040-\\u30FF\\u3400-\\u9FFF\\uAC00-\\uD7AF]"
                       options:NSRegularExpressionSearch].location != NSNotFound;
}

// The encoding Foundation picks over the whole file, kept only when it
// decodes without loss and encodes back to the same bytes. Foundation takes
// KOI8-R and DOS Cyrillic for other encodings, and Hebrew for Greek, so those
// are checked by their letters.
static NSString *GuessedText(NSData *data) {
    NSString *text = nil;
    BOOL lossy = YES;
    NSStringEncoding encoding = [NSString stringEncodingForData:data
                                                encodingOptions:@{NSStringEncodingDetectionAllowLossyKey: @NO}
                                                convertedString:&text
                                            usedLossyConversion:&lossy];
    if (encoding == 0 || lossy
        || ![[text dataUsingEncoding:encoding allowLossyConversion:NO] isEqualToData:data]) {
        text = nil;
    }
    if (text && HasEastAsianText(text)) {
        return text;
    }
    if (LooksHebrew(data)) {
        return TextIn(data, Encoding(kCFStringEncodingWindowsHebrew)) ?: text;
    }
    double best = MAX(text ? CyrillicShare(text) : 0, 0.5);
    static const CFStringEncoding cyrillic[] = {kCFStringEncodingWindowsCyrillic, kCFStringEncodingKOI8_R,
                                                kCFStringEncodingDOSRussian};
    for (size_t index = 0; index < sizeof cyrillic / sizeof *cyrillic; index++) {
        NSString *candidate = TextIn(data, Encoding(cyrillic[index]));
        double share = candidate ? CyrillicShare(candidate) : 0;
        if (share > best) {
            best = share;
            text = candidate;
        }
    }
    return text;
}

NSString *VibeLyricsTextFromData(NSData *data) {
    const uint8_t *b = data.bytes;
    if (data.length >= 4 && data.length % 4 == 0
        && (memcmp(b, "\xFF\xFE\x00\x00", 4) == 0 || memcmp(b, "\x00\x00\xFE\xFF", 4) == 0)) {
        NSString *text = TextIn(data, NSUTF32StringEncoding);
        if (text) {
            return text;
        }
    }
    // TRAP: ISO-2022-JP is all ASCII bytes, so it reads as UTF-8 too.
    if ([data rangeOfData:[NSData dataWithBytes:"\x1B$" length:2] options:0
                    range:NSMakeRange(0, data.length)].location != NSNotFound) {
        NSString *text = TextIn(data, NSISO2022JPStringEncoding);
        if (text) {
            return text;
        }
    }
    return VibeUnicodeTextFromData(data) ?: DamagedUTF8Text(data) ?: DeclaredText(data) ?: GuessedText(data)
        ?: VibeSingleByteTextFromData(data);
}
