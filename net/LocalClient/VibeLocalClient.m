#import "VibeLocalClient.h"

#import "HTTPTransferClientInternal.h"
#import "VibePairing.h"
#import <arpa/inet.h>

@interface VibePinnedTransfer : HTTPTransferClient
@property (nonatomic, copy) BOOL (^approve)(NSData *);
@property (nonatomic, copy) NSString *header;
@property (nonatomic, copy) NSString *token;
@property (atomic) BOOL refused;
@property (nonatomic) BOOL closed;
@end

@implementation VibePinnedTransfer

- (void)answerChallenge:(NSURLAuthenticationChallenge *)challenge
             completion:(void (^)(NSURLSessionAuthChallengeDisposition, NSURLCredential *))completion {
    SecTrustRef trust = challenge.protectionSpace.serverTrust;
    SecKeyRef key = trust ? SecTrustCopyKey(trust) : NULL;
    NSData *hash = key ? VibePairingPublicKeyHash(key) : nil;
    if (key) CFRelease(key);
    BOOL accepted;
    @synchronized (self) {
        accepted = !self.refused && hash && _approve(hash);
        if (!accepted) self.refused = YES;
    }
    if (accepted) completion(NSURLSessionAuthChallengeUseCredential, [NSURLCredential credentialForTrust:trust]);
    else completion(NSURLSessionAuthChallengeCancelAuthenticationChallenge, nil);
}

- (void)makeRequestForTarget:(id)target state:(NSMutableDictionary *)state
                  completion:(void (^)(NSMutableURLRequest *, NSError *))completion {
    [super makeRequestForTarget:target state:state completion:^(NSMutableURLRequest *request, NSError *error) {
        // A delayed range retry can outlive the connection. The completion
        // creates its task synchronously, so keep close out until it returns.
        @synchronized (self) {
            if (!self.closed) {
                if (request && self.token) [request setValue:self.token forHTTPHeaderField:self.header];
                return completion(request, error);
            }
        }
        completion(nil, [self cancelledError]);
    }];
}

- (NSString *)descriptionOfTarget:(id)target {
    return @"local file";
}

@end

@implementation VibeLocalClient {
    NSString *_address;
    uint16_t _port;
    VibePinnedTransfer *_http;
}

- (instancetype)initWithAddress:(NSString *)address port:(uint16_t)port approveKey:(BOOL (^)(NSData *))approve {
    struct in_addr ipv4;
    if (!address.length || !port || !approve || inet_pton(AF_INET, address.UTF8String, &ipv4) != 1) return nil;
    char canonical[INET_ADDRSTRLEN];
    if (!inet_ntop(AF_INET, &ipv4, canonical, sizeof canonical) || ![address isEqual:@(canonical)]) return nil;
    if ((self = [super init])) {
        _address = address.copy;
        _port = port;
        NSURLSessionConfiguration *config = NSURLSessionConfiguration.ephemeralSessionConfiguration;
        config.URLCredentialStorage = nil;
        config.HTTPCookieStorage = nil;
        config.URLCache = nil;
        config.timeoutIntervalForRequest = 125;
        config.TLSMinimumSupportedProtocolVersion = tls_protocol_version_TLSv13;
        _http = [[VibePinnedTransfer alloc] initWithConfiguration:config];
        _http.approve = approve;
        __weak VibePinnedTransfer *weakHTTP = _http;
        NSString *host = _address;
        _http.allowsURL = ^BOOL(NSURL *from, NSURL *url) {
            return !from && !weakHTTP.refused && [url.scheme isEqual:@"https"] && [url.host isEqual:host] &&
                   url.port.integerValue == port && !url.user && !url.password;
        };
    }
    return self;
}

