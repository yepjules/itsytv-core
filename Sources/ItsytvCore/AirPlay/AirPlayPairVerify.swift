import Foundation
import os.log

private let log = CoreLog(category: "AirPlayPairVerify")

/// Handles pair-verify over AirPlay HTTP (POST /pair-verify with TLV8 body).
/// Delegates the Curve25519 + Ed25519 + HKDF TLV8 handshake to `PairVerifyCore`.
final class AirPlayPairVerify {

    enum Error: Swift.Error, LocalizedError {
        case invalidServerResponse
        case verificationFailed
        case decryptionFailed
        case missingTLVField(String)
        case serverError(UInt8)
        case identityMismatch

        var errorDescription: String? {
            switch self {
            case .invalidServerResponse: return "Invalid AirPlay verify response"
            case .verificationFailed: return "AirPlay signature verification failed"
            case .decryptionFailed: return "AirPlay decryption failed during verify"
            case .missingTLVField(let f): return "Missing TLV field: \(f)"
            case .serverError(let c): return "Apple TV AirPlay error: \(c)"
            case .identityMismatch: return "AirPlay server identity mismatch"
            }
        }
    }

    private let core: PairVerifyCore

    init(credentials: HAPCredentials) {
        self.core = PairVerifyCore(credentials: credentials)
    }

    // MARK: - M1: TLV8 body for first POST /pair-verify

    func makeM1() -> Data {
        core.makeM1TLV()
    }

    // MARK: - M2 → M3: parse server response, build encrypted proof

    func processM2AndMakeM3(_ responseData: Data) throws -> Data {
        do {
            return try core.processM2AndMakeM3TLV(responseData)
        } catch let error as PairVerifyCore.Error {
            throw mapError(error)
        }
    }

    // MARK: - Derive HAP session keys

    func deriveKeys(salt: String, outputInfo: String, inputInfo: String) -> (output: Data, input: Data)? {
        core.deriveKeyPair(salt: salt, outputInfo: outputInfo, inputInfo: inputInfo)
    }

    private func mapError(_ error: PairVerifyCore.Error) -> Error {
        switch error {
        case .verificationFailed: return .verificationFailed
        case .decryptionFailed: return .decryptionFailed
        case .missingTLVField(let field): return .missingTLVField(field)
        case .serverError(let code): return .serverError(code)
        case .identityMismatch(let expected, let got):
            log.error("Identity mismatch: expected \(expected), got \(got)")
            return .identityMismatch
        }
    }
}
