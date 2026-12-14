#import <Foundation/Foundation.h>
#import <Security/Security.h>
#import <Network/Network.h>

NS_ASSUME_NONNULL_BEGIN

@interface VibeLocalRequest : NSObject
@property (nonatomic, readonly, copy) NSString *method;
@property (nonatomic, readonly, copy) NSURL *url;
@property (nonatomic, readonly, copy) NSString *address;
@property (nonatomic, readonly, copy) NSData *body;
// Body bytes handed to the socket, excluding headers. Read on the
// server queue at ended. This does not imply the peer received them.
@property (nonatomic, readonly) uint64_t bodyBytesSubmitted;
@property (nonatomic, copy, nullable) dispatch_block_t ended;
- (nullable NSString *)header:(NSString *)name;
// A mount may close all active reads for a peer when its access ends.
- (void)cancel;
@end

// The reader runs on a utility queue. Return exactly length bytes, or
// nil to abort. No second call starts until the first send drains.
typedef NSData *_Nullable (^VibeLocalRead)(uint64_t offset, NSUInteger length);

@interface VibeLocalResponse : NSObject
@property (nonatomic, readonly) NSInteger status;
@property (nonatomic, readonly) uint64_t offset;
@property (nonatomic, readonly) uint64_t length;
@property (nonatomic, readonly, copy) NSDictionary<NSString *, NSString *> *headers;
+ (instancetype)status:(NSInteger)status headers:(NSDictionary<NSString *, NSString *> *)headers body:(NSData *)body;
+ (instancetype)fileOfSize:(uint64_t)size version:(NSString *)version range:(nullable NSString *)range
                   ifRange:(nullable NSString *)ifRange read:(VibeLocalRead)read;
@end

typedef void (^VibeLocalReply)(VibeLocalResponse *response);
typedef void (^VibeLocalRoute)(VibeLocalRequest *request, VibeLocalReply reply);

@interface VibeLocalSocket : NSObject
@property (nonatomic, copy, nullable) void (^received)(NSData *text);
@property (nonatomic, copy, nullable) void (^closed)(NSUInteger code);
- (void)sendText:(NSData *)text;
- (void)closeWithCode:(NSUInteger)code;
@end

// Use a serial queue for the listener, callbacks, and socket operations.
// Configure before starting. Reply blocks may run on any queue.
@interface VibeLocalServer : NSObject
- (instancetype)initWithIdentity:(SecIdentityRef)identity queue:(dispatch_queue_t)queue;
- (instancetype)init NS_UNAVAILABLE;
@property (nonatomic) BOOL loopbackOnly;
// Applies to both listeners. Loopback-only tests ignore this setting.
@property (nonatomic, nullable) nw_interface_t requiredInterface;
@property (nonatomic, copy, nullable) NSString *serviceType;
@property (nonatomic, copy, nullable) NSString *serviceName;
@property (nonatomic, copy) NSDictionary<NSString *, NSData *> *serviceInfo;
// Called on the server queue after parsing the headers, before waiting
// for a body. Return zero for routes that take no body. The cap is 8 MiB.
@property (nonatomic, copy, nullable) NSUInteger (^bodyLimit)(VibeLocalRequest *headers);
// Return an opaque caller identity, or nil to reject the upgrade. The
// server passes that same object to opened for the matching connection.
@property (nonatomic, copy, nullable) id _Nullable (^acceptUpgrade)(NSDictionary<NSString *, NSString *> *lowercaseHeaders);
@property (nonatomic, copy, nullable) void (^opened)(VibeLocalSocket *socket, id caller);
@property (nonatomic, copy, nullable) void (^failed)(NSInteger errorCode);
@property (nonatomic, readonly) uint16_t port;
@property (nonatomic, readonly) uint16_t eventsPort;
- (void)mount:(NSString *)prefix handler:(VibeLocalRoute)handler;
- (void)startOnPort:(uint16_t)port ready:(dispatch_block_t)ready;
- (void)stop;
@end

NS_ASSUME_NONNULL_END
