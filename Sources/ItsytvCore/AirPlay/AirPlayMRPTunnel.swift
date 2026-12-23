import Foundation
import os.log

private let log = CoreLog(category: "AirPlayMRPTunnel")

/// Orchestrates the full AirPlay 2 tunnel setup sequence to transport MRP protobufs.
/// Provides the same interface as the old MRPConnection: connect, send, onMessage, onReady, onDisconnect.
///
/// Sequence: TCP connect → pair-verify → enable HAP encryption → SETUP event channel →
/// connect event channel → RECORD → SETUP data channel → connect data channel →
/// start feedback → call onReady.
final class AirPlayMRPTunnel {

    var onMessage: ((MRP_ProtocolMessage) -> Void)?
    var onDisconnect: ((Swift.Error?) -> Void)?
    var onReady: (() -> Void)?

    private let queue = DispatchQueue(label: "com.itsytv.airplay-tunnel", qos: .userInitiated)
    private let queueKey = DispatchSpecificKey<Void>()

    private var controlChannel: AirPlayControlChannel?
    private var eventChannel: HAPChannel?
    private var dataChannel: DataStreamChannel?
    private var host: String = ""
    private var heartbeatTimer: DispatchSourceTimer?
    private var disconnected = false
    private var eventBuffer = Data()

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

    func connect(host: String, port: UInt16, credentials: HAPCredentials) {
        onQueue {
            log.info("AirPlayMRPTunnel starting: \(host):\(port)")
            self.host = host
            self.disconnected = false
            self.eventBuffer = Data()

            let control = AirPlayControlChannel()
            self.controlChannel = control

            control.onDisconnect = { [weak self] error in
                log.info("AirPlay control channel disconnected")
                self?.queue.async {
                    self?.handleDisconnectLocked(error)
                }
            }

            control.connect(host: host, port: port) { [weak self] result in
                self?.queue.async {
                    guard let self, !self.disconnected else { return }
                    switch result {
                    case .failure(let error):
                        log.error("AirPlay connect failed: \(error.localizedDescription)")
                        self.handleDisconnectLocked(error)
                    case .success:
                        self.startPairVerifyLocked(credentials: credentials)
                    }
                }
            }
        }
    }

    func disconnect() {
        let channels: (DataStreamChannel?, HAPChannel?, AirPlayControlChannel?) = onQueue {
            self.disconnected = true
            self.stopHeartbeatLocked()
            self.eventBuffer = Data()
            let d = self.dataChannel
            let e = self.eventChannel
            let c = self.controlChannel
            self.dataChannel = nil
            self.eventChannel = nil
            self.controlChannel = nil
            return (d, e, c)
        }
        channels.0?.onDisconnect = nil
        channels.0?.disconnect()
        channels.1?.onDisconnect = nil
        channels.1?.disconnect()
        channels.2?.onDisconnect = nil
        channels.2?.disconnect()
    }

    // MARK: - Send

    func send(_ message: MRP_ProtocolMessage) {
        let channel = onQueue { self.dataChannel }
        channel?.sendProtobuf(message)
    }

    // MARK: - Heartbeat

    func startHeartbeat(interval: TimeInterval = 30) {
        onQueue {
            self.stopHeartbeatLocked()
            let timer = DispatchSource.makeTimerSource(queue: self.queue)
            timer.schedule(deadline: .now() + interval, repeating: interval)
            timer.setEventHandler { [weak self] in
                guard let self, let channel = self.dataChannel else { return }
                var msg = MRP_ProtocolMessage()
                msg.type = .genericMessage
                msg.uniqueIdentifier = UUID().uuidString.uppercased()
                channel.sendProtobuf(msg)
            }
            timer.resume()
            self.heartbeatTimer = timer
        }
    }

    private func stopHeartbeatLocked() {
        heartbeatTimer?.cancel()
        heartbeatTimer = nil
    }

    // MARK: - Setup sequence

    private func startPairVerifyLocked(credentials: HAPCredentials) {
        guard let controlChannel else { return }
        log.info("AirPlay starting pair-verify")

        controlChannel.pairVerify(credentials: credentials) { [weak self] result in
            self?.queue.async {
                guard let self, !self.disconnected else { return }
                switch result {
                case .failure(let error):
                    log.error("AirPlay pair-verify failed: \(error.localizedDescription)")
                    self.handleDisconnectLocked(error)
                case .success(let verify):
                    self.enableControlEncryptionLocked(verify: verify)
                }
            }
        }
    }

