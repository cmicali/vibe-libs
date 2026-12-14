#import "VibeLocalConnection.h"
#import <dns_sd.h>

@implementation VibeLocalServer {
    sec_identity_t _identity;
    dispatch_queue_t _queue;
    nw_listener_t _http;
    nw_listener_t _events;
    NSMutableDictionary<NSString *, VibeLocalRoute> *_routes;
    NSMutableSet<VibeLocalConnection *> *_clients;
    NSMutableDictionary<NSString *, id> *_upgrades;
    dispatch_block_t _ready;
    uint16_t _requested;
    NSUInteger _generation;
}

- (instancetype)initWithIdentity:(SecIdentityRef)identity queue:(dispatch_queue_t)queue {
    if ((self = [super init])) {
        _identity = sec_identity_create(identity);
        _queue = queue;
        _routes = [NSMutableDictionary dictionary];
        _clients = [NSMutableSet set];
        _upgrades = [NSMutableDictionary dictionary];
        _serviceInfo = @{};
    }
    return self;
}

- (void)mount:(NSString *)prefix handler:(VibeLocalRoute)handler {
    NSParameterAssert([prefix hasPrefix:@"/"] && [prefix hasSuffix:@"/"]);
    _routes[prefix] = [handler copy];
}

- (void)route:(VibeLocalRequest *)request reply:(VibeLocalReply)reply {
    NSString *path = request.url.path;
    NSString *match = nil;
    for (NSString *prefix in _routes) {
        if ([path hasPrefix:prefix] && prefix.length > match.length) match = prefix;
    }
    if (match) _routes[match](request, reply);
    else reply([VibeLocalResponse status:404 headers:@{} body:NSData.data]);
}

- (void)startOnPort:(uint16_t)port ready:(dispatch_block_t)ready {
    [self stop];
    _requested = port;
    _ready = [ready copy];
    if (_opened && _acceptUpgrade) _events = [self listen:YES port:0];
    else _http = [self listen:NO port:port];
}

- (void)stop {
    _generation++;
    if (_http) nw_listener_cancel(_http);
    if (_events) nw_listener_cancel(_events);
    _events = nil;
    _http = nil;
    _ready = nil;
    _port = _eventsPort = 0;
    [_upgrades removeAllObjects];
    for (VibeLocalConnection *client in _clients.allObjects) [client stop];
}

- (void)fail:(NSInteger)code {
    [self stop];
    if (_failed) _failed(code);
}

- (id)callerForConnection:(nw_connection_t)connection {
    nw_protocol_metadata_t metadata = nw_connection_copy_protocol_metadata(connection, nw_protocol_copy_ws_definition());
    nw_ws_response_t response = metadata ? nw_ws_metadata_copy_server_response(metadata) : nil;
    if (!response) return nil;
    __block NSString *identifier = nil;
    nw_ws_response_enumerate_additional_headers(response, ^bool(const char *name, const char *value) {
        if (!strcasecmp(name, "X-Upgrade-ID")) identifier = @(value);
        return true;
    });
    if (!identifier) return nil;
    id caller = _upgrades[identifier];
    [_upgrades removeObjectForKey:identifier];
    return caller;
}

- (void)accept:(nw_connection_t)connection events:(BOOL)events {
    VibeLocalConnection *client = [[VibeLocalConnection alloc] initWithConnection:connection queue:_queue];
    if (![VibeLocalConnection canAcceptAddress:client.address clients:_clients]) return nw_connection_cancel(connection);
    client.bodyLimit = _bodyLimit;
    [_clients addObject:client];
    __weak VibeLocalConnection *weakClient = client;
    __weak VibeLocalServer *weakSelf = self;
    client.ended = ^{
        VibeLocalServer *server = weakSelf;
        if (server) [server->_clients removeObject:weakClient];
    };
    [client start:^{
        VibeLocalServer *server = weakSelf;
        if (!server) return [weakClient stop];
        if (events) {
            id caller = [server callerForConnection:weakClient.connection];
            if (!caller) return [weakClient stop];
            [VibeLocalSocket serve:weakClient opened:^(VibeLocalSocket *socket) {
                server.opened(socket, caller);
            }];
            return;
        }
        [VibeLocalRequest serve:weakClient route:^(VibeLocalRequest *request, VibeLocalReply reply) {
            [weakSelf route:request reply:reply];
        }];
    }];
}

