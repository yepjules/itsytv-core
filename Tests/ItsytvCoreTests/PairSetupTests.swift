import XCTest
import CryptoKit
@testable import ItsytvCore

final class PairSetupTests: XCTestCase {

    private func makePartialCredentials() -> HAPCredentials {
        let clientKey = Curve25519.Signing.PrivateKey()
        return HAPCredentials(
            clientLTSK: clientKey.rawRepresentation,
            clientLTPK: clientKey.publicKey.rawRepresentation,
            clientID: "test-client-id",
            serverLTPK: Data(),
            serverID: ""
        )
    }

    private func makeM6Frame(
        sessionKey: [UInt8],
        innerTLV: Data
    ) throws -> CompanionFrame {
        let encryptionKey = CryptoHelpers.hkdf(
            inputKey: Data(sessionKey),
            salt: "Pair-Setup-Encrypt-Salt",
            info: "Pair-Setup-Encrypt-Info"
        )
        let nonce = CryptoHelpers.padNonce("PS-Msg06")
        let sealed = try ChaChaPoly.seal(
            innerTLV,
            using: SymmetricKey(data: encryptionKey),
            nonce: nonce
        )
        let encryptedData = Data(sealed.ciphertext) + Data(sealed.tag)
        return makeRawM6Frame(encryptedData: encryptedData)
    }

    private func makeRawM6Frame(encryptedData: Data) -> CompanionFrame {
        let outerTLV = TLV8.encode([
            (.seqNo, Data([0x06])),
            (.encryptedData, encryptedData),
        ])
        return CompanionFrame(
            type: .pairSetupNext,
            payload: OPACK.pack(.dictionary([("_pd", .data(outerTLV))]))
        )
    }

    private func makeSignedAccessoryInfo(
        sessionKey: [UInt8],
        serverID: Data,
        serverLTPK: Data,
        signingKey: Curve25519.Signing.PrivateKey
    ) throws -> Data {
        let accessoryX = CryptoHelpers.hkdf(
            inputKey: Data(sessionKey),
            salt: "Pair-Setup-Accessory-Sign-Salt",
            info: "Pair-Setup-Accessory-Sign-Info"
        )
        var accessoryInfo = Data()
        accessoryInfo.append(accessoryX)
        accessoryInfo.append(serverID)
        accessoryInfo.append(serverLTPK)
        return try Data(signingKey.signature(for: accessoryInfo))
    }

    // MARK: - M1

    func testStartPairingProducesValidM1Frame() throws {
        let setup = PairSetup()
        let frame = setup.startPairing()

        XCTAssertEqual(frame.type, .pairSetupStart)
        let opack = try OPACK.unpack(frame.payload)
        XCTAssertEqual(opack["_pwTy"]?.intValue, 1)

        let pd = try XCTUnwrap(opack["_pd"]?.dataValue)
        let tlv = TLV8.decode(pd)
        XCTAssertEqual(TLV8.find(.seqNo, in: tlv), Data([0x01]))
        XCTAssertEqual(TLV8.find(.method, in: tlv), Data([0x00]))
    }

    // MARK: - M6 signature verification

    func testProcessServerIdentitySucceedsWithValidSignature() throws {
        let sessionKey = Array(repeating: UInt8(0x42), count: 64)
        let serverKey = Curve25519.Signing.PrivateKey()
        let serverIDString = "AA:BB:CC:DD:EE:FF"
        let serverIDData = Data(serverIDString.utf8)
        let serverLTPK = serverKey.publicKey.rawRepresentation

        let signature = try makeSignedAccessoryInfo(
            sessionKey: sessionKey,
            serverID: serverIDData,
            serverLTPK: serverLTPK,
            signingKey: serverKey
        )
        let innerTLV = TLV8.encode([
            (.identifier, serverIDData),
            (.publicKey, serverLTPK),
            (.signature, signature),
        ])
        let m6Frame = try makeM6Frame(sessionKey: sessionKey, innerTLV: innerTLV)

        let setup = PairSetup(sessionKey: sessionKey)
        let partial = makePartialCredentials()
        let result = try setup.processServerIdentity(m6Frame: m6Frame, partialCredentials: partial)

        XCTAssertEqual(result.serverID, serverIDString)
        XCTAssertEqual(result.serverLTPK, serverLTPK)
        XCTAssertEqual(result.clientID, partial.clientID)
        XCTAssertEqual(result.clientLTPK, partial.clientLTPK)
        XCTAssertEqual(result.clientLTSK, partial.clientLTSK)
    }

