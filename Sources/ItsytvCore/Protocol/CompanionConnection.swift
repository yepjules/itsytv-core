import Foundation
import Network
import os.log

private let log = CoreLog(category: "Connection")

/// Manages a TCP connection to an Apple TV's Companion Link service.
/// Handles frame parsing, encryption, and request/response correlation.
final class CompanionConnection {
    let queue = DispatchQueue(label: "com.itsytv.companion", qos: .userInitiated)
    private let queueKey = DispatchSpecificKey<Void>()

    private var connection: NWConnection?
    private var buffer = Data()
    private var crypto: CompanionCrypto?
    private var nextXID: Int64
    private var pendingResponses: [Int64: (OPACK.Value) -> Void] = [:]
    private var keepAliveTimer: DispatchSourceTimer?
    private var _touchBaseTimestamp: TimeInterval = 0

    var touchBaseTimestamp: TimeInterval {
        get { onQueue { _touchBaseTimestamp } }
        set { onQueue { _touchBaseTimestamp = newValue } }
    }

    var onFrame: ((CompanionFrame) -> Void)?
    var onConnect: (() -> Void)?
    var onDisconnect: ((Swift.Error?) -> Void)?
    /// The system blocks local network access for this app. The connection keeps waiting and
    /// goes on by itself (`onConnect`) once the user allows access.
    var onLocalNetworkDenied: (() -> Void)?

    init() {
        nextXID = Int64.random(in: 1...10000)
        queue.setSpecific(key: queueKey, value: ())
    }

    func onQueue<T>(_ body: () -> T) -> T {
        if DispatchQueue.getSpecific(key: queueKey) != nil {
            return body()
        } else {
            return queue.sync(execute: body)
        }
    }

    /// Whether a connection waits because local network access is denied – either the path
    /// says so or the Bonjour resolve was refused (TN3179, "Check for local network access").
    static func isLocalNetworkDenied(_ error: NWError, unsatisfiedReason: NWPath.UnsatisfiedReason?) -> Bool {
        if case .localNetworkDenied? = unsatisfiedReason { return true }
        if case .dns(let code) = error, code == DNSServiceErrorType(kDNSServiceErr_PolicyDenied) { return true }
        return false
    }

    func connect(to endpoint: NWEndpoint) {
        onQueue {
            let connection = NWConnection(to: endpoint, using: .tcp)

            connection.stateUpdateHandler = { [weak self, weak connection] state in
                guard let self, let connection, self.connection === connection else { return }
                switch state {
                case .ready:
                    log.info("Connection ready")
                    self.onConnect?()
                    self.startReceivingLocked(on: connection)
                case .waiting(let error):
                    guard Self.isLocalNetworkDenied(error, unsatisfiedReason: connection.currentPath?.unsatisfiedReason) else {
                        log.info("Connection waiting: \(error.localizedDescription)")
                        return
                    }
                    log.warning("Local network access denied – waiting for the user to allow it")
                    self.onLocalNetworkDenied?()
                case .failed(let error):
                    self.onDisconnect?(error)
                case .cancelled:
                    self.onDisconnect?(nil)
                default:
                    break
                }
            }

            self.connection = connection
            connection.start(queue: self.queue)
        }
    }

    func connect(host: String, port: UInt16) {
        guard let nwPort = NWEndpoint.Port(rawValue: port) else {
            onDisconnect?(NSError(
                domain: "CompanionConnection",
                code: -1,
                userInfo: [NSLocalizedDescriptionKey: "Invalid port: \(port)"]
            ))
            return
        }
        let endpoint = NWEndpoint.hostPort(
            host: NWEndpoint.Host(host),
            port: nwPort
        )
        connect(to: endpoint)
    }

    func connectToService(name: String) {
        log.info("Connecting to service \(name)")
        let endpoint = NWEndpoint.service(
            name: name,
            type: "_companion-link._tcp",
            domain: "local.",
            interface: nil
        )
        connect(to: endpoint)
    }

    func disconnect() {
        onQueue {
            self.stopKeepAliveLocked()
            let conn = self.connection
            self.connection = nil
            self.crypto = nil
            self.buffer = Data()
            self.pendingResponses.removeAll()
            conn?.cancel()
        }
    }

    func enableEncryption(_ crypto: CompanionCrypto) {
        onQueue {
            self.crypto = crypto
        }
    }

    /// Start sending periodic NoOp frames to keep the connection alive.
    func startKeepAlive(interval: TimeInterval = 30) {
        onQueue {
            self.stopKeepAliveLocked()
            let timer = DispatchSource.makeTimerSource(queue: self.queue)
            timer.schedule(deadline: .now() + interval, repeating: interval)
            timer.setEventHandler { [weak self] in
                self?.sendKeepAliveLocked()
            }
            timer.resume()
            self.keepAliveTimer = timer
        }
    }

    /// Sends a single NoOp frame immediately to verify that the socket is still alive.
    func sendKeepAlive() {
        onQueue {
            self.sendKeepAliveLocked()
        }
    }

    func stopKeepAlive() {
        onQueue {
            self.stopKeepAliveLocked()
        }
    }

    private func sendKeepAliveLocked() {
        guard connection != nil else { return }
        log.debug("Sending keep-alive NoOp")
        sendLocked(frame: CompanionFrame(type: .noOp, payload: Data()), completion: nil)
    }

    private func stopKeepAliveLocked() {
        keepAliveTimer?.cancel()
        keepAliveTimer = nil
    }

    /// Send a raw frame. If encryption is active, encrypts the payload.
    func send(frame: CompanionFrame, completion: ((Swift.Error?) -> Void)? = nil) {
        onQueue {
            self.sendLocked(frame: frame, completion: completion)
        }
    }