- (instancetype)initWithAddress:(NSString *)address port:(uint16_t)port pin:(NSData *)hash
                          header:(NSString *)header token:(NSString *)token {
    if (hash.length != 32 || !header.length || !token.length ||
        [header rangeOfCharacterFromSet:NSCharacterSet.controlCharacterSet].location != NSNotFound ||
        [token rangeOfCharacterFromSet:NSCharacterSet.controlCharacterSet].location != NSNotFound) return nil;
    NSData *pin = hash.copy;
    self = [self initWithAddress:address port:port approveKey:^BOOL(NSData *observed) {
        return VibePairingEqual(pin, observed);
    }];
    if (self) {
        _http.header = header;
        _http.token = token;
    }
    return self;
}

+ (NSString *)versionOfFile:(NSURL *)url {
    return VibeHTTPVersionOfFile(url);
}

+ (NSInteger)statusOfDownloadError:(NSError *)error {
    return [error.userInfo[VibeHTTPErrorStatusCodeKey] integerValue];
}

- (BOOL)refusedKey {
    return _http.refused;
}

- (NSMutableURLRequest *)request:(NSString *)path port:(uint16_t)port socket:(BOOL)socket {
    if (!port || self.refusedKey || ![path hasPrefix:@"/"] || [path hasPrefix:@"//"] ||
        [path containsString:@"\\"] || [path containsString:@"#"] ||
        [path rangeOfCharacterFromSet:NSCharacterSet.controlCharacterSet].location != NSNotFound) return nil;
    NSString *scheme = socket ? @"wss" : @"https";
    NSString *text = [NSString stringWithFormat:@"%@://%@:%u%@", scheme, _address, port, path];
    NSURL *url = [NSURL URLWithString:text];
    if (![url.host isEqual:_address] || url.port.integerValue != port || url.user || url.password) return nil;
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:url];
    request.timeoutInterval = socket ? 10 : 125;
    if (_http.token) [request setValue:_http.token forHTTPHeaderField:_http.header];
    return request;
}

- (NSURLSessionDataTask *)call:(NSString *)method path:(NSString *)path body:(NSData *)body
                    completion:(VibeLocalResult)completion {
    NSMutableURLRequest *request = [self request:path port:_port socket:NO];
    if (!request || ![@[@"GET", @"POST", @"PUT", @"DELETE"] containsObject:method]) {
        completion(nil, nil, [NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorBadURL userInfo:nil]);
        return nil;
    }
    request.HTTPMethod = method;
    request.HTTPBody = body;
    if (body) [request setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    @synchronized (_http) {
        if (!_http.closed) {
            NSURLSessionDataTask *task = [_http.callSession dataTaskWithRequest:request
                                                             completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
                completion((NSHTTPURLResponse *)response, data, error);
            }];
            [task resume];
            return task;
        }
    }
    completion(nil, nil, [NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorCancelled userInfo:nil]);
    return nil;
}

- (NSURLSessionWebSocketTask *)openSocket:(NSString *)path port:(uint16_t)port {
    NSMutableURLRequest *request = [self request:path port:port socket:YES];
    if (!request || !_http.token) return nil;
    @synchronized (_http) {
        if (_http.closed) return nil;
        NSURLSessionWebSocketTask *socket = [_http.callSession webSocketTaskWithRequest:request];
        [socket resume];
        return socket;
    }
}

- (dispatch_block_t)download:(NSString *)path to:(NSURL *)destination progress:(VibeLocalDownloadProgress)progress
                  completion:(void (^)(NSString *, NSError *))completion {
    NSURL *url = [self request:path port:_port socket:NO].URL;
    if (!url || !_http.token || !destination.isFileURL) {
        completion(nil, [NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorBadURL userInfo:nil]);
        return ^{};
    }
    return [_http downloadTarget:url toURL:destination progress:progress completion:^(NSDictionary *metadata, NSError *error) {
        completion([self->_http versionOfMetadata:metadata], error);
    }];
}

- (void)close {
    @synchronized (_http) {
        if (_http.closed) return;
        _http.closed = YES;
    }
    [_http.callSession invalidateAndCancel];
    [_http.downloadSession invalidateAndCancel];
}

- (void)dealloc {
    [self close];
}

@end
