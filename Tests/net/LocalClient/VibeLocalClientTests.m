#import <XCTest/XCTest.h>
#import "VibeLocalClient.h"
#import <arpa/inet.h>
#import <dns_sd.h>
#import <sys/socket.h>

@interface VibeLocalClientTests : XCTestCase
@end

@implementation VibeLocalClientTests

- (void)testServiceNamesAreOptIn {
    VibeLocalBrowser *browser = [[VibeLocalBrowser alloc] initWithType:@"_music._tcp" queue:dispatch_get_main_queue()];
    XCTAssertFalse(browser.prefersHostName);
    browser.prefersHostName = YES;
    XCTAssertTrue(browser.prefersHostName);
}

// A Mac that refuses the first connection, as one whose server is still
// starting, is found once it answers. Bonjour never lists it a second time.
- (void)testAServiceThatAnswersLateIsFound {
    int listener = socket(AF_INET, SOCK_STREAM, 0);
    struct sockaddr_in address = {.sin_len = sizeof address, .sin_family = AF_INET};
    socklen_t length = sizeof address;
    XCTAssertEqual(bind(listener, (struct sockaddr *)&address, length), 0);
    XCTAssertEqual(getsockname(listener, (struct sockaddr *)&address, &length), 0);
    NSString *service = [@"late-" stringByAppendingString:[NSUUID.UUID.UUIDString substringToIndex:8]];
    DNSServiceRef ref = NULL;
    // Bound and not listening, so each connection is refused.
    XCTAssertEqual(DNSServiceRegister(&ref, 0, kDNSServiceInterfaceIndexAny, service.UTF8String, "_vibe-late._tcp",
                                      "local.", NULL, address.sin_port, 0, NULL, NULL, NULL),
                   kDNSServiceErr_NoError);
    XCTestExpectation *refused = [self expectationWithDescription:@"refused"];
    XCTestExpectation *found = [self expectationWithDescription:@"found"];
    refused.assertForOverFulfill = YES;
    VibeLocalBrowser *browser = [[VibeLocalBrowser alloc] initWithType:@"_vibe-late._tcp" queue:dispatch_get_main_queue()];
    browser.changed = ^(NSString *name, NSDictionary *info, NSString *host, uint16_t port) {
        if (![name isEqual:service]) return;
        if (!host) return [refused fulfill];
        XCTAssertEqual(port, ntohs(address.sin_port));
        [found fulfill];
    };
    [browser start];
    [self waitForExpectations:@[refused] timeout:15];
    XCTAssertEqual(listen(listener, 8), 0);
    [self waitForExpectations:@[found] timeout:15];
    [browser stop];
    DNSServiceRefDeallocate(ref);
    close(listener);
}

- (void)testLateRequestsAfterClose {
    VibeLocalClient *client = [[VibeLocalClient alloc] initWithAddress:@"127.0.0.1" port:1
                                                                  pin:[NSMutableData dataWithLength:32]
                                                               header:@"Test-Token" token:@"test"];
    [client close];
    [client close];
    XCTAssertNil([client openSocket:@"/socket" port:2]);
    __block NSInteger calls = 0;
    [client call:@"GET" path:@"/file" body:nil completion:^(NSHTTPURLResponse *reply, NSData *body, NSError *error) {
        XCTAssertEqual(error.code, NSURLErrorCancelled);
        calls++;
    }];
    NSURL *file = [[NSURL fileURLWithPath:NSTemporaryDirectory()] URLByAppendingPathComponent:NSUUID.UUID.UUIDString];
    NSData *part = [@"part" dataUsingEncoding:NSUTF8StringEncoding];
    XCTAssertTrue([part writeToURL:file atomically:YES]);
    [client download:@"/file" to:file progress:nil completion:^(NSString *version, NSError *error) {
        XCTAssertNotNil(error);
        calls++;
    }];
    XCTAssertEqualObjects([NSData dataWithContentsOfURL:file], part);
    [NSFileManager.defaultManager removeItemAtURL:file error:NULL];
    XCTAssertEqual(calls, 2);
}

- (void)testNoAuthoritySuppliedByAPath {
    NSData *pin = [NSMutableData dataWithLength:32];
    VibeLocalClient *client = [[VibeLocalClient alloc] initWithAddress:@"127.0.0.1" port:1 pin:pin
                                                                header:@"Test-Token" token:@"test"];
    XCTAssertNotNil(client);
    for (NSString *path in @[@"//other/path", @"https://other/path", @"foo", @"/x#y", @"/x\ny"]) {
        __block BOOL refused = NO;
        NSURLSessionTask *task = [client call:@"GET" path:path body:nil
                                   completion:^(NSHTTPURLResponse *reply, NSData *data, NSError *error) {
            refused = !reply && !data && error.code == NSURLErrorBadURL;
        }];
        XCTAssertNil(task);
        XCTAssertTrue(refused);
        XCTAssertNil([client openSocket:path port:2]);
    }
    [client close];
}

- (void)testAClientWithoutAPinCannotSendCredentials {
    XCTAssertNil([[VibeLocalClient alloc] initWithAddress:@"127.0.0.1" port:1 pin:NSData.data
                                                   header:@"Test-Token" token:@"test"]);
    VibeLocalClient *client = [[VibeLocalClient alloc] initWithAddress:@"127.0.0.1" port:1
                                                            approveKey:^BOOL(NSData *hash) { return NO; }];
    XCTAssertNil([client openSocket:@"/socket" port:2]);
    [client close];
}

@end
