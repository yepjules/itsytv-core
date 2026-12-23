import XCTest
@testable import ItsytvCore

final class DataStreamChannelTests: XCTestCase {

    // MARK: - Varint

    func testVarintEncodeDecodeRoundTrip() {
        let values = [0, 1, 127, 128, 255, 300, 16_383, 16_384, 1_000_000]
        for value in values {
            let encoded = DataStreamChannel.varintEncode(value)
            let decoded = DataStreamChannel.varintDecode(encoded)
            XCTAssertNotNil(decoded, "Failed to decode varint for \(value)")
            XCTAssertEqual(decoded?.value, value)
            XCTAssertEqual(decoded?.bytesRead, encoded.count)
        }
    }

    func testVarintDecodeFromNonZeroSlice() {
        let raw = Data([0xAA, 0xBB]) + DataStreamChannel.varintEncode(300) + Data([0xCC])
        let slice = raw[2..<4]
        let decoded = DataStreamChannel.varintDecode(slice)
        XCTAssertEqual(decoded?.value, 300)
        XCTAssertEqual(decoded?.bytesRead, 2)
    }

    func testVarintDecodeRejectsEmptyTruncatedAndOverflow() {
        XCTAssertNil(DataStreamChannel.varintDecode(Data()))
        XCTAssertNil(DataStreamChannel.varintDecode(Data([0x80, 0x80])))
        // 10 continuation bytes with overflow bits at the 10th byte
        let overflow = Data(repeating: 0xFF, count: 10)
        XCTAssertNil(DataStreamChannel.varintDecode(overflow))
    }

    // MARK: - Frame building & parsing

    func testBuildFrameHeaderLayout() {
        let payload = Data([0x01, 0x02, 0x03, 0x04])
        let seqNo: UInt64 = 0x0102_0304_0506_0708
        let frame = DataStreamChannel.buildFrame(
            type: DataStreamChannel.syncType,
            command: DataStreamChannel.commCommand,
            seqNo: seqNo,
            payload: payload
        )

        XCTAssertEqual(frame.count, DataStreamChannel.headerSize + payload.count)
        XCTAssertEqual(DataStreamChannel.readUInt32BE(frame, offset: 0), UInt32(DataStreamChannel.headerSize + payload.count))
        XCTAssertEqual(Data(frame[4..<16]), DataStreamChannel.syncType)
        XCTAssertEqual(Data(frame[16..<20]), DataStreamChannel.commCommand)
        XCTAssertEqual(DataStreamChannel.readUInt64BE(frame, offset: 20), seqNo)
        XCTAssertEqual(Data(frame[28..<32]), Data(count: 4))
        XCTAssertEqual(Data(frame[32...]), payload)
    }

    func testHandleDataReassemblesFragmentedPrefixedProtobufs() throws {
        let channel = DataStreamChannel()
        var received: [MRP_ProtocolMessage] = []
        channel.onProtobuf = { msg in
            received.append(msg)
        }

        var msg1 = MRP_ProtocolMessage()
        msg1.type = .genericMessage
        msg1.identifier = "MSG-1"
        let bytes1 = try msg1.serializedData()

        var msg2 = MRP_ProtocolMessage()
        msg2.type = .genericMessage
        msg2.identifier = "MSG-2"
        let bytes2 = try msg2.serializedData()

        let packed = DataStreamChannel.varintEncode(bytes1.count) + bytes1
            + DataStreamChannel.varintEncode(bytes2.count) + bytes2
        let plistData = try PropertyListSerialization.data(
            fromPropertyList: ["params": ["data": packed]],
            format: .binary,
            options: 0
        )

        let frame = DataStreamChannel.buildFrame(
            type: DataStreamChannel.rplyType,
            command: DataStreamChannel.commCommand,
            seqNo: 42,
            payload: plistData
        )

        // Feed in small fragmented chunks
        let split1 = 10
        let split2 = 40
        channel.handleData(Data(frame[0..<split1]))
        XCTAssertTrue(received.isEmpty)
        channel.handleData(Data(frame[split1..<split2]))
        XCTAssertTrue(received.isEmpty)
        channel.handleData(Data(frame[split2...]))

        XCTAssertEqual(received.count, 2)
        XCTAssertEqual(received[0].identifier, "MSG-1")
        XCTAssertEqual(received[1].identifier, "MSG-2")
    }

    func testHandleDataIgnoresInvalidFrameSizeGracefully() throws {
        let channel = DataStreamChannel()
        var receivedCount = 0
        channel.onProtobuf = { _ in receivedCount += 1 }

        // Frame with totalSize = 8 (< 32 headerSize)
        var badFrame = Data(count: 32)
        DataStreamChannel.writeUInt32BE(&badFrame, offset: 0, value: 8)
        channel.handleData(badFrame)

        XCTAssertEqual(receivedCount, 0)

        // Subsequent valid frame should still parse after buffer reset
        var msg = MRP_ProtocolMessage()
        msg.type = .genericMessage
        msg.identifier = "AFTER-BAD"
        let bytes = try msg.serializedData()
        let packed = DataStreamChannel.varintEncode(bytes.count) + bytes
        let plistData = try PropertyListSerialization.data(
            fromPropertyList: ["params": ["data": packed]],
            format: .binary,
            options: 0
        )
        let goodFrame = DataStreamChannel.buildFrame(
            type: DataStreamChannel.rplyType,
            command: DataStreamChannel.commCommand,
            seqNo: 99,
            payload: plistData
        )
        channel.handleData(goodFrame)
        XCTAssertEqual(receivedCount, 1)
    }
}
