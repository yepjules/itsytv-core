import Foundation
import CryptoKit

/// Shared cryptographic helpers used across pair-setup, pair-verify, and AirPlay.
enum CryptoHelpers {

    /// Pad a short string (e.g. "PS-Msg05") into a 12-byte right-aligned ChaCha20 nonce.
    static func padNonce(_ string: String) -> ChaChaPoly.Nonce {
        var bytes = [UInt8](repeating: 0, count: 12)
        let utf8 = Array(string.utf8)
        let offset = 12 - utf8.count
        for i in 0..<utf8.count {
            bytes[offset + i] = utf8[i]
        }
        // Nonce init only fails if data isn't exactly 12 bytes, which is guaranteed here.
        return try! ChaChaPoly.Nonce(data: bytes)
    }

    /// Derive a 32-byte key from a Curve25519 shared secret via HKDF-SHA512.
    static func hkdfFromShared(_ shared: SharedSecret, salt: String, info: String) -> Data {
        let derived = shared.hkdfDerivedSymmetricKey(
            using: SHA512.self,
            salt: Data(salt.utf8),
            sharedInfo: Data(info.utf8),
            outputByteCount: 32
        )
        return derived.withUnsafeBytes { Data($0) }
    }

    /// Derive a 32-byte key from raw input key material via HKDF-SHA512.
    static func hkdf(inputKey: Data, salt: String, info: String) -> Data {
        let key = SymmetricKey(data: inputKey)
        let derived = HKDF<SHA512>.deriveKey(
            inputKeyMaterial: key,
            salt: Data(salt.utf8),
            info: Data(info.utf8),
            outputByteCount: 32
        )
        return derived.withUnsafeBytes { Data($0) }
    }

    /// Decrypt ciphertext with appended 16-byte Poly1305 tag using ChaCha20-Poly1305.
    /// Guards against truncated payloads (< 16 bytes) before slicing.
    static func openChaChaPoly(
        _ ciphertextAndTag: Data,
        using key: SymmetricKey,
        nonce: ChaChaPoly.Nonce,
        authenticating aad: Data? = nil
    ) throws -> Data {
        let data = Data(ciphertextAndTag)
        guard data.count >= 16 else {
            throw CryptoKitError.authenticationFailure
        }
        let tagStart = data.count - 16
        let sealedBox = try ChaChaPoly.SealedBox(
            nonce: nonce,
            ciphertext: data.prefix(tagStart),
            tag: data.suffix(16)
        )
        if let aad {
            return try ChaChaPoly.open(sealedBox, using: key, authenticating: aad)
        } else {
            return try ChaChaPoly.open(sealedBox, using: key)
        }
    }
}
