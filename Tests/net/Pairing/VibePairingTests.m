#import <XCTest/XCTest.h>
#import "VibePairing.h"

static NSData *Bytes(uint8_t value, NSUInteger count) {
    NSMutableData *data = [NSMutableData dataWithLength:count];
    memset(data.mutableBytes, value, count);
    return data;
}

static NSString *Hex(NSData *data) {
    NSMutableString *text = [NSMutableString string];
    for (NSUInteger i = 0; i < data.length; i++) [text appendFormat:@"%02x", ((const uint8_t *)data.bytes)[i]];
    return text;
}

static VibePairing *Attempt(uint8_t key) {
    return [[VibePairing alloc] initWithPhoneID:Bytes(5,16) serverID:Bytes(6,16)
                                    phoneNonce:Bytes(1,32) serverNonce:Bytes(2,32) publicKeyHash:Bytes(key,32)];
}

@interface VibePairingTests : XCTestCase
@end

@implementation VibePairingTests

- (void)testTranscript {
    VibePairing *first = Attempt(3);
    NSData *account = Bytes(4,32);
    XCTAssertEqualObjects(Hex(VibePairingCommitment(Bytes(1,32), Bytes(5,16))),
                          @"dc0fd426daa62535f6ec5f514a965fcd06871feaa5fef4b170883e374f25ac24");
    XCTAssertEqualObjects(first.digits, @"673179");
    XCTAssertEqualObjects(Hex([first serverProofWithAccountKey:account]),
                          @"a4f206af1ab0c7e58501890445ad475c19a9191b856e527879af1a647c3890aa");
    XCTAssertEqualObjects(Hex([first phoneProofWithAccountKey:account]),
                          @"5ebed0bff0c5ceef6c745418802eb40c33819539c853057b251bc3f8950da7ee");
    XCTAssertNotEqualObjects(first.digits, Attempt(7).digits);
    XCTAssertFalse(VibePairingEqual([first serverProofWithAccountKey:account],
                                    [Attempt(7) serverProofWithAccountKey:account]));
    XCTAssertFalse(VibePairingEqual([first phoneProofWithAccountKey:account],
                                    [first serverProofWithAccountKey:account]));
    XCTAssertFalse(VibePairingEqual(VibePairingCommitment(Bytes(9,32), Bytes(5,16)),
                                    VibePairingCommitment(Bytes(1,32), Bytes(5,16))));
}

- (void)testMalformedInputs {
    XCTAssertNil(VibePairingCommitment(Bytes(1,31), Bytes(5,16)));
    XCTAssertNil([Attempt(3) phoneProofWithAccountKey:Bytes(1,31)]);
    XCTAssertNil([[VibePairing alloc] initWithPhoneID:Bytes(5,16) serverID:Bytes(6,16)
                                          phoneNonce:Bytes(1,32) serverNonce:Bytes(2,32) publicKeyHash:Bytes(3,31)]);
    XCTAssertFalse(VibePairingEqual(NSData.data, NSData.data));
    XCTAssertNil(VibePairingTokenBytes(@"AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAB"));
    XCTAssertNil(VibePairingTokenBytes(@"AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA="));
    XCTAssertNil(VibePairingTokenString(Bytes(7,31)));
}

- (void)testToken {
    NSData *token = VibePairingRandom();
    NSString *text = VibePairingTokenString(token);
    XCTAssertEqual(text.length, 43u);
    XCTAssertEqualObjects(VibePairingTokenBytes(text), token);
    XCTAssertTrue(VibePairingEqual(VibePairingTokenHash(token), VibePairingTokenHash(VibePairingTokenBytes(text))));
    XCTAssertFalse(VibePairingEqual(token, VibePairingRandom()));
    XCTAssertEqualObjects(VibePairingTokenString(Bytes(255,32)), @"__________________________________________8");
}

- (void)testPublicKey {
    NSDictionary *attributes = @{(__bridge id)kSecAttrKeyType:(__bridge id)kSecAttrKeyTypeECSECPrimeRandom,
                                 (__bridge id)kSecAttrKeySizeInBits:@256};
    SecKeyRef key = SecKeyCreateRandomKey((__bridge CFDictionaryRef)attributes, NULL);
    XCTAssertTrue(key != NULL);
    if (!key) return;
    SecKeyRef publicKey = SecKeyCopyPublicKey(key);
    XCTAssertNil(VibePairingPublicKeyHash(key));
    XCTAssertEqual(VibePairingPublicKeyHash(publicKey).length, 32u);
    if (publicKey) CFRelease(publicKey);
    CFRelease(key);
}

@end