    private func sendLocked(frame: CompanionFrame, completion: ((Swift.Error?) -> Void)?) {
        log.debug("Sending frame: type=\(String(describing: frame.type)) payload=\(frame.payload.count) bytes")
        let wireData: Data

        if let crypto, !frame.payload.isEmpty {
            // Build header with encrypted payload length (includes 16-byte tag)
            let encryptedLength = frame.payload.count + 16
            var header = Data(capacity: CompanionFrame.headerLength)
            header.append(frame.type.rawValue)
            header.append(UInt8((encryptedLength >> 16) & 0xFF))
            header.append(UInt8((encryptedLength >> 8) & 0xFF))
            header.append(UInt8(encryptedLength & 0xFF))

            do {
                let encrypted = try crypto.encrypt(frame.payload, aad: header)
                wireData = header + encrypted
            } catch {
                completion?(error)
                return
            }
        } else {
            wireData = frame.serialize()
        }

        connection?.send(content: wireData, completion: .contentProcessed { error in
            completion?(error)
        })
    }

    /// Send an OPACK command as an encrypted (or unencrypted) frame.
    func sendCommand(_ payload: OPACK.Value, completion: ((Swift.Error?) -> Void)? = nil) {
        let data = OPACK.pack(payload)
        onQueue {
            let frameType: CompanionFrameType = self.crypto != nil ? .opackEncrypted : .opackUnencrypted
            self.sendLocked(frame: CompanionFrame(type: frameType, payload: data), completion: completion)
        }
    }

    /// Send a request (type=2) with an auto-incrementing XID. Returns the XID used.
    @discardableResult
    func sendRequest(
        eventName: String? = nil,
        content: OPACK.Value? = nil,
        responseHandler: ((OPACK.Value) -> Void)? = nil,
        completion: ((Swift.Error?) -> Void)? = nil
    ) -> Int64 {
        onQueue {
            let xid = self.nextXID
            self.nextXID += 1

            if let responseHandler {
                self.pendingResponses[xid] = responseHandler
            }

            var pairs: [(String, OPACK.Value)] = [
                ("_t", .int(CompanionMessageType.request.rawValue)),
                ("_x", .int(xid)),
            ]
            if let eventName {
                pairs.append(("_i", .string(eventName)))
            }
            if let content {
                pairs.append(("_c", content))
            }

            let data = OPACK.pack(.dictionary(pairs))
            let frameType: CompanionFrameType = self.crypto != nil ? .opackEncrypted : .opackUnencrypted
            self.sendLocked(frame: CompanionFrame(type: frameType, payload: data), completion: completion)
            return xid
        }
    }

    /// Dispatch a response to its pending handler. Returns true if a handler was found.
    @discardableResult
    func dispatchResponse(xid: Int64, message: OPACK.Value) -> Bool {
        let handler: ((OPACK.Value) -> Void)? = onQueue {
            guard let handler = self.pendingResponses.removeValue(forKey: xid) else {
                log.debug("No pending handler for xid=\(xid) (pending: \(self.pendingResponses.keys.sorted()))")
                return nil
            }
            log.debug("Dispatching response for xid=\(xid)")
            return handler
        }
        guard let handler else { return false }
        handler(message)
        return true
    }

    /// Send an event (type=1).
    func sendEvent(name: String, content: OPACK.Value? = nil, completion: ((Swift.Error?) -> Void)? = nil) {
        var pairs: [(String, OPACK.Value)] = [
            ("_t", .int(CompanionMessageType.event.rawValue)),
            ("_i", .string(name)),
        ]
        if let content {
            pairs.append(("_c", content))
        }
        sendCommand(.dictionary(pairs), completion: completion)
    }

    // MARK: - Receiving

    private func startReceivingLocked(on conn: NWConnection) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self, weak conn] content, _, isComplete, error in
            guard let self, let conn, self.connection === conn else { return }

            if let content {
                log.debug("Received \(content.count) bytes on wire (buffer was \(self.buffer.count) bytes)")
                self.buffer.append(content)
                guard self.processBufferLocked() else { return }
            }
            if isComplete {
                log.info("Connection complete (EOF)")
                self.onDisconnect?(nil)
            } else if let error {
                log.error("Connection error: \(error.localizedDescription)")
                self.onDisconnect?(error)
            } else {
                self.startReceivingLocked(on: conn)
            }
        }
    }

    /// Feed raw wire bytes into the receive buffer (for unit tests).
    @discardableResult
    func processIncomingData(_ data: Data) -> Bool {
        onQueue {
            self.buffer.append(data)
            return self.processBufferLocked()
        }
    }

    @discardableResult
    private func processBufferLocked() -> Bool {
        while true {
            guard let (frame, consumed) = CompanionFrame.parse(from: buffer) else { break }

            var processed = frame

            // Decrypt if needed
            if let crypto, !frame.payload.isEmpty,
               (frame.type == .opackEncrypted || frame.type == .pairVerifyNext || frame.type == .pairSetupNext) {
                // Reconstruct the header as AAD
                let aad = Data([
                    frame.type.rawValue,
                    UInt8((frame.payload.count >> 16) & 0xFF),
                    UInt8((frame.payload.count >> 8) & 0xFF),
                    UInt8(frame.payload.count & 0xFF),
                ])
                do {
                    let decrypted = try crypto.decrypt(frame.payload, aad: aad)
                    processed = CompanionFrame(type: frame.type, payload: decrypted)
                } catch {
                    log.error("Decrypt failed: \(error.localizedDescription)")
                    buffer = Data()
                    onDisconnect?(error)
                    return false
                }
            }

            buffer = Data(buffer.dropFirst(consumed))
            onFrame?(processed)
        }
        return true
    }
}
