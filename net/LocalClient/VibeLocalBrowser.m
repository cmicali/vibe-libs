#import "VibeLocalClient.h"

#import <Network/Network.h>
#import <arpa/inet.h>
#import <dns_sd.h>

static NSString *ServiceName(nw_browse_result_t result) {
    __attribute__((objc_precise_lifetime)) nw_endpoint_t endpoint = nw_browse_result_copy_endpoint(result);
    const char *name = nw_endpoint_get_bonjour_service_name(endpoint);
    return name ? [NSString stringWithUTF8String:name] : nil;
}

typedef void (^VibeServiceResolved)(NSString *, uint16_t);

static void DNSSD_API ServiceResolved(DNSServiceRef ref, DNSServiceFlags flags, uint32_t interface,
                                      DNSServiceErrorType error, const char *fullName, const char *target,
                                      uint16_t port, uint16_t length, const unsigned char *txt, void *context) {
    VibeServiceResolved reply = (__bridge VibeServiceResolved)context;
    NSString *host = !error && target ? [NSString stringWithUTF8String:target] : nil;
    if ([host hasSuffix:@"."]) host = [host substringToIndex:host.length - 1];
    reply(host, ntohs(port));
}

@implementation VibeLocalBrowser {
    NSString *_type;
    dispatch_queue_t _queue;
    nw_browser_t _browser;
    NSMutableDictionary<NSString *, nw_connection_t> *_resolving;
    NSMutableDictionary<NSString *, dispatch_source_t> *_lookups;
    NSUInteger _generation;
}

- (instancetype)initWithType:(NSString *)type queue:(dispatch_queue_t)queue {
    if ((self = [super init])) {
        _type = type.copy;
        _queue = queue;
        _resolving = [NSMutableDictionary dictionary];
        _lookups = [NSMutableDictionary dictionary];
    }
    return self;
}

- (void)cancelLookup:(NSString *)name {
    if (_lookups[name]) dispatch_source_cancel(_lookups[name]);
    [_lookups removeObjectForKey:name];
    nw_connection_t connection = _resolving[name];
    if (connection) nw_connection_cancel(connection);
    [_resolving removeObjectForKey:name];
}

- (void)remove:(NSString *)name {
    if (!name) return;
    [self cancelLookup:name];
    if (_changed) _changed(name, @{}, nil, 0);
}

// A saved endpoint should follow the service across address changes.
// Ask for the SRV target directly, without opening a TCP connection.
- (void)resolveHost:(NSString *)name info:(NSDictionary *)info {
    __weak VibeLocalBrowser *weakSelf = self;
    __block __weak dispatch_source_t active;
    VibeServiceResolved reply = ^(NSString *host, uint16_t port) {
        VibeLocalBrowser *browser = weakSelf;
        if (!browser || !active || browser->_lookups[name] != active) return;
        [browser cancelLookup:name];
        if (browser.changed) browser.changed(name, info, host.length ? host : nil, host.length ? port : 0);
    };
    DNSServiceRef ref = NULL;
    if (DNSServiceResolve(&ref, 0, kDNSServiceInterfaceIndexAny, name.UTF8String, _type.UTF8String,
                          "local.", ServiceResolved, (__bridge void *)reply)) {
        [self remove:name];
        return;
    }
    dispatch_source_t source = dispatch_source_create(DISPATCH_SOURCE_TYPE_READ, DNSServiceRefSockFD(ref), 0, _queue);
    _lookups[name] = active = source;
    dispatch_source_set_event_handler(source, ^{
        if (DNSServiceProcessResult(ref)) reply(nil, 0);
    });
    dispatch_source_set_cancel_handler(source, ^{ DNSServiceRefDeallocate(ref); });
    dispatch_activate(source);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 10 * NSEC_PER_SEC), _queue, ^{ reply(nil, 0); });
}

