#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

typedef void (^VibeLocalResult)(NSHTTPURLResponse *_Nullable response, NSData *_Nullable data, NSError *_Nullable error);
typedef void (^VibeLocalDownloadProgress)(uint64_t written, int64_t size, NSString *_Nullable version);

@interface VibeLocalClient : NSObject
+ (NSInteger)statusOfDownloadError:(nullable NSError *)error;
+ (nullable NSString *)versionOfFile:(NSURL *)url;
- (instancetype)init NS_UNAVAILABLE;
// The caller approves each connection of this one attempt. No credential
// travels until a separate client is made with a saved pin.
- (nullable instancetype)initWithAddress:(NSString *)address port:(uint16_t)port
                              approveKey:(BOOL (^)(NSData *hash))approve;
- (nullable instancetype)initWithAddress:(NSString *)address port:(uint16_t)port
                                     pin:(NSData *)hash header:(NSString *)header token:(NSString *)token;
@property (atomic, readonly) BOOL refusedKey;
- (nullable NSURLSessionDataTask *)call:(NSString *)method path:(NSString *)path body:(nullable NSData *)body
                             completion:(VibeLocalResult)completion;
- (nullable NSURLSessionWebSocketTask *)openSocket:(NSString *)path port:(uint16_t)port;
- (dispatch_block_t)download:(NSString *)path to:(NSURL *)destination
                    progress:(nullable VibeLocalDownloadProgress)progress
                  completion:(void (^)(NSString *_Nullable version, NSError *_Nullable error))completion;
- (void)close;
@end

// The caller starts and stops on its serial queue. A removed service
// comes back with a nil address. So does one that can't be reached, and the
// browser keeps trying it while Bonjour lists it. TXT values are raw bytes.
@interface VibeLocalBrowser : NSObject
- (instancetype)initWithType:(NSString *)type queue:(dispatch_queue_t)queue;
- (instancetype)init NS_UNAVAILABLE;
// Set before start to receive the Bonjour host name instead of IPv4.
@property (nonatomic) BOOL prefersHostName;
@property (nonatomic, copy) void (^changed)(NSString *name, NSDictionary<NSString *, NSData *> *info,
                                         NSString *_Nullable address, uint16_t port);
// A missing network does not imply the user denied local access.
@property (nonatomic, copy, nullable) void (^accessChanged)(BOOL denied);
- (void)start;
- (void)stop;
@end

NS_ASSUME_NONNULL_END
