#import "VibeLocalServer.h"
#import <Network/Network.h>

@interface VibeLocalConnection : NSObject
+ (BOOL)canAcceptAddress:(NSString *)address clients:(NSSet<VibeLocalConnection *> *)clients;
@property (nonatomic, readonly) nw_connection_t connection;
@property (nonatomic, readonly) NSString *address;
@property (nonatomic, copy) NSUInteger (^bodyLimit)(VibeLocalRequest *headers);
@property (nonatomic, readonly) dispatch_queue_t queue;
@property (nonatomic, copy) dispatch_block_t ended;
@property (nonatomic, readonly) BOOL stopped;
- (instancetype)initWithConnection:(nw_connection_t)connection queue:(dispatch_queue_t)queue;
- (void)start:(dispatch_block_t)ready;
- (void)deadline:(NSUInteger)seconds;
- (void)stop;
@end

@interface VibeLocalRequest (Connection)
+ (NSInteger)checkLength:(NSString *)length limit:(NSUInteger)limit;
+ (void)serve:(VibeLocalConnection *)client route:(VibeLocalRoute)route;
@end

@interface VibeLocalSocket (Connection)
+ (void)serve:(VibeLocalConnection *)client opened:(void (^)(VibeLocalSocket *socket))opened;
@end