- (nw_listener_t)listen:(BOOL)events port:(uint16_t)port {
    sec_identity_t identity = _identity;
    nw_parameters_t parameters = nw_parameters_create_secure_tcp(^(nw_protocol_options_t tls) {
        sec_protocol_options_t options = nw_tls_copy_sec_protocol_options(tls);
        sec_protocol_options_set_local_identity(options, identity);
        sec_protocol_options_set_min_tls_protocol_version(options, tls_protocol_version_TLSv13);
        sec_protocol_options_add_tls_application_protocol(options, "http/1.1");
    }, NW_PARAMETERS_DEFAULT_CONFIGURATION);
    if (_loopbackOnly) {
        nw_parameters_set_local_endpoint(parameters, nw_endpoint_create_host("127.0.0.1", @(port).stringValue.UTF8String));
    } else if (_requiredInterface) {
        nw_parameters_require_interface(parameters, _requiredInterface);
    }
    if (events) {
        nw_protocol_options_t ws = nw_ws_create_options(nw_ws_version_13);
        nw_ws_options_set_auto_reply_ping(ws, true);
        nw_ws_options_set_maximum_message_size(ws, 256 * 1024);
        id (^approve)(NSDictionary *) = _acceptUpgrade;
        NSMutableDictionary *upgrades = _upgrades;
        dispatch_queue_t queue = _queue;
        nw_ws_options_set_client_request_handler(ws, _queue, ^nw_ws_response_t(nw_ws_request_t request) {
            NSMutableDictionary *headers = [NSMutableDictionary dictionary];
            __block BOOL valid = YES;
            nw_ws_request_enumerate_additional_headers(request, ^bool(const char *name, const char *value) {
                NSString *field = [NSString stringWithUTF8String:name].lowercaseString;
                NSString *text = [NSString stringWithUTF8String:value];
                valid = field && text && !headers[field];
                if (valid) headers[field] = text;
                return valid;
            });
            id caller = valid ? approve(headers.copy) : nil;
            if (!caller || upgrades.count >= 64) return nw_ws_response_create(nw_ws_response_status_reject, NULL);
            // The upgrade callback has no connection. Match by the server's
            // response metadata, never by order, address, or a client's claim.
            NSString *identifier = NSUUID.UUID.UUIDString;
            upgrades[identifier] = caller;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 10 * NSEC_PER_SEC), queue, ^{
                [upgrades removeObjectForKey:identifier];
            });
            nw_ws_response_t response = nw_ws_response_create(nw_ws_response_status_accept, NULL);
            nw_ws_response_add_additional_header(response, "X-Upgrade-ID", identifier.UTF8String);
            return response;
        });
        nw_protocol_stack_prepend_application_protocol(nw_parameters_copy_default_protocol_stack(parameters), ws);
    }
    nw_listener_t listener = port && !_loopbackOnly ?
        nw_listener_create_with_port(@(port).stringValue.UTF8String, parameters) : nw_listener_create(parameters);
    if (!listener) {
        [self fail:EINVAL];
        return nil;
    }
    if (!_loopbackOnly && !events && _serviceType) {
        nw_advertise_descriptor_t ad = nw_advertise_descriptor_create_bonjour_service(_serviceName.UTF8String,
                                                                                     _serviceType.UTF8String, NULL);
        nw_txt_record_t txt = nw_txt_record_create_dictionary();
        [_serviceInfo enumerateKeysAndObjectsUsingBlock:^(NSString *key, NSData *data, BOOL *stop) {
            nw_txt_record_set_key(txt, key.UTF8String, data.bytes, data.length);
        }];
        nw_advertise_descriptor_set_txt_record_object(ad, txt);
        nw_listener_set_advertise_descriptor(listener, ad);
    }
    nw_listener_set_queue(listener, _queue);
    NSUInteger generation = _generation;
    __weak VibeLocalServer *weakSelf = self;
    nw_listener_set_new_connection_handler(listener, ^(nw_connection_t connection) {
        VibeLocalServer *server = weakSelf;
        if (!server || generation != server->_generation) return nw_connection_cancel(connection);
        [server accept:connection events:events];
    });
    nw_listener_set_state_changed_handler(listener, ^(nw_listener_state_t state, nw_error_t error) {
        VibeLocalServer *server = weakSelf;
        if (!server || generation != server->_generation) return;
        if (state == nw_listener_state_waiting && error && nw_error_get_error_domain(error) == nw_error_domain_dns) {
            int code = nw_error_get_error_code(error);
            if (code == kDNSServiceErr_PolicyDenied || code == kDNSServiceErr_NotPermitted ||
                code == kDNSServiceErr_NoAuth) [server fail:code];
        } else if (state == nw_listener_state_failed) {
            int code = error ? nw_error_get_error_code(error) : EIO;
            if (port && code == EADDRINUSE) {
                nw_listener_cancel(server->_http);
                server->_http = [server listen:NO port:0];
            } else {
                [server fail:code];
            }
        } else if (state == nw_listener_state_ready && server->_ready) {
            if (events) {
                server->_eventsPort = nw_listener_get_port(server->_events);
                server->_http = [server listen:NO port:server->_requested];
            } else {
                server->_port = nw_listener_get_port(server->_http);
                dispatch_block_t ready = server->_ready;
                server->_ready = nil;
                ready();
            }
        }
    });
    nw_listener_start(listener);
    return listener;
}

@end
