import Foundation
import Network
import os.log

private let log = CoreLog(category: "AirPlayControl")

extension Data {
    static let crlfCRLF = Data([0x0D, 0x0A, 0x0D, 0x0A])

    /// Returns the range of the `\r\n\r\n` HTTP/RTSP header separator, if present.
    func httpHeaderSeparatorRange() -> Range<Data.Index>? {
        range(of: Self.crlfCRLF)
    }
}

/// HTTP/RTSP client over a raw TCP connection to the AirPlay control port (7000).
/// Handles pair-verify, HAP encryption, RTSP SETUP/RECORD, and /feedback keep-alive.
final class AirPlayControlChannel {

    enum Error: Swift.Error, LocalizedError {
        case connectionFailed(String)
        case pairVerifyFailed(String)
        case httpError(Int, String)
        case invalidResponse

        var errorDescription: String? {
            switch self {
            case .connectionFailed(let m): return "AirPlay connection failed: \(m)"
            case .pairVerifyFailed(let m): return "AirPlay pair-verify failed: \(m)"
            case .httpError(let code, let msg): return "AirPlay HTTP \(code): \(msg)"
            case .invalidResponse: return "Invalid AirPlay response"
            }
        }
    }

    private let queue = DispatchQueue(label: "com.itsytv.airplay-control", qos: .userInitiated)
    private let queueKey = DispatchSpecificKey<Void>()

    private var connection: NWConnection?
    private var hapSession: HAPSession?
    private var receiveBuffer = Data()
    private var cSeq = 0
    private var feedbackTimer: DispatchSourceTimer?
    private var feedbackInFlight = false
    private let sessionID = UUID().uuidString.uppercased()

    var onDisconnect: ((Swift.Error?) -> Void)?

    init() {
        queue.setSpecific(key: queueKey, value: ())
    }

    private func onQueue<T>(_ body: () -> T) -> T {
        if DispatchQueue.getSpecific(key: queueKey) != nil {
            return body()
        } else {
            return queue.sync(execute: body)
        }
    }

    // MARK: - Connect

    func connect(host: String, port: UInt16, completion: @escaping (Result<Void, Swift.Error>) -> Void) {
        onQueue {
            log.info("AirPlay connecting to \(host):\(port)")
            let nwHost = NWEndpoint.Host(host)
            let nwPort = NWEndpoint.Port(integerLiteral: port)
            let conn = NWConnection(host: nwHost, port: nwPort, using: .tcp)
            self.connection = conn

            var connectCompletion: ((Result<Void, Swift.Error>) -> Void)? = completion
            var didConnect = false
            var didDisconnect = false

            conn.stateUpdateHandler = { [weak self, weak conn] state in
                guard let self, let conn, self.connection === conn else { return }
                switch state {
                case .ready:
                    log.info("AirPlay control channel connected")
                    didConnect = true
                    if let cb = connectCompletion {
                        connectCompletion = nil
                        cb(.success(()))
                    }
                case .failed(let error):
                    log.error("AirPlay control channel failed: \(error.localizedDescription)")
                    if let cb = connectCompletion {
                        connectCompletion = nil
                        cb(.failure(Error.connectionFailed(error.localizedDescription)))
                    } else if didConnect && !didDisconnect {
                        didDisconnect = true
                        self.onDisconnect?(error)
                    }
                case .cancelled:
                    if let cb = connectCompletion {
                        connectCompletion = nil
                        cb(.failure(Error.connectionFailed("Connection cancelled")))
                    } else if didConnect && !didDisconnect {
                        didDisconnect = true
                        self.onDisconnect?(nil)
                    }
                default:
                    break
                }
            }

            conn.start(queue: self.queue)
        }
    }

    func disconnect() {
        onQueue {
            self.stopFeedbackLocked()
            let conn = self.connection
            self.connection = nil
            self.hapSession = nil
            self.receiveBuffer = Data()
            conn?.cancel()
        }
    }

    // MARK: - Pair-verify

