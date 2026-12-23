import Foundation
import CryptoKit

/// Shared Curve25519 + HKDF + Ed25519 pair-verify TLV8 engine used by both
/// Companion (`PairVerify`) and AirPlay (`AirPlayPairVerify`).
final class PairVerifyCore {

    enum Error: Swift.Error {
        case verificationFailed
        case decryptionFailed
        case missingTLVField(String)
        case serverError(UInt8)
        case identityMismatch(expected: String, got: String)
    }

    private let credentials: HAPCredentials
    private let ephemeralKey = Curve25519.KeyAgreement.PrivateKey()
    private var sharedSecret: SharedSecret?

    init(credentials: HAPCredentials) {
        self.credentials = credentials
    }

    /// M1 TLV8 payload: seqNo = 1, ephemeral Curve25519 public key.
    func makeM1TLV() -> Data {
        TLV8.encode([
            (.seqNo, Data([0x01])),
            (.publicKey, ephemeralKey.publicKey.rawRepresentation),
        ])
    }

    /// Process M2 TLV8, verify the server's Ed25519 signature, and return the M3 TLV8 payload.
    func processM2AndMakeM3TLV(_ m2TLVData: Data) throws -> Data {
        let tlvItems = TLV8.decode(m2TLVData)

        if let errorData = TLV8.find(.error, in: tlvItems), let code = errorData.first {
            throw Error.serverError(code)
        }

        guard let serverEphemeralData = TLV8.find(.publicKey, in: tlvItems) else {
            throw Error.missingTLVField("publicKey")
        }
        guard let encryptedData = TLV8.find(.encryptedData, in: tlvItems) else {
            throw Error.missingTLVField("encryptedData")
        }

        // Compute shared secret via X25519
        let serverEphemeral = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: serverEphemeralData)
        let shared = try ephemeralKey.sharedSecretFromKeyAgreement(with: serverEphemeral)

        // Derive session key for verify encryption
        let sessionKeyData = CryptoHelpers.hkdfFromShared(
            shared,
            salt: "Pair-Verify-Encrypt-Salt",
            info: "Pair-Verify-Encrypt-Info"
        )
        let symmetricKey = SymmetricKey(data: sessionKeyData)

        // Decrypt server's proof
        let decrypted: Data
        do {
            decrypted = try CryptoHelpers.openChaChaPoly(
                encryptedData,
                using: symmetricKey,
                nonce: CryptoHelpers.padNonce("PV-Msg02")
            )
        } catch {
            throw Error.decryptionFailed
        }

        let innerTLV = TLV8.decode(decrypted)
        guard let serverIDData = TLV8.find(.identifier, in: innerTLV) else {
            throw Error.missingTLVField("identifier")
        }
        guard let serverSignature = TLV8.find(.signature, in: innerTLV) else {
            throw Error.missingTLVField("signature")
        }

        // Verify server's Ed25519 signature first using the stored long-term public key.
        // A valid signature cryptographically proves this is the exact paired Apple TV even
        // if tvOS rotated its Companion identifier string (`serverID`).
        let serverID = String(data: Data(serverIDData), encoding: .utf8) ?? ""
        var serverInfo = Data()
        serverInfo.append(serverEphemeralData)
        serverInfo.append(serverIDData)
        serverInfo.append(ephemeralKey.publicKey.rawRepresentation)

        let serverLTPK = try Curve25519.Signing.PublicKey(rawRepresentation: credentials.serverLTPK)
        guard serverLTPK.isValidSignature(serverSignature, for: serverInfo) else {
            if serverID != credentials.serverID {
                throw Error.identityMismatch(expected: credentials.serverID, got: serverID)
            }
            throw Error.verificationFailed
        }

        // Only retain the shared secret after the server's identity has been verified.
        self.sharedSecret = shared

        // Build our encrypted proof (M3)
        let clientIDData = Data(credentials.clientID.utf8)
        var deviceInfo = Data()
        deviceInfo.append(ephemeralKey.publicKey.rawRepresentation)
        deviceInfo.append(clientIDData)
        deviceInfo.append(serverEphemeralData)

        let clientLTSK = try Curve25519.Signing.PrivateKey(rawRepresentation: credentials.clientLTSK)
        let deviceSignature = try clientLTSK.signature(for: deviceInfo)

        let innerTLVOut = TLV8.encode([
            (.identifier, clientIDData),
            (.signature, Data(deviceSignature)),
        ])

