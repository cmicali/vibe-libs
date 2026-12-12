#import "VibeLocalConnection.h"

@implementation VibeLocalConnection {
    dispatch_source_t _timer;
}

- (instancetype)initWithConnection:(nw_connection_t)connection queue:(dispatch_queue_t)queue {
    if ((self = [super init])) {
        _connection = connection;
        char *address = nw_endpoint_copy_address_string(nw_connection_copy_endpoint(connection));
        _address = address ? @(address) : @"";
        free(address);
        _queue = queue;
    }
    return self;
}

+ (BOOL)canAcceptAddress:(NSString *)address clients:(NSSet<VibeLocalConnection *> *)clients {
    if (clients.count >= 64) return NO;
    NSUInteger count = 0;
    for (VibeLocalConnection *other in clients) {
        if ([other.address isEqual:address] && ++count >= 8) return NO;
    }
    return YES;
}

- (void)start:(dispatch_block_t)ready {
    __weak VibeLocalConnection *weakSelf = self;
    _timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, _queue);
    dispatch_source_set_event_handler(_timer, ^{ [weakSelf stop]; });
    [self deadline:10];
    dispatch_resume(_timer);
    nw_connection_set_queue(_connection, _queue);
    __block dispatch_block_t start = ready;
    nw_connection_set_state_changed_handler(_connection, ^(nw_connection_state_t state, nw_error_t error) {
        VibeLocalConnection *client = weakSelf;
        if (!client || client.stopped) return;
        if (state == nw_connection_state_ready && start) {
            start();
            start = nil;
        } else if (state == nw_connection_state_failed || state == nw_connection_state_cancelled) {
            start = nil;
            [client stop];
        }
    });
    nw_connection_start(_connection);
}

- (void)deadline:(NSUInteger)seconds {
    if (!_stopped) dispatch_source_set_timer(_timer, dispatch_time(DISPATCH_TIME_NOW, seconds * NSEC_PER_SEC),
                                             DISPATCH_TIME_FOREVER, NSEC_PER_SEC / 10);
}

- (void)stop {
    if (_stopped) return;
    _stopped = YES;
    dispatch_source_cancel(_timer);
    nw_connection_cancel(_connection);
    if (_ended) _ended();
    _ended = nil;
}

@end