    func pairVerify(credentials: HAPCredentials, completion: @escaping (Result<AirPlayPairVerify, Swift.Error>) -> Void) {
        let verify = AirPlayPairVerify(credentials: credentials)
        let m1 = verify.makeM1()

        sendHTTPRequest(method: "POST", path: "/pair-verify", body: m1, headers: pairVerifyHeaders()) { [weak self] result in
            switch result {
            case .failure(let error):
                completion(.failure(error))
            case .success(let m2Data):
                do {
                    let m3 = try verify.processM2AndMakeM3(m2Data)
                    guard let self else {
                        completion(.failure(Error.connectionFailed("Channel deallocated")))
                        return
                    }
                    self.sendHTTPRequest(method: "POST", path: "/pair-verify", body: m3, headers: self.pairVerifyHeaders()) { result in
                        switch result {
                        case .failure(let error):
                            completion(.failure(error))
                        case .success:
                            log.info("AirPlay pair-verify complete")
                            completion(.success(verify))
                        }
                    }
                } catch {
                    completion(.failure(error))
                }
            }
        }
    }

    // MARK: - Enable encryption

    func enableEncryption(verify: AirPlayPairVerify) -> Bool {
        onQueue {
            guard let keys = verify.deriveKeys(
                salt: "Control-Salt",
                outputInfo: "Control-Write-Encryption-Key",
                inputInfo: "Control-Read-Encryption-Key"
            ) else {
                log.error("Failed to derive control channel keys")
                return false
            }
            self.hapSession = HAPSession(outputKey: keys.output, inputKey: keys.input)
            log.info("AirPlay control channel encryption enabled")
            return true
        }
    }

    // MARK: - RTSP commands

    func setupEventChannel(completion: @escaping (Result<UInt16, Swift.Error>) -> Void) {
        let body = try! PropertyListSerialization.data(
            fromPropertyList: [
                "isRemoteControlOnly": true,
                "qualifier": ["txtAirPlay"],
                "timingProtocol": "None",
                "name": "itsytv",
                "deviceID": "FF:FF:FF:FF:FF:FF",
                "model": "iPhone14,3",
                "sourceVersion": "320.20",
                "sessionUUID": sessionID,
                "osName": "iPhone OS",
                "osVersion": "15.0",
                "osBuildVersion": "19A346",
            ] as [String: Any],
            format: .binary,
            options: 0
        )

        sendRTSPRequest(method: "SETUP", path: "rtsp://localhost/\(sessionID)", body: body, extraHeaders: [
            "Content-Type": "application/x-apple-binary-plist",
        ]) { result in
            switch result {
            case .failure(let error):
                completion(.failure(error))
            case .success(let responseBody):
                guard let plist = try? PropertyListSerialization.propertyList(from: responseBody, format: nil) as? [String: Any],
                      let eventPort = plist["eventPort"] as? Int,
                      eventPort > 0,
                      let port = UInt16(exactly: eventPort) else {
                    completion(.failure(Error.invalidResponse))
                    return
                }
                log.info("AirPlay event port: \(port)")
                completion(.success(port))
            }
        }
    }

    func setupDataStream(seed: UInt64, completion: @escaping (Result<UInt16, Swift.Error>) -> Void) {
        let body = try! PropertyListSerialization.data(
            fromPropertyList: [
                "streams": [[
                    "type": 130,
                    "controlType": 2,
                    "seed": Int(seed),
                    "channelID": UUID().uuidString.uppercased(),
                    "clientUUID": UUID().uuidString.uppercased(),
                    "wantsDedicatedSocket": true,
                    "clientTypeUUID": "1910A70F-DBC0-4242-AF95-115DB30604E1",
                ] as [String: Any]],
            ] as [String: Any],
            format: .binary,
            options: 0
        )

        sendRTSPRequest(method: "SETUP", path: "rtsp://localhost/\(sessionID)", body: body, extraHeaders: [
            "Content-Type": "application/x-apple-binary-plist",
        ]) { result in
            switch result {
            case .failure(let error):
                completion(.failure(error))
            case .success(let responseBody):
                guard let plist = try? PropertyListSerialization.propertyList(from: responseBody, format: nil) as? [String: Any],
                      let streams = plist["streams"] as? [[String: Any]],
                      let first = streams.first,
                      let dataPort = first["dataPort"] as? Int,
                      dataPort > 0,
                      let port = UInt16(exactly: dataPort) else {
                    completion(.failure(Error.invalidResponse))
                    return
                }
                log.info("AirPlay data port: \(port)")
                completion(.success(port))
            }
        }
    }

    func sendRecord(completion: @escaping (Result<Void, Swift.Error>) -> Void) {
        sendRTSPRequest(method: "RECORD", path: "rtsp://localhost/\(sessionID)", body: nil, extraHeaders: [:]) { result in
            switch result {
            case .failure(let error):
                completion(.failure(error))
            case .success:
                log.info("AirPlay RECORD sent")
                completion(.success(()))
            }
        }
    }