- (void)resolve:(nw_browse_result_t)result {
    NSString *name = ServiceName(result);
    if (!name) return;
    [self cancelLookup:name];
    NSMutableDictionary *info = [NSMutableDictionary dictionary];
    nw_txt_record_t txt = nw_browse_result_copy_txt_record_object(result);
    if (txt) nw_txt_record_apply(txt, ^bool(const char *key, nw_txt_record_find_key_t found,
                                           const uint8_t *value, size_t length) {
        NSString *field = [NSString stringWithUTF8String:key];
        if (field && value) info[field] = [NSData dataWithBytes:value length:length];
        return true;
    });
    if (_prefersHostName) {
        [self resolveHost:name info:info.copy];
        return;
    }
    nw_parameters_t params = nw_parameters_create_secure_tcp(NW_PARAMETERS_DISABLE_PROTOCOL,
                                                              NW_PARAMETERS_DEFAULT_CONFIGURATION);
    nw_protocol_stack_t stack = nw_parameters_copy_default_protocol_stack(params);
    nw_ip_options_set_version(nw_protocol_stack_copy_internet_protocol(stack), nw_ip_version_4);
    nw_connection_t connection = nw_connection_create(nw_browse_result_copy_endpoint(result), params);
    if (!connection) return;
    _resolving[name] = connection;
    nw_connection_set_queue(connection, _queue);
    __weak VibeLocalBrowser *weakSelf = self;
    __weak nw_connection_t weakConnection = connection;
    nw_connection_set_state_changed_handler(connection, ^(nw_connection_state_t state, nw_error_t error) {
        VibeLocalBrowser *browser = weakSelf;
        nw_connection_t active = weakConnection;
        if (!browser || !active || browser->_resolving[name] != active) return;
        if (state == nw_connection_state_failed) {
            [browser remove:name];
        } else if (state == nw_connection_state_ready) {
            nw_path_t path = nw_connection_copy_current_path(active);
            nw_endpoint_t endpoint = path ? nw_path_copy_effective_remote_endpoint(path) : nil;
            char *address = endpoint ? nw_endpoint_copy_address_string(endpoint) : NULL;
            uint16_t port = endpoint ? nw_endpoint_get_port(endpoint) : 0;
            struct in_addr ipv4;
            NSString *host = address && inet_pton(AF_INET, address, &ipv4) == 1 ? @(address) : nil;
            free(address);
            nw_connection_cancel(active);
            [browser->_resolving removeObjectForKey:name];
            if (browser.changed) browser.changed(name, info.copy, host, port);
        }
    });
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 10 * NSEC_PER_SEC), _queue, ^{
        VibeLocalBrowser *browser = weakSelf;
        if (browser && weakConnection && browser->_resolving[name] == weakConnection) [browser remove:name];
    });
    nw_connection_start(connection);
}

- (void)start {
    [self stop];
    nw_browse_descriptor_t descriptor = nw_browse_descriptor_create_bonjour_service(_type.UTF8String, "local.");
    nw_browse_descriptor_set_include_txt_record(descriptor, true);
    _browser = nw_browser_create(descriptor, NULL);
    NSUInteger generation = _generation;
    __weak VibeLocalBrowser *weakSelf = self;
    nw_browser_set_queue(_browser, _queue);
    nw_browser_set_state_changed_handler(_browser, ^(nw_browser_state_t state, nw_error_t error) {
        VibeLocalBrowser *browser = weakSelf;
        if (!browser || browser->_generation != generation) return;
        if (!browser.accessChanged) return;
        if (state == nw_browser_state_ready) {
            browser.accessChanged(NO);
        } else if (state == nw_browser_state_waiting || state == nw_browser_state_failed) {
            int code = error && nw_error_get_error_domain(error) == nw_error_domain_dns ? nw_error_get_error_code(error) : 0;
            browser.accessChanged(code == kDNSServiceErr_PolicyDenied || code == kDNSServiceErr_NotPermitted ||
                                  code == kDNSServiceErr_NoAuth);
        }
    });
    nw_browser_set_browse_results_changed_handler(_browser, ^(nw_browse_result_t old, nw_browse_result_t next, bool last) {
        VibeLocalBrowser *browser = weakSelf;
        if (!browser || browser->_generation != generation) return;
        if (old && (!next || ![ServiceName(old) isEqual:ServiceName(next)])) [browser remove:ServiceName(old)];
        if (next) [browser resolve:next];
    });
    nw_browser_start(_browser);
}

- (void)stop {
    _generation++;
    if (_browser) nw_browser_cancel(_browser);
    _browser = nil;
    for (nw_connection_t connection in _resolving.allValues) nw_connection_cancel(connection);
    [_resolving removeAllObjects];
    for (dispatch_source_t lookup in _lookups.allValues) dispatch_source_cancel(lookup);
    [_lookups removeAllObjects];
}

- (void)dealloc {
    [self stop];
}

@end
