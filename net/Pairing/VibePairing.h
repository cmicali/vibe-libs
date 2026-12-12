#import <Foundation/Foundation.h>
#import <Security/Security.h>

NS_ASSUME_NONNULL_BEGIN

// Each call makes fresh bytes for one nonce, account key, or bearer token.
FOUNDATION_EXPORT NSData *_Nullable VibePairingRandom(void);
FOUNDATION_EXPORT NSData *_Nullable VibePairingCommitment(NSData *phoneNonce, NSData *phoneID);
FOUNDATION_EXPORT BOOL VibePairingEqual(NSData *expected, NSData *received);
FOUNDATION_EXPORT NSData *_Nullable VibePairingPublicKeyHash(SecKeyRef key);
FOUNDATION_EXPORT NSData *_Nullable VibePairingTokenHash(NSData *token);
FOUNDATION_EXPORT NSString *_Nullable VibePairingTokenString(NSData *token);
FOUNDATION_EXPORT NSData *_Nullable VibePairingTokenBytes(NSString *string);

// One immutable transcript for both devices. Only the server has the
// private key. Each device obtains the public key hash independently.
@interface VibePairing : NSObject
- (nullable instancetype)initWithPhoneID:(NSData *)phoneID
                                serverID:(NSData *)serverID
                              phoneNonce:(NSData *)phoneNonce
                             serverNonce:(NSData *)serverNonce
                           publicKeyHash:(NSData *)hash NS_DESIGNATED_INITIALIZER;
- (instancetype)init NS_UNAVAILABLE;
@property (nonatomic, readonly, copy) NSString *digits;
- (nullable NSData *)serverProofWithAccountKey:(NSData *)key;
- (nullable NSData *)phoneProofWithAccountKey:(NSData *)key;
@end

NS_ASSUME_NONNULL_END
