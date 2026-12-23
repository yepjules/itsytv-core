import Foundation
import Network
import os.log

private let log = CoreLog(category: "HAPChannel")

/// Base class for HAP-encrypted TCP channels (event channel, data stream channel).
/// Handles TCP connect + HAP session encryption for all data.
class HAPChannel {
    let queue: DispatchQueue
    private let queueKey = DispatchSpecificKey<Void>()

    private var connection: NWConnection?
    private var hapSession: HAPSession?
    private var receiveLoop = false
    private var didNotifyDisconnect = false

    var onData: ((Data) -> Void)?
    var onDisconnect: ((Swift.Error?) -> Void)?

    init(queueLabel: String = "com.itsytv.hap-channel") {
        queue = DispatchQueue(label: queueLabel, qos: .userInitiated)
        queue.setSpecific(key: queueKey, value: ())
    }

    func onQueue<T>(_ body: () -> T) -> T {
        if DispatchQueue.getSpecific(key: queueKey) != nil {
            return body()
        } else {
            return queue.sync(execute: body)
        }
    }

    // MARK: - Connect

    func connect(
        host: String,
        port: UInt16,
        outputKey: Data,
        inputKey: Data,
        completion: @escaping (Result<Void, Swift.Error>) -> Void
    ) {
        onQueue {
            log.info("HAPChannel connecting to \(host):\(port)")
            let nwHost = NWEndpoint.Host(host)
            let nwPort = NWEndpoint.Port(integerLiteral: port)
            let conn = NWConnection(host: nwHost, port: nwPort, using: .tcp)
            self.connection = conn
            self.hapSession = HAPSession(outputKey: outputKey, inputKey: inputKey)
            self.didNotifyDisconnect = false

            var connectCompletion: ((Result<Void, Swift.Error>) -> Void)? = completion
            var didConnect = false

            conn.stateUpdateHandler = { [weak self, weak conn] state in
                guard let self, let conn, self.connection === conn else { return }
                switch state {
                case .ready:
                    log.info("HAPChannel connected")
                    didConnect = true
                    self.startReceivingLocked(on: conn)
                    if let cb = connectCompletion {
                        connectCompletion = nil
                        cb(.success(()))
                    }
                case .failed(let error):
                    log.error("HAPChannel failed: \(error.localizedDescription)")
                    if let cb = connectCompletion {
                        connectCompletion = nil
                        cb(.failure(error))
                    } else if didConnect {
                        self.notifyDisconnectLocked(error)
                    }
                case .cancelled:
                    if let cb = connectCompletion {
                        connectCompletion = nil
                        cb(.failure(AirPlayControlChannel.Error.connectionFailed("Connection cancelled")))
                    } else if didConnect {
                        self.notifyDisconnectLocked(nil)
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
            self.receiveLoop = false
            let conn = self.connection
            self.connection = nil
            self.hapSession = nil
            conn?.cancel()
        }
    }

    // MARK: - Send

    func send(_ data: Data) {
        onQueue {
            guard let connection = self.connection, let hapSession = self.hapSession else { return }
            do {
                let encrypted = try hapSession.encrypt(data)
                log.info("HAPChannel sending \(data.count) plain → \(encrypted.count) encrypted bytes")
                connection.send(content: encrypted, completion: .contentProcessed { error in
                    if let error {
                        log.error("HAPChannel send failed: \(error.localizedDescription)")
                    }
                })
            } catch {
                log.error("HAPChannel encrypt failed: \(error.localizedDescription)")
            }
        }
    }

    // MARK: - Receive

    private func startReceivingLocked(on conn: NWConnection) {
        receiveLoop = true
        receiveNextLocked(on: conn)
    }

    private func notifyDisconnectLocked(_ error: Swift.Error?) {
        guard !didNotifyDisconnect else { return }
        didNotifyDisconnect = true
        receiveLoop = false
        onDisconnect?(error)
    }

    private func receiveNextLocked(on conn: NWConnection) {
        guard receiveLoop, connection === conn else { return }

        conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self, weak conn] content, _, isComplete, error in
            guard let self, let conn, self.connection === conn else { return }

            if let content {
                log.info("HAPChannel received \(content.count) raw bytes, isComplete=\(isComplete)")
                if let hapSession = self.hapSession {
                    do {
                        let decrypted = try hapSession.decrypt(content)
                        if !decrypted.isEmpty {
                            log.info("HAPChannel decrypted \(decrypted.count) bytes")
                            self.onData?(decrypted)
                        }
                    } catch {
                        log.error("HAPChannel decrypt failed: \(error.localizedDescription)")
                        self.notifyDisconnectLocked(error)
                        return
                    }
                }
            } else {
                log.info("HAPChannel receive: no content, isComplete=\(isComplete), error=\(error?.localizedDescription ?? "nil")")
            }

            if isComplete {
                log.info("HAPChannel connection complete (remote closed)")
                self.notifyDisconnectLocked(nil)
            } else if let error {
                log.error("HAPChannel receive error: \(error.localizedDescription)")
                self.notifyDisconnectLocked(error)
            } else {
                self.receiveNextLocked(on: conn)
            }
        }
    }
}
