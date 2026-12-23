import XCTest
@testable import ItsytvCore

final class AirPlayControlChannelTests: XCTestCase {

    // MARK: - HTTP / RTSP response parsing

    func testParseHTTP200WithBody() throws {
        var buffer = Data("HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\nhello".utf8)
        let body = try AirPlayControlChannel.parseHTTPResponse(from: &buffer)
        XCTAssertEqual(body, Data("hello".utf8))
        XCTAssertTrue(buffer.isEmpty)
    }

    func testParseRTSP200WithEmptyBody() throws {
        var buffer = Data("RTSP/1.0 200 OK\r\nCSeq: 1\r\nContent-Length: 0\r\n\r\n".utf8)
        let body = try AirPlayControlChannel.parseHTTPResponse(from: &buffer)
        XCTAssertEqual(body, Data())
        XCTAssertTrue(buffer.isEmpty)
    }

    func testParseHTTP204WithoutReasonPhrase() throws {
        var buffer = Data("HTTP/1.1 204\r\n\r\n".utf8)
        let body = try AirPlayControlChannel.parseHTTPResponse(from: &buffer)
        XCTAssertEqual(body, Data())
        XCTAssertTrue(buffer.isEmpty)
    }

    func testParseHTTP403ThrowsHTTPError() {
        var buffer = Data("HTTP/1.1 403 Forbidden\r\nContent-Length: 4\r\n\r\ndeny".utf8)
        XCTAssertThrowsError(try AirPlayControlChannel.parseHTTPResponse(from: &buffer)) { error in
            guard case AirPlayControlChannel.Error.httpError(let code, let reason) = error else {
                XCTFail("Expected httpError, got \(error)")
                return
            }
            XCTAssertEqual(code, 403)
            XCTAssertEqual(reason, "Forbidden")
        }
        XCTAssertTrue(buffer.isEmpty)
    }

    func testParseRTSP500ThrowsHTTPError() {
        var buffer = Data("RTSP/1.0 500 Internal Server Error\r\nCSeq: 2\r\nContent-Length: 0\r\n\r\n".utf8)
        XCTAssertThrowsError(try AirPlayControlChannel.parseHTTPResponse(from: &buffer)) { error in
            guard case AirPlayControlChannel.Error.httpError(let code, let reason) = error else {
                XCTFail("Expected httpError, got \(error)")
                return
            }
            XCTAssertEqual(code, 500)
            XCTAssertEqual(reason, "Internal Server Error")
        }
        XCTAssertTrue(buffer.isEmpty)
    }

    func testParseIncompleteHeaderReturnsNilAndPreservesBuffer() throws {
        let partial = Data("HTTP/1.1 200 OK\r\nContent-Length: 5\r\n".utf8)
        var buffer = partial
        let body = try AirPlayControlChannel.parseHTTPResponse(from: &buffer)
        XCTAssertNil(body)
        XCTAssertEqual(buffer, partial)
    }

    func testParseIncompleteBodyReturnsNilUntilComplete() throws {
        var buffer = Data("HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\nhe".utf8)
        XCTAssertNil(try AirPlayControlChannel.parseHTTPResponse(from: &buffer))

        buffer.append(Data("llo".utf8))
        let body = try AirPlayControlChannel.parseHTTPResponse(from: &buffer)
        XCTAssertEqual(body, Data("hello".utf8))
        XCTAssertTrue(buffer.isEmpty)
    }

    func testParseCoalescedResponsesConsumesOneAtATime() throws {
        var buffer = Data(
            "HTTP/1.1 200 OK\r\nContent-Length: 3\r\n\r\none"
                .appending("RTSP/1.0 200 OK\r\nContent-Length: 3\r\n\r\ntwo")
                .utf8
        )
        let first = try AirPlayControlChannel.parseHTTPResponse(from: &buffer)
        let second = try AirPlayControlChannel.parseHTTPResponse(from: &buffer)
        XCTAssertEqual(first, Data("one".utf8))
        XCTAssertEqual(second, Data("two".utf8))
        XCTAssertTrue(buffer.isEmpty)
    }

    func testParseMalformedStatusLineThrowsInvalidResponse() {
        var buffer = Data("GARBAGE\r\n\r\n".utf8)
        XCTAssertThrowsError(try AirPlayControlChannel.parseHTTPResponse(from: &buffer)) { error in
            guard case AirPlayControlChannel.Error.invalidResponse = error else {
                XCTFail("Expected invalidResponse, got \(error)")
                return
            }
        }
    }

    // MARK: - Coalesced event channel requests

    func testConsumeEventRequestsHandlesMultipleCoalescedRequestsAndPartialTail() {
        let req1 = "POST /command HTTP/1.1\r\nCSeq: 1\r\nServer: AirTunes/320.20\r\nContent-Length: 4\r\n\r\nbody"
        let req2 = "POST /event RTSP/1.0\r\nCSeq: 2\r\nContent-Length: 0\r\n\r\n"
        let partialReq3 = "POST /event RTSP/1.0\r\nCSeq: 3\r\nContent-Length: 10\r\n\r\n1234"

        var buffer = Data((req1 + req2 + partialReq3).utf8)
        let responses = AirPlayMRPTunnel.consumeEventRequests(from: &buffer)

        XCTAssertEqual(responses.count, 2)

        let resp1 = String(data: responses[0], encoding: .utf8) ?? ""
        XCTAssertTrue(resp1.hasPrefix("HTTP/1.1 200 OK\r\n"))
        XCTAssertTrue(resp1.contains("CSeq: 1\r\n"))
        XCTAssertTrue(resp1.contains("Server: AirTunes/320.20\r\n"))

        let resp2 = String(data: responses[1], encoding: .utf8) ?? ""
        XCTAssertTrue(resp2.hasPrefix("RTSP/1.0 200 OK\r\n"))
        XCTAssertTrue(resp2.contains("CSeq: 2\r\n"))

        // Partial third request remains buffered
        XCTAssertEqual(buffer, Data(partialReq3.utf8))

        // Completing the third request consumes it cleanly
        buffer.append(Data("567890".utf8))
        let tailResponses = AirPlayMRPTunnel.consumeEventRequests(from: &buffer)
        XCTAssertEqual(tailResponses.count, 1)
        XCTAssertTrue(buffer.isEmpty)
    }
}