    // MARK: - Feedback keep-alive

    func startFeedback() {
        onQueue {
            self.stopFeedbackLocked()
            let timer = DispatchSource.makeTimerSource(queue: self.queue)
            timer.schedule(deadline: .now() + 2, repeating: 2)
            timer.setEventHandler { [weak self] in
                self?.sendFeedbackLocked()
            }
            timer.resume()
            self.feedbackTimer = timer
            log.info("AirPlay feedback keep-alive started")
        }
    }

    private func sendFeedbackLocked() {
        guard !feedbackInFlight else {
            log.debug("AirPlay feedback skipped: previous request still in flight")
            return
        }
        feedbackInFlight = true
        sendHTTPRequestLocked(method: "POST", path: "/feedback", body: nil, headers: [
            "User-Agent": "AirPlay/320.20",
            "X-Apple-Session-ID": sessionID,
        ]) { [weak self] _ in
            self?.onQueue {
                self?.feedbackInFlight = false
            }
        }
    }

    private func stopFeedbackLocked() {
        feedbackTimer?.cancel()
        feedbackTimer = nil
        feedbackInFlight = false
    }

    // MARK: - HTTP request/response

    private func pairVerifyHeaders() -> [String: String] {
        [
            "User-Agent": "AirPlay/320.20",
            "Content-Type": "application/octet-stream",
            "X-Apple-HKP": "3",
        ]
    }

    private func sendHTTPRequest(
        method: String,
        path: String,
        body: Data?,
        headers: [String: String],
        completion: @escaping (Result<Data, Swift.Error>) -> Void
    ) {
        onQueue {
            self.sendHTTPRequestLocked(method: method, path: path, body: body, headers: headers, completion: completion)
        }
    }

    private func sendHTTPRequestLocked(
        method: String,
        path: String,
        body: Data?,
        headers: [String: String],
        completion: @escaping (Result<Data, Swift.Error>) -> Void
    ) {
        var request = "\(method) \(path) HTTP/1.1\r\n"
        for (key, value) in headers {
            request += "\(key): \(value)\r\n"
        }
        if let body {
            request += "Content-Length: \(body.count)\r\n"
        }
        request += "\r\n"

        var data = Data(request.utf8)
        if let body {
            data.append(body)
        }

        sendRawLocked(data) { [weak self] result in
            switch result {
            case .failure(let error):
                completion(.failure(error))
            case .success:
                guard let self else {
                    completion(.failure(Error.connectionFailed("Channel deallocated")))
                    return
                }
                self.receiveHTTPResponseLocked(completion: completion)
            }
        }
    }

    private func sendRTSPRequest(
        method: String,
        path: String,
        body: Data?,
        extraHeaders: [String: String],
        completion: @escaping (Result<Data, Swift.Error>) -> Void
    ) {
        onQueue {
            self.cSeq += 1
            var request = "\(method) \(path) RTSP/1.0\r\n"
            request += "CSeq: \(self.cSeq)\r\n"
            request += "User-Agent: AirPlay/320.20\r\n"
            request += "X-Apple-Session-ID: \(self.sessionID)\r\n"
            request += "DACP-ID: \(self.sessionID)\r\n"
            request += "Active-Remote: 0\r\n"
            for (key, value) in extraHeaders {
                request += "\(key): \(value)\r\n"
            }
            if let body {
                request += "Content-Length: \(body.count)\r\n"
            }
            request += "\r\n"

            var data = Data(request.utf8)
            if let body {
                data.append(body)
            }

            self.sendRawLocked(data) { [weak self] result in
                switch result {
                case .failure(let error):
                    completion(.failure(error))
                case .success:
                    guard let self else {
                        completion(.failure(Error.connectionFailed("Channel deallocated")))
                        return
                    }
                    self.receiveHTTPResponseLocked(completion: completion)
                }
            }
        }
    }

    // MARK: - Raw I/O (with optional HAP encryption)

