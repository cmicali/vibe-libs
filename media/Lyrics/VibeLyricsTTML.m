//
//  VibeLyricsTTML.m
//  vibe-libs
//

#import "VibeLyricsTTML.h"

#import "VibeLyricsBuilder.h"
#import "VibeLyricsReader.h"
#import "VibeLyricsScan.h"

BOOL VibeLyricsTextIsTTML(NSString *text) {
    NSString *head = [text substringToIndex:MIN(text.length, 4096u)];
    NSString *trimmed = [head stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    return ([trimmed hasPrefix:@"<"] || [trimmed hasPrefix:@"\uFEFF<"])
        && [head rangeOfString:@"<([A-Za-z]+:)?tt[\\s>]" options:NSRegularExpressionSearch].location != NSNotFound;
}

// A TTML time: a clock time, or a number with h, m, s, or ms. A clock time's
// frames are dropped. Ticks and frames alone need the document's rates, and
// read as no time.
static BOOL ReadTTMLTime(NSString *value, int64_t *milliseconds) {
    NSUInteger length = value.length, p = 0, parts = 0;
    if (length == 0 || length > 64) {
        return NO;
    }
    unichar c[64];
    [value getCharacters:c range:NSMakeRange(0, length)];
    if (!VibeLyricsReadClock(c, &p, length, milliseconds, &parts)) {
        return NO;
    }
    if (parts > 1 || p == length) {
        return p == length || c[p] == ':';
    }
    NSString *unit = [value substringFromIndex:p];
    if ([unit isEqualToString:@"ms"]) {
        *milliseconds /= 1000;
    } else if ([unit isEqualToString:@"m"]) {
        *milliseconds *= 60;
    } else if ([unit isEqualToString:@"h"]) {
        *milliseconds *= 3600;
    } else if (![unit isEqualToString:@"s"]) {
        return NO;
    }
    return YES;
}

// A name without its namespace prefix, which each file may choose.
static NSString *LocalName(NSString *name) {
    NSUInteger colon = [name rangeOfString:@":"].location;
    return colon == NSNotFound ? name : [name substringFromIndex:colon + 1];
}

@interface VibeLyricsTTMLReader : NSObject <NSXMLParserDelegate>
@end

@implementation VibeLyricsTTMLReader {
    VibeLyricsBuilder *_builder;
    BOOL _overLimit;
    BOOL _inLine;
    // How many elements deep a left out span is, or 0.
    NSUInteger _skipped;
    int64_t _start, _end, _wordEnd;
    // The end the last word gave, or INT64_MAX.
    int64_t _previousEnd;
    BOOL _hasStart;
    NSMutableData *_text;
    NSMutableData *_words;
}

- (instancetype)initWithBuilder:(VibeLyricsBuilder *)builder {
    self = [super init];
    if (self) {
        _builder = builder;
        _text = [NSMutableData data];
        _words = [NSMutableData data];
    }
    return self;
}

- (BOOL)overLimit {
    return _overLimit;
}

static BOOL IsLeftOut(NSDictionary<NSString *, NSString *> *attributes) {
    for (NSString *key in attributes) {
        NSString *name = LocalName(key), *value = attributes[key];
        if ([name isEqualToString:@"role"]
            && ([value containsString:@"x-bg"] || [value containsString:@"x-translation"]
                || [value containsString:@"x-roman"])) {
            return YES;
        }
        if ([name isEqualToString:@"ruby"] && [value hasPrefix:@"text"]) {
            return YES;
        }
    }
    return NO;
}

- (void)parser:(NSXMLParser *)parser
    didStartElement:(NSString *)element
       namespaceURI:(NSString *)uri
      qualifiedName:(NSString *)qualified
         attributes:(NSDictionary<NSString *, NSString *> *)attributes {
    if (_skipped > 0) {
        _skipped++;
        return;
    }
    NSString *name = LocalName(element);
    if ([name isEqualToString:@"p"]) {
        _inLine = YES;
        _text.length = 0;
        _words.length = 0;
        _hasStart = ReadTTMLTime(attributes[@"begin"], &_start);
        if (!ReadTTMLTime(attributes[@"end"], &_end)) {
            _end = VibeLyricsNoEnd;
        }
        _wordEnd = VibeLyricsNoEnd;
        _previousEnd = INT64_MAX;
    } else if (_inLine && [name isEqualToString:@"br"]) {
        [self parser:parser foundCharacters:@" "];
    } else if (_inLine) {
        if (IsLeftOut(attributes)) {
            _skipped = 1;
            return;
        }
        VibeLyricsWordTime word = {0, _text.length / sizeof(unichar)};
        if (ReadTTMLTime(attributes[@"begin"], &word.milliseconds)) {
            // A pause after a word is a word with no text, as LRC writes one.
            if (_previousEnd < word.milliseconds) {
                VibeLyricsWordTime pause = {_previousEnd, word.at};
                [_words appendBytes:&pause length:sizeof pause];
            }
            [_words appendBytes:&word length:sizeof word];
            if (ReadTTMLTime(attributes[@"end"], &_previousEnd)) {
                _wordEnd = MAX(_wordEnd, _previousEnd);
            } else {
                _previousEnd = INT64_MAX;
            }
        }
    }
}

// Runs of space count as one, since a file may be indented.
- (void)parser:(NSXMLParser *)parser foundCharacters:(NSString *)string {
    if (!_inLine || _skipped > 0) {
        return;
    }
    if (_text.length / sizeof(unichar) + string.length > VibeLyricsMaxFileBytes) {
        _overLimit = YES;
        [parser abortParsing];
        return;
    }
    for (NSUInteger index = 0; index < string.length; index++) {
        unichar character = [string characterAtIndex:index];
        if (character == ' ' || character == '\t' || character == '\n' || character == '\r') {
            NSUInteger length = _text.length / sizeof(unichar);
            if (length == 0 || ((const unichar *)_text.bytes)[length - 1] == ' ') {
                continue;
            }
            character = ' ';
        }
        [_text appendBytes:&character length:sizeof character];
    }
}

- (void)parser:(NSXMLParser *)parser foundCDATA:(NSData *)block {
    NSString *string = [[NSString alloc] initWithData:block encoding:NSUTF8StringEncoding];
    if (string) {
        [self parser:parser foundCharacters:string];
    }
}

- (void)parser:(NSXMLParser *)parser
    didEndElement:(NSString *)element
     namespaceURI:(NSString *)uri
    qualifiedName:(NSString *)qualified {
    if (_skipped > 0) {
        _skipped--;
        return;
    }
    if (!_inLine || ![LocalName(element) isEqualToString:@"p"]) {
        return;
    }
    _inLine = NO;
    NSUInteger length = _text.length / sizeof(unichar);
    if (!_hasStart && _words.length > 0) {
        _start = ((const VibeLyricsWordTime *)_words.bytes)[0].milliseconds;
        _hasStart = YES;
    }
    if (!_hasStart) {
        [_builder addPlainText:_text.bytes length:length];
        return;
    }
    if (_wordEnd != VibeLyricsNoEnd) {
        VibeLyricsWordTime closing = {_wordEnd, length};
        [_words appendBytes:&closing length:sizeof closing];
    }
    if (![_builder addText:_text.bytes length:length words:_words.bytes
                 wordCount:_words.length / sizeof(VibeLyricsWordTime) starts:&_start startCount:1
                       end:_end != VibeLyricsNoEnd ? _end : _wordEnd]) {
        _overLimit = YES;
        [parser abortParsing];
    }
}

@end

BOOL VibeLyricsReadTTML(NSString *text, VibeLyricsBuilder *builder) {
    // The text is decoded already, so a declaration that names the file's
    // encoding would be wrong of the UTF-8 the parser gets.
    NSRange opening = [text rangeOfString:@"<"];
    NSString *body = opening.location == NSNotFound ? text : [text substringFromIndex:opening.location];
    if ([body hasPrefix:@"<?xml"]) {
        NSRange close = [body rangeOfString:@"?>"];
        body = close.location == NSNotFound ? body : [body substringFromIndex:NSMaxRange(close)];
        body = [body stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    }
    // An & written as itself would end the parse.
    body = [body stringByReplacingOccurrencesOfString:@"&(?!#?[A-Za-z0-9]{1,32};)" withString:@"&amp;"
                                              options:NSRegularExpressionSearch range:NSMakeRange(0, body.length)];
    NSXMLParser *parser = [[NSXMLParser alloc] initWithData:[body dataUsingEncoding:NSUTF8StringEncoding
                                                               allowLossyConversion:YES]];
    parser.shouldResolveExternalEntities = NO;
    VibeLyricsTTMLReader *reader = [[VibeLyricsTTMLReader alloc] initWithBuilder:builder];
    parser.delegate = reader;
    // A cut or damaged file keeps the lines read before the damage.
    [parser parse];
    return !reader.overLimit;
}