    func testProcessServerIdentityThrowsOnInvalidSignature() throws {
        let sessionKey = Array(repeating: UInt8(0x42), count: 64)
        let serverKey = Curve25519.Signing.PrivateKey()
        let wrongKey = Curve25519.Signing.PrivateKey()
        let serverIDData = Data("AA:BB:CC:DD:EE:FF".utf8)
        let serverLTPK = serverKey.publicKey.rawRepresentation

        // Sign with wrong key while advertising serverKey's public key
        let badSignature = try makeSignedAccessoryInfo(
            sessionKey: sessionKey,
            serverID: serverIDData,
            serverLTPK: serverLTPK,
            signingKey: wrongKey
        )
        let innerTLV = TLV8.encode([
            (.identifier, serverIDData),
            (.publicKey, serverLTPK),
            (.signature, badSignature),
        ])
        let m6Frame = try makeM6Frame(sessionKey: sessionKey, innerTLV: innerTLV)

        let setup = PairSetup(sessionKey: sessionKey)
        XCTAssertThrowsError(
            try setup.processServerIdentity(m6Frame: m6Frame, partialCredentials: makePartialCredentials())
        ) { error in
            guard case PairSetup.Error.srpVerificationFailed = error else {
                return XCTFail("Expected srpVerificationFailed, got \(error)")
            }
        }
    }

    func testProcessServerIdentityThrowsWhenSignatureCoversDifferentServerID() throws {
        let sessionKey = Array(repeating: UInt8(0x55), count: 64)
        let serverKey = Curve25519.Signing.PrivateKey()
        let serverLTPK = serverKey.publicKey.rawRepresentation

        let signature = try makeSignedAccessoryInfo(
            sessionKey: sessionKey,
            serverID: Data("real-server-id".utf8),
            serverLTPK: serverLTPK,
            signingKey: serverKey
        )
        let innerTLV = TLV8.encode([
            (.identifier, Data("tampered-server-id".utf8)),
            (.publicKey, serverLTPK),
            (.signature, signature),
        ])
        let m6Frame = try makeM6Frame(sessionKey: sessionKey, innerTLV: innerTLV)

        let setup = PairSetup(sessionKey: sessionKey)
        XCTAssertThrowsError(
            try setup.processServerIdentity(m6Frame: m6Frame, partialCredentials: makePartialCredentials())
        ) { error in
            guard case PairSetup.Error.srpVerificationFailed = error else {
                return XCTFail("Expected srpVerificationFailed, got \(error)")
            }
        }
    }

    func testProcessServerIdentityThrowsWhenSignatureMissing() throws {
        let sessionKey = Array(repeating: UInt8(0x42), count: 64)
        let serverKey = Curve25519.Signing.PrivateKey()
        let innerTLV = TLV8.encode([
            (.identifier, Data("AA:BB:CC:DD:EE:FF".utf8)),
            (.publicKey, serverKey.publicKey.rawRepresentation),
        ])
        let m6Frame = try makeM6Frame(sessionKey: sessionKey, innerTLV: innerTLV)

        let setup = PairSetup(sessionKey: sessionKey)
        XCTAssertThrowsError(
            try setup.processServerIdentity(m6Frame: m6Frame, partialCredentials: makePartialCredentials())
        ) { error in
            guard case PairSetup.Error.missingTLVField(let field) = error else {
                return XCTFail("Expected missingTLVField, got \(error)")
            }
            XCTAssertEqual(field, "signature")
        }
    }

    func testProcessServerIdentityThrowsOnInvalidServerLTPKLength() throws {
        let sessionKey = Array(repeating: UInt8(0x42), count: 64)
        let innerTLV = TLV8.encode([
            (.identifier, Data("AA:BB:CC:DD:EE:FF".utf8)),
            (.publicKey, Data([0x01, 0x02, 0x03])),
            (.signature, Data(repeating: 0xAA, count: 64)),
        ])
        let m6Frame = try makeM6Frame(sessionKey: sessionKey, innerTLV: innerTLV)

        let setup = PairSetup(sessionKey: sessionKey)
        XCTAssertThrowsError(
            try setup.processServerIdentity(m6Frame: m6Frame, partialCredentials: makePartialCredentials())
        ) { error in
            guard case PairSetup.Error.srpVerificationFailed = error else {
                return XCTFail("Expected srpVerificationFailed, got \(error)")
            }
        }
    }

    // MARK: - M6 truncated ciphertext (<16 bytes)

    func testProcessServerIdentityThrowsOnTruncatedCiphertext() {
        let sessionKey = Array(repeating: UInt8(0x42), count: 64)
        let setup = PairSetup(sessionKey: sessionKey)
        let partial = makePartialCredentials()

        for length in [0, 1, 7, 15] {
            let truncated = Data(repeating: 0xAB, count: length)
            let m6Frame = makeRawM6Frame(encryptedData: truncated)

            XCTAssertThrowsError(
                try setup.processServerIdentity(m6Frame: m6Frame, partialCredentials: partial),
                "Expected decryptionFailed for \(length)-byte encryptedData"
            ) { error in
                guard case PairSetup.Error.decryptionFailed = error else {
                    return XCTFail("Expected decryptionFailed for length \(length), got \(error)")
                }
            }
        }
    }
}