    private func sendRawLocked(_ data: Data, completion: @escaping (Result<Void, Swift.Error>) -> Void) {
        guard let connection else {
            completion(.failure(Error.connectionFailed("No connection")))
            return
        }

        let wireData: Data
        if let hapSession {
            do {
                wireData = try hapSession.encrypt(data)
            } catch {
                log.error("AirPlay encrypt failed: \(error.localizedDescription)")
                completion(.failure(error))
                return
            }
        } else {
            wireData = data
        }

        connection.send(content: wireData, completion: .contentProcessed { error in
            if let error {
                log.error("AirPlay send failed: \(error.localizedDescription)")
                completion(.failure(error))
            } else {
                completion(.success(()))
            }
        })
    }

    private func receiveHTTPResponseLocked(completion: @escaping (Result<Data, Swift.Error>) -> Void) {
        do {
            if let response = try Self.parseHTTPResponse(from: &receiveBuffer) {
                completion(.success(response))
                return
            }
        } catch {
            completion(.failure(error))
            return
        }

        receiveRawLocked { [weak self] result in
            guard let self else {
                completion(.failure(Error.connectionFailed("Channel deallocated")))
                return
            }
            switch result {
            case .failure(let error):
                completion(.failure(error))
            case .success(let data):
                self.receiveBuffer.append(data)
                self.receiveHTTPResponseLocked(completion: completion)
            }
        }
    }

    private func receiveRawLocked(completion: @escaping (Result<Data, Swift.Error>) -> Void) {
        guard let connection else {
            completion(.failure(Error.connectionFailed("No connection")))
            return
        }

        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] content, _, isComplete, error in
            if let error {
                completion(.failure(error))
                return
            }
            guard let content, !content.isEmpty else {
                if isComplete {
                    self?.onDisconnect?(nil)
                    completion(.failure(Error.connectionFailed("Connection closed by peer")))
                } else {
                    completion(.failure(Error.connectionFailed("Empty read")))
                }
                return
            }

            guard let self else {
                completion(.failure(Error.connectionFailed("Channel deallocated")))
                return
            }

            if let hapSession = self.hapSession {
                do {
                    let decrypted = try hapSession.decrypt(content)
                    completion(.success(decrypted))
                } catch {
                    log.error("AirPlay decrypt failed: \(error.localizedDescription)")
                    completion(.failure(error))
                }
            } else {
                completion(.success(content))
            }
        }
    }

    // MARK: - HTTP/RTSP response parsing

    /// Parses one complete HTTP/RTSP response from `buffer`.
    /// Returns `nil` when more bytes are needed.
    /// Advances `buffer` past the consumed response and returns the body for 2xx status codes,
    /// or throws `Error.httpError` for non-2xx responses and `Error.invalidResponse` for malformed headers.
    static func parseHTTPResponse(from buffer: inout Data) throws -> Data? {
        guard let separatorRange = buffer.httpHeaderSeparatorRange() else { return nil }

        let headerData = Data(buffer[buffer.startIndex..<separatorRange.lowerBound])
        guard let headerStr = String(data: headerData, encoding: .utf8) else {
            buffer = Data()
            throw Error.invalidResponse
        }

        let lines = headerStr.components(separatedBy: "\r\n")
        guard let statusLine = lines.first, !statusLine.isEmpty else {
            buffer = Data()
            throw Error.invalidResponse
        }

        // Parse status line: e.g. "HTTP/1.1 200 OK" or "RTSP/1.0 403 Forbidden"
        let parts = statusLine.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
        guard parts.count >= 2, let statusCode = Int(parts[1]) else {
            buffer = Data()
            throw Error.invalidResponse
        }
        let reason = parts.count >= 3 ? String(parts[2]) : ""

        // Parse Content-Length
        var contentLength = 0
        for line in lines.dropFirst() {
            if line.lowercased().hasPrefix("content-length:") {
                let value = line.dropFirst("content-length:".count).trimmingCharacters(in: .whitespaces)
                guard let parsed = Int(value), parsed >= 0 else {
                    buffer = Data()
                    throw Error.invalidResponse
                }
                contentLength = parsed
            }
        }

        let bodyStart = separatorRange.upperBound
        let availableBodyBytes = buffer.distance(from: bodyStart, to: buffer.endIndex)
        guard availableBodyBytes >= contentLength else { return nil }

        let bodyEnd = buffer.index(bodyStart, offsetBy: contentLength)
        let body = Data(buffer[bodyStart..<bodyEnd])
        buffer = Data(buffer[bodyEnd...])

        guard (200..<300).contains(statusCode) else {
            throw Error.httpError(statusCode, reason)
        }

        return body
    }
}
