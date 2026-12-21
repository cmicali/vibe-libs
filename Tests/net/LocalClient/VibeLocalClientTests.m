#import <XCTest/XCTest.h>
#import "VibeLocalClient.h"

@interface VibeLocalClientTests : XCTestCase
@end

@implementation VibeLocalClientTests

- (void)testServiceNamesAreOptIn {
    VibeLocalBrowser *browser = [[VibeLocalBrowser alloc] initWithType:@"_music._tcp" queue:dispatch_get_main_queue()];
    XCTAssertFalse(browser.prefersHostName);
    browser.prefersHostName = YES;
    XCTAssertTrue(browser.prefersHostName);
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
