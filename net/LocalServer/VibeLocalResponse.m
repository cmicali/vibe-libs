#import "VibeLocalServer.h"

static BOOL Number(NSString *text, uint64_t *result) {
    if (!text.length) return NO;
    uint64_t n = 0;
    for (NSUInteger i = 0; i < text.length; i++) {
        unichar c = [text characterAtIndex:i];
        if (c < '0' || c > '9' || n > (UINT64_MAX - (c - '0')) / 10) return NO;
        n = n * 10 + (c - '0');
    }
    *result = n;
    return YES;
}

@implementation VibeLocalResponse {
    VibeLocalRead _reader;
}

+ (instancetype)status:(NSInteger)status headers:(NSDictionary *)headers body:(NSData *)body {
    VibeLocalResponse *response = [self new];
    response->_status = status;
    response->_headers = headers.copy;
    NSData *bytes = body.copy;
    response->_length = bytes.length;
    response->_reader = ^NSData *(uint64_t offset, NSUInteger length) {
        return [bytes subdataWithRange:NSMakeRange((NSUInteger)offset, length)];
    };
    return response;
}

+ (instancetype)fileOfSize:(uint64_t)size version:(NSString *)version range:(NSString *)range
                   ifRange:(NSString *)ifRange read:(VibeLocalRead)read {
    VibeLocalResponse *response = [self new];
    response->_reader = [read copy];
    response->_length = size;
    response->_status = 200;
    NSMutableDictionary *headers = [@{@"ETag":version, @"Accept-Ranges":@"bytes",
                                       @"Content-Type":@"application/octet-stream"} mutableCopy];
    if ([range hasPrefix:@"bytes="] && (!ifRange || [ifRange isEqual:version])) {
        NSArray<NSString *> *parts = [[range substringFromIndex:6] componentsSeparatedByString:@"-"];
        uint64_t start = 0, last = size ? size - 1 : 0;
        BOOL valid = parts.count == 2 && size;
        if (valid && !parts.firstObject.length) {
            uint64_t suffix;
            valid = Number(parts.lastObject, &suffix) && suffix;
            if (valid) start = size - MIN(suffix, size);
        } else if (valid) {
            valid = Number(parts.firstObject, &start) && start < size &&
                    (!parts.lastObject.length || Number(parts.lastObject, &last)) && last >= start;
        }
        if (valid) {
            last = MIN(last, size - 1);
            response->_offset = start;
            response->_length = last - start + 1;
            response->_status = 206;
            headers[@"Content-Range"] = [NSString stringWithFormat:@"bytes %llu-%llu/%llu", start, last, size];
        } else {
            response->_length = 0;
            response->_status = 416;
            headers[@"Content-Range"] = [NSString stringWithFormat:@"bytes */%llu", size];
        }
    }
    response->_headers = headers.copy;
    return response;
}

- (NSData *)readAt:(uint64_t)offset length:(NSUInteger)length {
    return _reader(offset, length);
}

@end