        let nonceOut = CryptoHelpers.padNonce("PV-Msg03")
        let sealed = try ChaChaPoly.seal(innerTLVOut, using: symmetricKey, nonce: nonceOut)
        let encryptedOut = Data(sealed.ciphertext) + Data(sealed.tag)

        return TLV8.encode([
            (.seqNo, Data([0x03])),
            (.encryptedData, encryptedOut),
        ])
    }

    /// Derive a pair of 32-byte directional keys from the verified shared secret.
    func deriveKeyPair(salt: String, outputInfo: String, inputInfo: String) -> (output: Data, input: Data)? {
        guard let shared = sharedSecret else { return nil }
        let outputKey = CryptoHelpers.hkdfFromShared(shared, salt: salt, info: outputInfo)
        let inputKey = CryptoHelpers.hkdfFromShared(shared, salt: salt, info: inputInfo)
        return (outputKey, inputKey)
    }
}

/// Handles the pair-verify flow (M1-M4) to establish an encrypted session
/// using previously stored credentials.
final class PairVerify {

    enum Error: Swift.Error, LocalizedError {
        case invalidServerResponse
        case verificationFailed
        case decryptionFailed
        case missingTLVField(String)
        case serverError(UInt8)
        case identityMismatch

        var errorDescription: String? {
            switch self {
            case .invalidServerResponse: return "Invalid verify response"
            case .verificationFailed: return "Signature verification failed"
            case .decryptionFailed: return "Decryption failed during verify"
            case .missingTLVField(let f): return "Missing TLV field: \(f)"
            case .serverError(let c):
                switch c {
                case 2: return "Pairing rejected by Apple TV – check AirPlay access settings or try unpairing and pairing again"
                case 5: return "Too many attempts – try again later"
                default: return "Apple TV error: \(c)"
                }
            case .identityMismatch: return "Server identity mismatch"
            }
        }
    }

    private let core: PairVerifyCore

    init(credentials: HAPCredentials) {
        self.core = PairVerifyCore(credentials: credentials)
    }

    // MARK: - M1: send ephemeral public key

    func startVerify() -> CompanionFrame {
        let tlv = core.makeM1TLV()
        let payload = OPACK.pack(.dictionary([
            ("_pd", .data(tlv)),
            ("_auTy", .int(4)),
        ]))
        return CompanionFrame(type: .pairVerifyStart, payload: payload)
    }

    // MARK: - M3: process server's M2, send encrypted proof

    func processAndProve(m2Frame: CompanionFrame) throws -> CompanionFrame {
        let response = try OPACK.unpack(m2Frame.payload)
        guard let pdData = response["_pd"]?.dataValue else {
            throw Error.invalidServerResponse
        }

        let tlvOut: Data
        do {
            tlvOut = try core.processM2AndMakeM3TLV(pdData)
        } catch let error as PairVerifyCore.Error {
            throw mapError(error)
        }

        let payload = OPACK.pack(.dictionary([
            ("_pd", .data(tlvOut)),
        ]))
        return CompanionFrame(type: .pairVerifyNext, payload: payload)
    }

    // MARK: - M4: verify server accepted our proof

    func verifyM4(_ m4Frame: CompanionFrame) throws {
        let response = try OPACK.unpack(m4Frame.payload)
        guard let pdData = response["_pd"]?.dataValue else {
            throw Error.invalidServerResponse
        }

        let tlvItems = TLV8.decode(pdData)
        if let errorData = TLV8.find(.error, in: tlvItems), let code = errorData.first {
            throw Error.serverError(code)
        }
    }

    // MARK: - Derive transport encryption keys

    func deriveTransportKeys() -> CompanionCrypto? {
        guard let keys = core.deriveKeyPair(
            salt: "",
            outputInfo: "ClientEncrypt-main",
            inputInfo: "ServerEncrypt-main"
        ) else { return nil }

        return CompanionCrypto(encryptKey: keys.output, decryptKey: keys.input)
    }

    private func mapError(_ error: PairVerifyCore.Error) -> Error {
        switch error {
        case .verificationFailed: return .verificationFailed
        case .decryptionFailed: return .decryptionFailed
        case .missingTLVField(let field): return .missingTLVField(field)
        case .serverError(let code): return .serverError(code)
        case .identityMismatch: return .identityMismatch
        }
    }
}
