import XCTest
@testable import ItsytvCore

final class MRPManagerTests: XCTestCase {

    // MARK: - Command queuing during connect

    func testCommandsQueuedWhileConnectingAndFlushedOnReady() {
        let manager = MRPManager()
        var sentMessages: [MRP_ProtocolMessage] = []
        var readyCalled = false
        var sentCountWhenReadyFired = -1

        manager.onSendForTesting = { msg in
            sentMessages.append(msg)
        }
        manager.onReady = {
            readyCalled = true
            sentCountWhenReadyFired = sentMessages.count
        }

        manager.beginConnecting()
        XCTAssertTrue(manager.isConnectingState)

        manager.sendCommand(.pause)
        manager.sendSkip(.skipForward, interval: 15)
        manager.seekToPosition(42.5)
        manager.toggleMute()

        // Nothing sent yet while connecting
        XCTAssertTrue(sentMessages.isEmpty)
        XCTAssertEqual(manager.pendingCommandCount, 4)

        // Finish session setup -> clears isConnecting, flushes queued commands in order, calls onReady
        manager.finishSessionSetupForTesting()

        XCTAssertFalse(manager.isConnectingState)
        XCTAssertEqual(manager.pendingCommandCount, 0)
        XCTAssertTrue(readyCalled)

        // pause (1) + skip (1) + seek (1) + toggleMute (2 HID + 1 generic flush) = 6 messages
        XCTAssertEqual(sentMessages.count, 6)
        XCTAssertEqual(sentCountWhenReadyFired, 6)
        XCTAssertEqual(sentMessages[0].type, .sendCommandMessage)
        XCTAssertEqual(sentMessages[0].MRP_sendCommandMessage.command, .pause)
        XCTAssertEqual(sentMessages[1].type, .sendCommandMessage)
        XCTAssertEqual(sentMessages[1].MRP_sendCommandMessage.command, .skipForward)
        XCTAssertEqual(sentMessages[1].MRP_sendCommandMessage.options.skipInterval, 15)
        XCTAssertEqual(sentMessages[2].type, .sendCommandMessage)
        XCTAssertEqual(sentMessages[2].MRP_sendCommandMessage.command, .seekToPlaybackPosition)
        XCTAssertEqual(sentMessages[2].MRP_sendCommandMessage.options.playbackPosition, 42.5)
        XCTAssertEqual(sentMessages[3].type, .sendHidEventMessage)
        XCTAssertEqual(sentMessages[4].type, .sendHidEventMessage)
        XCTAssertEqual(sentMessages[5].type, .genericMessage)
    }

    func testDisconnectClearsPendingCommandsAndConnectingState() {
        let manager = MRPManager()
        var sentMessages: [MRP_ProtocolMessage] = []
        manager.onSendForTesting = { msg in
            sentMessages.append(msg)
        }

        manager.beginConnecting()
        manager.sendCommand(.play)
        manager.sendSkip(.skipBackward, interval: 10)
        manager.seekToPosition(10)
        manager.toggleMute()
        XCTAssertEqual(manager.pendingCommandCount, 4)

        manager.disconnect()

        XCTAssertFalse(manager.isConnectingState)
        XCTAssertEqual(manager.pendingCommandCount, 0)

        // Even if setup finishes later, cleared commands must not fire
        manager.finishSessionSetupForTesting()
        XCTAssertTrue(sentMessages.isEmpty)
    }

    func testCommandsNotQueuedWhenNotConnecting() {
        let manager = MRPManager()
        XCTAssertFalse(manager.isConnectingState)
        manager.sendCommand(.play)
        manager.sendSkip(.skipForward)
        manager.seekToPosition(5)
        manager.toggleMute()
        XCTAssertEqual(manager.pendingCommandCount, 0)
    }

    // MARK: - Content item update bounds

    func testUpdateContentItemWithoutIdentifierReplacesIndexZero() {
        let manager = MRPManager()

        for i in 0..<25 {
            var item = MRP_ContentItem()
            var meta = MRP_ContentItemMetadata()
            meta.title = "Track \(i)"
            item.metadata = meta

            var update = MRP_UpdateContentItemMessage()
            update.contentItems = [item]

            var msg = MRP_ProtocolMessage()
            msg.type = .updateContentItemMessage
            msg.MRP_updateContentItemMessage = update

            manager.handleMessageForTesting(msg)
        }

        XCTAssertEqual(manager.contentItemCount, 1)
    }

    func testUpdateContentItemWithDistinctIdentifiersIsCapped() {
        let manager = MRPManager()

        for i in 0..<100 {
            var item = MRP_ContentItem()
            item.identifier = "id-\(i)"
            var meta = MRP_ContentItemMetadata()
            meta.title = "Track \(i)"
            item.metadata = meta

            var update = MRP_UpdateContentItemMessage()
            update.contentItems = [item]

            var msg = MRP_ProtocolMessage()
            msg.type = .updateContentItemMessage
            msg.MRP_updateContentItemMessage = update

            manager.handleMessageForTesting(msg)
        }

        XCTAssertLessThanOrEqual(manager.contentItemCount, 64)
    }

    // MARK: - Concurrency safety

    func testConcurrentCommandQueuingAndDisconnectIsThreadSafe() {
        let manager = MRPManager()
        manager.beginConnecting()

        DispatchQueue.concurrentPerform(iterations: 100) { i in
            if i % 10 == 0 {
                manager.beginConnecting()
            } else if i % 25 == 0 {
                manager.disconnect()
            } else {
                manager.sendCommand(.pause)
            }
        }

        manager.disconnect()
        XCTAssertEqual(manager.pendingCommandCount, 0)
        XCTAssertFalse(manager.isConnectingState)
    }
}
