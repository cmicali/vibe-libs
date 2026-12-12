#import "VibePairing.h"

#import <CommonCrypto/CommonDigest.h>
#import <CommonCrypto/CommonHMAC.h>
#import <string.h>

NSData *VibePairingRandom(void) {
    NSMutableData *bytes = [NSMutableData dataWithLength:32];
    if (SecRandomCopyBytes(kSecRandomDefault, bytes.length, bytes.mutableBytes) != errSecSuccess) return nil;
    return bytes.copy;
}

static NSData *Digest(NSData *data) {
    uint8_t hash[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(data.bytes, (CC_LONG)data.length, hash);
    return [NSData dataWithBytes:hash length:sizeof hash];
}

NSData *VibePairingCommitment(NSData *phoneNonce, NSData *phoneID) {
    if (phoneNonce.length != 32 || phoneID.length != 16) return nil;
    NSMutableData *message = phoneNonce.mutableCopy;
    [message appendData:phoneID];
    return Digest(message);
}

BOOL VibePairingEqual(NSData *expected, NSData *received) {
    return expected.length == 32 && received.length == 32 && timingsafe_bcmp(expected.bytes, received.bytes, 32) == 0;
}

NSData *VibePairingPublicKeyHash(SecKeyRef key) {
    if (!key) return nil;
    NSDictionary *attributes = CFBridgingRelease(SecKeyCopyAttributes(key));
    if (![attributes[(__bridge id)kSecAttrKeyClass] isEqual:(__bridge id)kSecAttrKeyClassPublic] ||
        ![attributes[(__bridge id)kSecAttrKeyType] isEqual:(__bridge id)kSecAttrKeyTypeECSECPrimeRandom]) return nil;
    NSData *bytes = CFBridgingRelease(SecKeyCopyExternalRepresentation(key, NULL));
    if (bytes.length != 65 || ((const uint8_t *)bytes.bytes)[0] != 4) return nil;
    return Digest(bytes);
}

NSData *VibePairingTokenHash(NSData *token) {
    return token.length == 32 ? Digest(token) : nil;
}

NSString *VibePairingTokenString(NSData *token) {
    if (token.length != 32) return nil;
    NSString *encoded = [token base64EncodedStringWithOptions:0];
    NSString *url = [[encoded stringByReplacingOccurrencesOfString:@"+" withString:@"-"]
                     stringByReplacingOccurrencesOfString:@"/" withString:@"_"];
    return [url substringToIndex:43];
}

NSData *VibePairingTokenBytes(NSString *string) {
    if (string.length != 43) return nil;
    NSString *base = [[string stringByReplacingOccurrencesOfString:@"-" withString:@"+"]
                      stringByReplacingOccurrencesOfString:@"_" withString:@"/"];
    NSData *bytes = [[NSData alloc] initWithBase64EncodedString:[base stringByAppendingString:@"="] options:0];
    return [VibePairingTokenString(bytes) isEqual:string] ? bytes : nil;
}

static NSData *Authenticate(NSData *key, NSData *message) {
    uint8_t hash[CC_SHA256_DIGEST_LENGTH];
    CCHmac(kCCHmacAlgSHA256, key.bytes, key.length, message.bytes, message.length, hash);
    return [NSData dataWithBytes:hash length:sizeof hash];
}

@implementation VibePairing {
    NSData *_nonces;
    NSData *_ids;
    NSData *_keyHash;
}

- (instancetype)initWithPhoneID:(NSData *)phoneID serverID:(NSData *)serverID phoneNonce:(NSData *)phoneNonce
                   serverNonce:(NSData *)serverNonce publicKeyHash:(NSData *)hash {
    if (phoneID.length != 16 || serverID.length != 16 || phoneNonce.length != 32 ||
        serverNonce.length != 32 || hash.length != 32) return nil;
    self = [super init];
    if (self) {
        NSMutableData *ids = phoneID.mutableCopy;
        [ids appendData:serverID];
        _ids = ids.copy;
        NSMutableData *nonces = phoneNonce.mutableCopy;
        [nonces appendData:serverNonce];
        _nonces = nonces.copy;
        _keyHash = hash.copy;
    }
    return self;
}

- (NSString *)digits {
    NSMutableData *message = [NSMutableData dataWithBytes:"pair-v1" length:7];
    [message appendData:_keyHash];
    [message appendData:_ids];
    uint32_t prefix;
    [Authenticate(_nonces, message) getBytes:&prefix length:sizeof prefix];
    return [NSString stringWithFormat:@"%06u", CFSwapInt32BigToHost(prefix) % 1000000u];
}

- (NSData *)proofWithKey:(NSData *)key prefix:(NSString *)prefix {
    if (key.length != 32) return nil;
    NSMutableData *message = [[prefix dataUsingEncoding:NSASCIIStringEncoding] mutableCopy];
    [message appendData:_keyHash];
    [message appendData:_nonces];
    [message appendData:_ids];
    return Authenticate(key, message);
}

- (NSData *)serverProofWithAccountKey:(NSData *)key {
    return [self proofWithKey:key prefix:@"acct-v1mac"];
}

- (NSData *)phoneProofWithAccountKey:(NSData *)key {
    return [self proofWithKey:key prefix:@"acct-v1phone"];
}

@end
