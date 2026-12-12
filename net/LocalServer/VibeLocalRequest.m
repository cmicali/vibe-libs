#import "VibeLocalConnection.h"
#import <CFNetwork/CFNetwork.h>

@interface VibeLocalResponse (Reader)
- (NSData *)readAt:(uint64_t)offset length:(NSUInteger)length;
@end

static const size_t HeaderLimit = 32 * 1024;
static const size_t BodyLimit = 8 * 1024 * 1024;

@implementation VibeLocalRequest {
    VibeLocalConnection *_client;
    CFHTTPMessageRef _message;
    NSUInteger _received;
    NSUInteger _expected;
    BOOL _answered;
}

+ (void)serve:(VibeLocalConnection *)client route:(VibeLocalRoute)route {
    VibeLocalRequest *request = [self new];
    request->_client = client;
    dispatch_block_t ended = client.ended;
    client.ended = ^{
        ended();
        if (request.ended) request.ended();
        request.ended = nil;
    };
    request->_message = CFHTTPMessageCreateEmpty(NULL, true);
    request->_address = client.address;
    [client deadline:15];
    [request receive:route];
}

- (void)dealloc {
    if (_message) CFRelease(_message);
}

- (NSString *)header:(NSString *)name {
    return CFBridgingRelease(CFHTTPMessageCopyHeaderFieldValue(_message, (__bridge CFStringRef)name));
}

- (void)cancel {
    dispatch_async(_client.queue, ^{ [self->_client stop]; });
}

- (void)reject:(NSInteger)status {
    [self answer:[VibeLocalResponse status:status headers:@{} body:NSData.data]];
}

- (void)receive:(VibeLocalRoute)route {
    size_t limit = _method ? 65536 : MIN(8192, HeaderLimit - _received);
    nw_connection_receive(_client.connection, 1, (uint32_t)limit,
                          ^(dispatch_data_t content, nw_content_context_t context, bool complete, nw_error_t error) {
        if (self->_client.stopped) return;
        if (error || !content) return [self->_client stop];
        const void *bytes = NULL;
        size_t count = 0;
        __attribute__((objc_precise_lifetime)) dispatch_data_t mapped = dispatch_data_create_map(content, &bytes, &count);
        if (!mapped || !count || !CFHTTPMessageAppendBytes(self->_message, bytes, count)) return [self reject:400];
        self->_received += count;
        [self process:route complete:complete];
    });
}

+ (NSInteger)checkLength:(NSString *)length limit:(NSUInteger)limit {
    if (!length.length || length.length > 10) return 400;
    NSUInteger bytes = 0;
    for (NSUInteger i = 0; i < length.length; i++) {
        unichar digit = [length characterAtIndex:i];
        if (digit < '0' || digit > '9') return 400;
        bytes = bytes * 10 + digit - '0';
        if (bytes > MIN(limit, BodyLimit)) return 413;
    }
    return 0;
}

- (void)process:(VibeLocalRoute)route complete:(BOOL)complete {
    if (!_method) {
        if (!CFHTTPMessageIsHeaderComplete(_message)) {
            if (complete || _received >= HeaderLimit) return [self reject:400];
            return [self receive:route];
        }
        _method = CFBridgingRelease(CFHTTPMessageCopyRequestMethod(_message));
        _url = CFBridgingRelease(CFHTTPMessageCopyRequestURL(_message));
        if (!_method || !_url || [self header:@"Transfer-Encoding"]) return [self reject:400];
        NSString *length = [self header:@"Content-Length"];
        if (length) {
            NSUInteger limit = _client.bodyLimit ? _client.bodyLimit(self) : BodyLimit;
            NSInteger error = [VibeLocalRequest checkLength:length limit:limit];
            if (error) return [self reject:error];
            _expected = (NSUInteger)length.integerValue;
        }
        NSData *first = CFBridgingRelease(CFHTTPMessageCopyBody(_message));
        _received = first.length;
    }
    if (_received > _expected || (complete && _received < _expected)) return [self reject:400];
    if (_received < _expected) return [self receive:route];
    _body = CFBridgingRelease(CFHTTPMessageCopyBody(_message)) ?: NSData.data;
    if (_body.length != _expected) return [self reject:400];
    [_client deadline:125];
    route(self, ^(VibeLocalResponse *response) {
        dispatch_async(self->_client.queue, ^{ [self answer:response]; });
    });
}

- (void)answer:(VibeLocalResponse *)response {
    if (_answered || _client.stopped) return;
    _answered = YES;
    CFHTTPMessageRef head = CFHTTPMessageCreateResponse(NULL, response.status, NULL, kCFHTTPVersion1_1);
    [response.headers enumerateKeysAndObjectsUsingBlock:^(NSString *name, NSString *value, BOOL *stop) {
        CFHTTPMessageSetHeaderFieldValue(head, (__bridge CFStringRef)name, (__bridge CFStringRef)value);
    }];
    CFHTTPMessageSetHeaderFieldValue(head, CFSTR("Content-Length"), (__bridge CFStringRef)@(response.length).stringValue);
    CFHTTPMessageSetHeaderFieldValue(head, CFSTR("Connection"), CFSTR("close"));
    CFHTTPMessageSetHeaderFieldValue(head, CFSTR("Cache-Control"), CFSTR("no-store"));
    NSData *bytes = CFBridgingRelease(CFHTTPMessageCopySerializedMessage(head));
    CFRelease(head);
    [self send:bytes response:response sent:[_method isEqual:@"HEAD"] ? response.length : 0];
}

- (void)send:(NSData *)bytes response:(VibeLocalResponse *)response sent:(uint64_t)sent {
    if (_client.stopped) return;
    [_client deadline:30];
    dispatch_data_t data = dispatch_data_create(bytes.bytes, bytes.length, NULL, ^{ (void)bytes; });
    BOOL last = sent >= response.length;
    nw_content_context_t context = last ? NW_CONNECTION_FINAL_MESSAGE_CONTEXT : NW_CONNECTION_DEFAULT_MESSAGE_CONTEXT;
    if (![_method isEqual:@"HEAD"]) _bodyBytesSubmitted = sent;
    nw_connection_send(_client.connection, data, context, true, ^(nw_error_t error) {
        VibeLocalConnection *client = self->_client;
        if (error || client.stopped) return [client stop];
        if (last) {
            // A send completion means the stack consumed the bytes. Cancelling
            // here can discard the tail still waiting for its TCP acknowledgement.
            [client deadline:5];
            nw_connection_receive(client.connection, 1, 1, ^(dispatch_data_t ignored, nw_content_context_t reply,
                                                              bool complete, nw_error_t failure) {
                [client stop];
            });
            return;
        }
        NSUInteger count = (NSUInteger)MIN(256 * 1024, response.length - sent);
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            @autoreleasepool {
                NSData *piece = [response readAt:response.offset + sent length:count];
                dispatch_async(client.queue, ^{
                    if (piece.length != count) return [client stop];
                    [self send:piece response:response sent:sent + count];
                });
            }
        });
    });
}

@end
