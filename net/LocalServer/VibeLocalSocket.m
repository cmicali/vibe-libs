#import "VibeLocalConnection.h"

@implementation VibeLocalSocket {
    VibeLocalConnection *_client;
    dispatch_source_t _ping;
    NSUInteger _code;
    NSUInteger _pending;
    BOOL _closing;
    BOOL _awaitingPong;
}

+ (void)serve:(VibeLocalConnection *)client opened:(void (^)(VibeLocalSocket *))opened {
    VibeLocalSocket *socket = [self new];
    socket->_client = client;
    socket->_ping = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, client.queue);
    __weak VibeLocalSocket *weakSocket = socket;
    dispatch_source_set_event_handler(socket->_ping, ^{ [weakSocket ping]; });
    dispatch_resume(socket->_ping);
    dispatch_block_t ended = client.ended;
    client.ended = ^{
        ended();
        dispatch_source_cancel(socket->_ping);
        if (socket.closed) socket.closed(socket->_code);
        socket.received = nil;
        socket.closed = nil;
    };
    [client deadline:5];
    opened(socket);
    [socket receive];
}

- (void)active {
    if (_client.stopped || _closing || _awaitingPong) return;
    [_client deadline:16];
    // Ping earlier so a roaming peer has ten seconds to reply within the same fifteen-second limit.
    dispatch_source_set_timer(_ping, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC),
                              DISPATCH_TIME_FOREVER, NSEC_PER_SEC / 10);
}

- (void)ping {
    if (_client.stopped || _closing || _awaitingPong) return;
    _awaitingPong = YES;
    [_client deadline:10];
    nw_protocol_metadata_t metadata = nw_ws_create_metadata(nw_ws_opcode_ping);
    __weak VibeLocalSocket *weakSelf = self;
    nw_ws_metadata_set_pong_handler(metadata, _client.queue, ^(nw_error_t error) {
        VibeLocalSocket *socket = weakSelf;
        if (!socket) return;
        if (error) return [socket->_client stop];
        socket->_awaitingPong = NO;
        [socket active];
    });
    [self send:NSData.data metadata:metadata closing:NO];
}

- (void)receive {
    if (_client.stopped || _closing) return;
    nw_connection_receive_message(_client.connection, ^(dispatch_data_t data, nw_content_context_t context,
                                                        bool complete, nw_error_t error) {
        if (self->_client.stopped || self->_closing) return;
        nw_protocol_metadata_t metadata = context ?
            nw_content_context_copy_protocol_metadata(context, nw_protocol_copy_ws_definition()) : nil;
        if (error || !metadata) return [self->_client stop];
        nw_ws_opcode_t opcode = nw_ws_metadata_get_opcode(metadata);
        if (opcode == nw_ws_opcode_close) {
            self->_code = nw_ws_metadata_get_close_code(metadata);
            return [self->_client stop];
        }
        if (opcode == nw_ws_opcode_text && data) {
            const void *bytes = NULL;
            size_t count = 0;
            __attribute__((objc_precise_lifetime)) dispatch_data_t mapped = dispatch_data_create_map(data, &bytes, &count);
            if (!mapped) return [self->_client stop];
            [self active];
            if (self.received) self.received([NSData dataWithBytes:bytes length:count]);
        } else if (opcode != nw_ws_opcode_ping && opcode != nw_ws_opcode_pong) {
            return [self closeWithCode:1003];
        }
        [self receive];
    });
}

- (void)sendText:(NSData *)text {
    if (!_closing) [self send:text metadata:nw_ws_create_metadata(nw_ws_opcode_text) closing:NO];
}

- (void)closeWithCode:(NSUInteger)code {
    if (_client.stopped || _closing) return;
    _closing = YES;
    _code = code;
    [_client deadline:2];
    nw_protocol_metadata_t metadata = nw_ws_create_metadata(nw_ws_opcode_close);
    nw_ws_metadata_set_close_code(metadata, (nw_ws_close_code_t)code);
    [self send:NSData.data metadata:metadata closing:YES];
}

- (void)send:(NSData *)bytes metadata:(nw_protocol_metadata_t)metadata closing:(BOOL)closing {
    if (_client.stopped) return;
    if (_pending >= 32) return [_client stop];
    _pending++;
    nw_content_context_t context = nw_content_context_create("message");
    nw_content_context_set_metadata_for_protocol(context, metadata);
    dispatch_data_t data = dispatch_data_create(bytes.bytes, bytes.length, NULL, ^{ (void)bytes; });
    nw_connection_send(_client.connection, data, context, true, ^(nw_error_t error) {
        self->_pending--;
        if (error || closing) [self->_client stop];
    });
}

@end