    private func enableControlEncryptionLocked(verify: AirPlayPairVerify) {
        guard let controlChannel else { return }

        guard controlChannel.enableEncryption(verify: verify) else {
            handleDisconnectLocked(AirPlayControlChannel.Error.pairVerifyFailed("Failed to derive control keys"))
            return
        }

        log.info("AirPlay control encryption enabled, setting up event channel")
        setupEventChannelLocked(verify: verify)
    }

    private func setupEventChannelLocked(verify: AirPlayPairVerify) {
        guard let controlChannel else { return }

        controlChannel.setupEventChannel { [weak self] result in
            self?.queue.async {
                guard let self, !self.disconnected else { return }
                switch result {
                case .failure(let error):
                    log.error("AirPlay event channel setup failed: \(error.localizedDescription)")
                    self.handleDisconnectLocked(error)
                case .success(let eventPort):
                    self.connectEventChannelLocked(port: eventPort, verify: verify)
                }
            }
        }
    }

    private func connectEventChannelLocked(port: UInt16, verify: AirPlayPairVerify) {
        // Event channel keys — note: output/input are REVERSED because the connection
        // comes FROM the receiver
        guard let keys = verify.deriveKeys(
            salt: "Events-Salt",
            outputInfo: "Events-Read-Encryption-Key",  // reversed: Read becomes our Output
            inputInfo: "Events-Write-Encryption-Key"    // reversed: Write becomes our Input
        ) else {
            handleDisconnectLocked(AirPlayControlChannel.Error.pairVerifyFailed("Failed to derive event keys"))
            return
        }

        let event = HAPChannel(queueLabel: "com.itsytv.airplay-event")
        self.eventChannel = event

        // The Apple TV sends HTTP requests on the event channel.
        // We must reply with 200 OK or it tears down the session.
        event.onData = { [weak self] data in
            self?.queue.async {
                self?.handleEventChannelDataLocked(data)
            }
        }

        event.onDisconnect = { [weak self] error in
            log.info("AirPlay event channel disconnected")
            self?.queue.async {
                self?.handleDisconnectLocked(error)
            }
        }

        event.connect(host: host, port: port, outputKey: keys.output, inputKey: keys.input) { [weak self] result in
            self?.queue.async {
                guard let self, !self.disconnected else { return }
                switch result {
                case .failure(let error):
                    log.error("AirPlay event channel connect failed: \(error.localizedDescription)")
                    self.handleDisconnectLocked(error)
                case .success:
                    log.info("AirPlay event channel connected")
                    self.sendRecordThenSetupDataLocked(verify: verify)
                }
            }
        }
    }

    private func sendRecordThenSetupDataLocked(verify: AirPlayPairVerify) {
        guard let controlChannel else { return }

        controlChannel.sendRecord { [weak self] result in
            self?.queue.async {
                guard let self, !self.disconnected else { return }
                switch result {
                case .failure(let error):
                    log.error("AirPlay RECORD failed: \(error.localizedDescription)")
                    self.handleDisconnectLocked(error)
                case .success:
                    log.info("AirPlay RECORD sent, setting up data channel")
                    self.setupDataChannelLocked(verify: verify)
                }
            }
        }
    }

    private func setupDataChannelLocked(verify: AirPlayPairVerify) {
        guard let controlChannel else { return }

        let seed = UInt64.random(in: 0...UInt64(Int.max))

        controlChannel.setupDataStream(seed: seed) { [weak self] result in
            self?.queue.async {
                guard let self, !self.disconnected else { return }
                switch result {
                case .failure(let error):
                    log.error("AirPlay data channel setup failed: \(error.localizedDescription)")
                    self.handleDisconnectLocked(error)
                case .success(let dataPort):
                    self.connectDataChannelLocked(port: dataPort, seed: seed, verify: verify)
                }
            }
        }
    }

