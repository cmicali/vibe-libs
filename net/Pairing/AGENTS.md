# Pairing

The two devices use the same transcript. Device IDs are 16 bytes each. Nonces, account keys, and the server's public key hash are 32 bytes each. Feed the hash of the public key the client saw on its connection. Keep one key for the whole attempt.

The app decides when to show the digits, confirms the answer on each device, expires attempts, and stores secrets. Never log a nonce, a token, a proof, or the digits. Tests in `Tests/net/Pairing` pin both roles to fixed examples.
