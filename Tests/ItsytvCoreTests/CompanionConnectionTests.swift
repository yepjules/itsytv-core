import XCTest
import Network
@testable import ItsytvCore

final class CompanionConnectionTests: XCTestCase {

    // MARK: - Response dispatch

    func testDispatchResponseReturnsFalseForUnknownXID() {
        let conn = CompanionConnection()
        let message = OPACK.Value.dictionary([("_t", .int(3))])
        let found = conn.dispatchResponse(xid: 12345, message: message)
        XCTAssertFalse(found)
    }

    func testDispatchResponseCallsRegisteredHandler() {
        let conn = CompanionConnection()
        var receivedMessage: OPACK.Value?

        // sendRequest registers a handler and returns the XID used
        let xid = conn.sendRequest(
            eventName: "test",
            responseHandler: { message in
                receivedMessage = message
            }
        )

        let testMessage = OPACK.Value.dictionary([("result", .string("ok"))])
        let found = conn.dispatchResponse(xid: Int64(xid), message: testMessage)
        XCTAssertTrue(found)
        XCTAssertEqual(receivedMessage, testMessage)
    }

    func testDispatchResponseRemovesHandlerAfterCall() {
        let conn = CompanionConnection()

        let xid = conn.sendRequest(
            eventName: "test",
            responseHandler: { _ in }
        )

        // First dispatch should find and remove the handler
        let first = conn.dispatchResponse(xid: Int64(xid), message: .null)
        XCTAssertTrue(first)

        // Second dispatch for same XID should find nothing
        let second = conn.dispatchResponse(xid: Int64(xid), message: .null)
        XCTAssertFalse(second)
    }

    // MARK: - XID auto-increment

    func testSendRequestIncrementsXID() {
        let conn = CompanionConnection()
        let xid1 = conn.sendRequest(eventName: "a")
        let xid2 = conn.sendRequest(eventName: "b")
        XCTAssertEqual(xid2, xid1 + 1)
    }

    // MARK: - Encryption toggle

    func testEnableEncryptionSetsState() {
        let conn = CompanionConnection()
        let key = Data(repeating: 0xAA, count: 32)
        let crypto = CompanionCrypto(encryptKey: key, decryptKey: key)
        conn.enableEncryption(crypto)
        // No crash means the crypto state was accepted
    }

    // MARK: - Disconnect cleanup

    func testDisconnectClearsState() {
        let conn = CompanionConnection()

        let xid = conn.sendRequest(
            eventName: "test",
            responseHandler: { _ in
                XCTFail("Handler should not be called after disconnect")
            }
        )

        conn.disconnect()

        // After disconnect, pending handlers should be cleared
        let found = conn.dispatchResponse(xid: Int64(xid), message: .null)
        XCTAssertFalse(found)
    }

    // MARK: - Local network denial

    func testWaitingIsLocalNetworkDeniedWhenPathSaysSo() {
        XCTAssertTrue(CompanionConnection.isLocalNetworkDenied(
            .posix(.ENETUNREACH),
            unsatisfiedReason: .localNetworkDenied
        ))
    }

    func testWaitingIsLocalNetworkDeniedWhenBonjourPolicyDenies() {
        XCTAssertTrue(CompanionConnection.isLocalNetworkDenied(
            .dns(DNSServiceErrorType(kDNSServiceErr_PolicyDenied)),
            unsatisfiedReason: nil
        ))
    }

    func testWaitingForOtherReasonsIsNotLocalNetworkDenied() {
        XCTAssertFalse(CompanionConnection.isLocalNetworkDenied(
            .posix(.ECONNREFUSED),
            unsatisfiedReason: nil
        ))
        XCTAssertFalse(CompanionConnection.isLocalNetworkDenied(
            .posix(.ENETDOWN),
            unsatisfiedReason: .notAvailable
        ))
        XCTAssertFalse(CompanionConnection.isLocalNetworkDenied(
            .dns(DNSServiceErrorType(kDNSServiceErr_NoSuchRecord)),
            unsatisfiedReason: nil
        ))
    }

    // MARK: - Decrypt failure handling

    func testDecryptFailureDisconnectsAndDoesNotForwardCiphertext() {
        let conn = CompanionConnection()
        let key = Data(repeating: 0x42, count: 32)
        conn.enableEncryption(CompanionCrypto(encryptKey: key, decryptKey: key))

        var receivedFrame: CompanionFrame?
        var disconnectError: Swift.Error?
        var disconnectCalled = false

        conn.onFrame = { frame in
            receivedFrame = frame
        }
        conn.onDisconnect = { error in
            disconnectCalled = true
            disconnectError = error
        }

        // Build an encrypted-type frame with garbage ciphertext+tag (20 bytes)
        let badPayload = Data(repeating: 0xFF, count: 20)
        let wireFrame = CompanionFrame(type: .opackEncrypted, payload: badPayload).serialize()

        let ok = conn.processIncomingData(wireFrame)
        XCTAssertFalse(ok)
        XCTAssertNil(receivedFrame, "Undecrypted ciphertext must never be forwarded to onFrame")
        XCTAssertTrue(disconnectCalled)
        XCTAssertNotNil(disconnectError)
    }

    // MARK: - Concurrency safety

    func testConcurrentSendRequestAndDispatchResponseSafety() {
        let conn = CompanionConnection()
        let key = Data(repeating: 0x11, count: 32)
        conn.enableEncryption(CompanionCrypto(encryptKey: key, decryptKey: key))

        let count = 200
        let lock = NSLock()
        var xids: [Int64] = []
        var dispatchedCount = 0

        DispatchQueue.concurrentPerform(iterations: count) { i in
            let xid = conn.sendRequest(eventName: "req-\(i)", responseHandler: { _ in
                lock.lock()
                dispatchedCount += 1
                lock.unlock()
            })
            lock.lock()
            xids.append(xid)
            lock.unlock()

            let found = conn.dispatchResponse(xid: xid, message: .int(Int64(i)))
            XCTAssertTrue(found)
        }

        XCTAssertEqual(Set(xids).count, count, "Every concurrent sendRequest must receive a unique XID")
        XCTAssertEqual(dispatchedCount, count, "Every response handler must fire exactly once")
    }
}