    private func connectDataChannelLocked(port: UInt16, seed: UInt64, verify: AirPlayPairVerify) {
        // Data stream keys — seed appended to salt as string
        let salt = "DataStream-Salt" + String(seed)
        guard let keys = verify.deriveKeys(
            salt: salt,
            outputInfo: "DataStream-Output-Encryption-Key",
            inputInfo: "DataStream-Input-Encryption-Key"
        ) else {
            handleDisconnectLocked(AirPlayControlChannel.Error.pairVerifyFailed("Failed to derive data stream keys"))
            return
        }

        let data = DataStreamChannel()
        self.dataChannel = data

        data.onProtobuf = { [weak self] message in
            self?.onMessage?(message)
        }

        data.onDisconnect = { [weak self] error in
            log.info("AirPlay data channel disconnected")
            self?.queue.async {
                self?.handleDisconnectLocked(error)
            }
        }

        data.connect(host: host, port: port, outputKey: keys.output, inputKey: keys.input) { [weak self] result in
            self?.queue.async {
                guard let self, !self.disconnected else { return }
                switch result {
                case .failure(let error):
                    log.error("AirPlay data channel connect failed: \(error.localizedDescription)")
                    self.handleDisconnectLocked(error)
                case .success:
                    log.info("AirPlay tunnel fully established")
                    self.controlChannel?.startFeedback()
                    self.onReady?()
                }
            }
        }
    }

    // MARK: - Event channel handling

    private func handleEventChannelDataLocked(_ data: Data) {
        eventBuffer.append(data)
        let responses = Self.consumeEventRequests(from: &eventBuffer)
        for response in responses {
            eventChannel?.send(response)
            log.info("Event channel responded with 200 OK")
        }
    }

    /// Parses and consumes all complete HTTP/RTSP requests from `buffer`, returning
    /// a `200 OK` response for each consumed request while leaving any incomplete trailing bytes.
    static func consumeEventRequests(from buffer: inout Data) -> [Data] {
        var responses: [Data] = []

        while let separatorRange = buffer.httpHeaderSeparatorRange() {
            let headerData = Data(buffer[buffer.startIndex..<separatorRange.lowerBound])
            guard let headerStr = String(data: headerData, encoding: .utf8) else {
                buffer = Data()
                break
            }

            let lines = headerStr.components(separatedBy: "\r\n")
            var contentLength = 0
            var cseq = ""
            var server = ""
            var proto = "RTSP/1.0"

            for line in lines.dropFirst() {
                let lower = line.lowercased()
                if lower.hasPrefix("content-length:") {
                    let parsed = Int(line.dropFirst("content-length:".count).trimmingCharacters(in: .whitespaces)) ?? 0
                    contentLength = max(0, parsed)
                } else if lower.hasPrefix("cseq:") {
                    cseq = line.dropFirst("cseq:".count).trimmingCharacters(in: .whitespaces)
                } else if lower.hasPrefix("server:") {
                    server = line.dropFirst("server:".count).trimmingCharacters(in: .whitespaces)
                }
            }

            if let firstLine = lines.first {
                let parts = firstLine.components(separatedBy: " ")
                if parts.count >= 3, let last = parts.last, !last.isEmpty {
                    proto = last
                }
            }

            let bodyStart = separatorRange.upperBound
            let available = buffer.distance(from: bodyStart, to: buffer.endIndex)
            guard available >= contentLength else { break }

            log.info("Event channel request: \(lines.first ?? "?")")

            let bodyEnd = buffer.index(bodyStart, offsetBy: contentLength)
            buffer = Data(buffer[bodyEnd...])

            var response = "\(proto) 200 OK\r\n"
            response += "Content-Length: 0\r\n"
            response += "Audio-Latency: 0\r\n"
            if !server.isEmpty {
                response += "Server: \(server)\r\n"
            }
            if !cseq.isEmpty {
                response += "CSeq: \(cseq)\r\n"
            }
            response += "\r\n"

            responses.append(Data(response.utf8))
        }

        return responses
    }

    // MARK: - Disconnect handling

    private func handleDisconnectLocked(_ error: Swift.Error?) {
        guard !disconnected else { return }
        disconnected = true
        stopHeartbeatLocked()
        eventBuffer = Data()
        let d = dataChannel
        let e = eventChannel
        let c = controlChannel
        dataChannel = nil
        eventChannel = nil
        controlChannel = nil
        d?.onDisconnect = nil
        d?.disconnect()
        e?.onDisconnect = nil
        e?.disconnect()
        c?.onDisconnect = nil
        c?.disconnect()
        onDisconnect?(error)
    }
}
