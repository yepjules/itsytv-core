import Foundation
import os.log

private let log = CoreLog(category: "MRP")

/// Orchestrates the MRP protocol lifecycle: connect via AirPlay tunnel, subscribe
/// to now-playing updates, and send media commands.
///
/// Transport encryption is handled by AirPlayMRPTunnel at the AirPlay layer.
/// MRP-level pair-verify is NOT needed when tunneled over AirPlay (pyatv confirms
/// the MRP service has no credentials in this case).
@Observable
public final class MRPManager {
    public var nowPlaying: NowPlayingState?
    public var supportedCommands: Set<MediaCommand> = []
    /// Preferred skip intervals per command, as reported by the active app.
    public var preferredSkipIntervals: [MediaCommand: Double] = [:]
    public var activeAppBundleID: String?
    public var onDisconnect: ((Error?) -> Void)?
    public var onReady: (() -> Void)?
    public var onKeyboardFocusChange: ((Bool) -> Void)?
    public var isConnected: Bool { onQueue { tunnel != nil } }

    private let queue = DispatchQueue(label: "com.itsytv.mrp", qos: .userInitiated)
    private let queueKey = DispatchSpecificKey<Void>()

    private var tunnel: AirPlayMRPTunnel?
    private var credentials: HAPCredentials?

    /// Pending response handlers keyed by identifier string
    private var pendingResponses: [String: (MRP_ProtocolMessage?) -> Void] = [:]

    /// Commands queued while connecting (between `beginConnecting()` and `startMRPSession` finishing)
    private var pendingCommands: [() -> Void] = []
    private var isConnecting = false

    /// Playback queue content items and current location (from setStateMessage)
    private var contentItems: [MRP_ContentItem] = []
    private var queueLocation: UInt32 = 0
    private var artworkRequestPending = false
    private var currentContentIdentifier: String?
    private var artworkUnavailable = false
    private var lastPlaybackRate: Float = 0
    private var lastArtworkData: Data?

    private static let maxContentItems = 64

    /// Internal test hook to observe outgoing messages without a live AirPlay tunnel.
    var onSendForTesting: ((MRP_ProtocolMessage) -> Void)?

    var pendingCommandCount: Int {
        onQueue { pendingCommands.count }
    }

    var isConnectingState: Bool {
        onQueue { isConnecting }
    }

    var contentItemCount: Int {
        onQueue { contentItems.count }
    }

    public init() {
        queue.setSpecific(key: queueKey, value: ())
    }

    private func onQueue<T>(_ body: () -> T) -> T {
        if DispatchQueue.getSpecific(key: queueKey) != nil {
            return body()
        } else {
            return queue.sync(execute: body)
        }
    }

    // MARK: - Connection lifecycle

    /// Signals that a connection sequence is in progress so media commands sent
    /// before the AirPlay MRP tunnel finishes connecting are queued and flushed on ready.
    public func beginConnecting() {
        onQueue {
            self.isConnecting = true
        }
    }

    public func connect(host: String, port: UInt16, credentials: HAPCredentials) {
        log.info("MRP connect: \(host):\(port)")
        let previousTunnel = resetState(clearPendingCommands: false, keepConnecting: true)
        previousTunnel?.disconnect()

        let tunnel = AirPlayMRPTunnel()
        onQueue {
            self.credentials = credentials
            self.tunnel = tunnel
            self.isConnecting = true
        }

        tunnel.onDisconnect = { [weak self, weak tunnel] error in
            if let error {
                log.error("MRP disconnected: \(error.localizedDescription)")
            } else {
                log.info("MRP disconnected")
            }
            self?.queue.async {
                guard let self, self.tunnel === tunnel else { return }
                self.tunnel = nil
                self.isConnecting = false
                self.pendingCommands.removeAll()
                self.pendingResponses.removeAll()
                self.contentItems = []
                self.queueLocation = 0
                self.artworkRequestPending = false
                self.artworkUnavailable = false
                self.currentContentIdentifier = nil
                self.lastPlaybackRate = 0
                self.lastArtworkData = nil
                DispatchQueue.main.async {
                    self.nowPlaying = nil
                    self.supportedCommands = []
                    self.preferredSkipIntervals = [:]
                    self.onDisconnect?(error)
                }
            }
        }

        tunnel.onMessage = { [weak self] message in
            self?.queue.async {
                self?.handleMessageLocked(message)
            }
        }

        tunnel.onReady = { [weak self] in
            log.info("MRP tunnel ready")
            self?.queue.async {
                self?.startMRPSessionLocked()
            }
        }

        tunnel.connect(host: host, port: port, credentials: credentials)
    }

    public func disconnect() {
        let oldTunnel = resetState(clearPendingCommands: true, keepConnecting: false)
        oldTunnel?.disconnect()

        let clearObservableState = {
            self.nowPlaying = nil
            self.supportedCommands = []
            self.preferredSkipIntervals = [:]
            self.activeAppBundleID = nil
        }
        if Thread.isMainThread {
            clearObservableState()
        } else {
            DispatchQueue.main.async(execute: clearObservableState)
        }
    }

    private func resetState(clearPendingCommands: Bool, keepConnecting: Bool) -> AirPlayMRPTunnel? {
        onQueue {
            let oldTunnel = self.tunnel
            self.tunnel = nil
            self.credentials = nil
            self.pendingResponses.removeAll()
            self.contentItems = []
            self.queueLocation = 0
            self.artworkRequestPending = false
            self.artworkUnavailable = false
            self.currentContentIdentifier = nil
            self.lastPlaybackRate = 0
            self.lastArtworkData = nil
            self.isConnecting = keepConnecting
            if clearPendingCommands {
                self.pendingCommands.removeAll()
            }
            return oldTunnel
        }
    }

    // MARK: - Media commands

    public func sendCommand(_ command: MediaCommand) {
        enqueueOrPerform { [weak self] in
            self?.performSendCommand(command)
        }
    }

    private func performSendCommand(_ command: MediaCommand) {
        var sendCmd = MRP_SendCommandMessage()
        sendCmd.command = command.mrpCommand

        var message = MRP_ProtocolMessage()
        message.type = .sendCommandMessage
        message.MRP_sendCommandMessage = sendCmd

        sendOverTunnel(message)
    }

    /// Send a skip command with a time interval in seconds.
    public func sendSkip(_ command: MediaCommand, interval: Float = 15) {
        enqueueOrPerform { [weak self] in
            self?.performSendSkip(command, interval: interval)
        }
    }

    private func performSendSkip(_ command: MediaCommand, interval: Float) {
        var options = MRP_CommandOptions()
        options.skipInterval = interval

        var sendCmd = MRP_SendCommandMessage()
        sendCmd.command = command.mrpCommand
        sendCmd.options = options

        var message = MRP_ProtocolMessage()
        message.type = .sendCommandMessage
        message.MRP_sendCommandMessage = sendCmd

        sendOverTunnel(message)
    }

    /// Send a raw HID event (usage page + usage code + down/up).
    ///
    /// This is used for hardware-level key events like mute that are not
    /// part of the media command set. The binary format matches what pyatv
    /// sends via `SEND_HID_EVENT_MESSAGE`.
    public func sendHidEvent(usagePage: UInt16, usage: UInt16, down: Bool) {
        let hasTransport: Bool = onQueue { self.tunnel != nil || self.onSendForTesting != nil }
        guard hasTransport else {
            log.debug("sendHidEvent: no MRP tunnel")
            return
        }

        // Hardcoded mach AbsoluteTime (device does not care about the value)
        let absTime = Data([0x43, 0x89, 0x22, 0xcf, 0x08, 0x02, 0x00, 0x00])

        // Binary layout must exactly match pyatv's send_hid_event format (35 bytes)
        let padding = Data([
            0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
            0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
            0x02, 0x00, 0x00, 0x00, 0x20, 0x00, 0x00, 0x00,
            0x03, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00,
            0x00, 0x00, 0x00
        ])

        var payload = Data()
        payload.append(UInt8(usagePage >> 8))
        payload.append(UInt8(usagePage & 0xFF))
        payload.append(UInt8(usage >> 8))
        payload.append(UInt8(usage & 0xFF))
        payload.append(UInt8(0x00))
        payload.append(UInt8(down ? 0x01 : 0x00))

        let trailer = Data([0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00])

        let eventData = absTime + padding + payload + trailer
        log.debug("sendHidEvent: page=\(usagePage) usage=\(usage) down=\(down) bytes=\(eventData.count) hex=\(eventData.map { String(format: "%02x", $0) }.joined())")

        var event = MRP_SendHIDEventMessage()
        event.hidEventData = eventData

        var message = MRP_ProtocolMessage()
        message.type = .sendHidEventMessage
        message.uniqueIdentifier = UUID().uuidString.uppercased()
        message.MRP_sendHIDEventMessage = event

        sendOverTunnel(message)
    }

    /// Toggle mute on/off via HDMI-CEC.
    ///
    /// Sends USB HID Consumer usage page (0x0C) mute key (0xE2),
    /// followed by a GENERIC_MESSAGE flush to reset protocol state.
    /// Without the flush, subsequent button presses can break.
    public func toggleMute() {
        enqueueOrPerform { [weak self] in
            self?.performToggleMute()
        }
    }

    private func performToggleMute() {
        let connected = isConnected
        log.debug("toggleMute called, tunnel connected: \(connected)")
        sendHidEvent(usagePage: 0x000C, usage: 0x00E2, down: true)
        sendHidEvent(usagePage: 0x000C, usage: 0x00E2, down: false)

        // Flush: send a GENERIC_MESSAGE and wait for response.
        // This prevents protocol state corruption after HID events.
        var flush = MRP_ProtocolMessage()
        flush.type = .genericMessage
        sendAndReceive(&flush) { _ in
            log.debug("toggleMute flush complete")
        }
    }

    /// Set volume directly (0.0 = muted, 1.0 = max).
    public func setVolume(_ level: Float) {
        var vol = MRP_SetVolumeMessage()
        vol.volume = level

        var message = MRP_ProtocolMessage()
        message.type = .setVolumeMessage
        message.MRP_setVolumeMessage = vol

        let connected = isConnected
        log.info("MRP setVolume: \(level), tunnel: \(connected), hasExt: \(message.hasMRP_setVolumeMessage)")
        sendOverTunnel(message)
    }

    /// Re-request the playback queue to get fresh elapsed time (e.g. after returning from background).
    public func refreshNowPlaying() {
        onQueue {
            guard self.tunnel != nil else { return }
            self.sendPlaybackQueueRequestLocked()
        }
    }

    public func seekToPosition(_ position: Double) {
        enqueueOrPerform { [weak self] in
            self?.performSeekToPosition(position)
        }
    }

    private func performSeekToPosition(_ position: Double) {
        var options = MRP_CommandOptions()
        options.playbackPosition = position

        var sendCmd = MRP_SendCommandMessage()
        sendCmd.command = .seekToPlaybackPosition
        sendCmd.options = options

        var message = MRP_ProtocolMessage()
        message.type = .sendCommandMessage
        message.MRP_sendCommandMessage = sendCmd

        sendOverTunnel(message)
    }

    private func enqueueOrPerform(_ action: @escaping () -> Void) {
        let queued: Bool = onQueue {
            if self.isConnecting {
                self.pendingCommands.append(action)
                return true
            }
            return false
        }
        if !queued {
            action()
        }
    }

    private func sendOverTunnel(_ message: MRP_ProtocolMessage) {
        let (activeTunnel, testHook): (AirPlayMRPTunnel?, ((MRP_ProtocolMessage) -> Void)?) = onQueue {
            (self.tunnel, self.onSendForTesting)
        }
        if let activeTunnel {
            activeTunnel.send(message)
        } else {
            testHook?(message)
        }
    }

    // MARK: - Send and receive

    /// Send a message and wait for a response matched by identifier.
    /// If no response arrives within 5 seconds, the handler fires with nil.
    private func sendAndReceive(
        _ message: inout MRP_ProtocolMessage,
        completion: @escaping (MRP_ProtocolMessage?) -> Void
    ) {
        let identifier = UUID().uuidString.uppercased()
        message.identifier = identifier
        let typeDesc = String(describing: message.type)
        let msgCopy = message

        onQueue {
            self.pendingResponses[identifier] = { response in
                completion(response)
            }
            log.info("MRP send: \(typeDesc)")
            self.sendOverTunnelLocked(msgCopy)

            // Timeout after 5 seconds
            self.queue.asyncAfter(deadline: .now() + 5) { [weak self] in
                guard let self else { return }
                if let handler = self.pendingResponses.removeValue(forKey: identifier) {
                    log.warning("MRP timeout: \(typeDesc)")
                    handler(nil)
                }
            }
        }
    }

    private func sendOverTunnelLocked(_ message: MRP_ProtocolMessage) {
        if let tunnel {
            tunnel.send(message)
        } else {
            onSendForTesting?(message)
        }
    }

    // MARK: - Message handling

    func handleMessageForTesting(_ message: MRP_ProtocolMessage) {
        onQueue {
            self.handleMessageLocked(message)
        }
    }

    private func handleMessageLocked(_ message: MRP_ProtocolMessage) {
        guard message.hasType else { return }
        let type = message.type

        // Check for pending response handler by identifier
        if message.hasIdentifier {
            let id = message.identifier
            if let handler = pendingResponses.removeValue(forKey: id) {
                handler(message)
                return
            }
        }

        switch type {
        case .setStateMessage:
            handleSetStateLocked(message)
        case .updateContentItemMessage:
            handleUpdateContentItemLocked(message)
        default:
            break
        }
    }

    // MARK: - Session initialization

    private func startMRPSessionLocked() {
        sendDeviceInfoLocked { [weak self] _ in
            guard let self else { return }
            self.onQueue {
                self.sendSetConnectionStateLocked()
                self.sendClientUpdatesConfigLocked { [weak self] _ in
                    guard let self else { return }
                    self.onQueue {
                        self.sendPlaybackQueueRequestLocked()
                        self.tunnel?.startHeartbeat()
                        log.info("MRP session initialized")
                        self.finishSessionSetupLocked()
                    }
                }
            }
        }
    }

    func finishSessionSetupForTesting() {
        onQueue {
            self.finishSessionSetupLocked()
        }
    }

    private func finishSessionSetupLocked() {
        isConnecting = false
        let queued = pendingCommands
        pendingCommands.removeAll()
        for command in queued {
            command()
        }
        onReady?()
    }

    // MARK: - Device info

    private func sendDeviceInfoLocked(completion: @escaping (MRP_ProtocolMessage?) -> Void) {
        guard let credentials else { return }

        var deviceInfo = MRP_DeviceInfoMessage()
        deviceInfo.uniqueIdentifier = credentials.clientID
        deviceInfo.name = "itsytv"
        deviceInfo.localizedModelName = "iPhone"
        deviceInfo.applicationBundleIdentifier = "com.apple.TVRemote"
        deviceInfo.applicationBundleVersion = "344.28"
        deviceInfo.protocolVersion = 1
        deviceInfo.lastSupportedMessageType = 108
        deviceInfo.supportsSystemPairing = true
        deviceInfo.allowsPairing = true
        deviceInfo.supportsAcl = true
        deviceInfo.supportsSharedQueue = true
        deviceInfo.supportsExtendedMotion = true
        deviceInfo.sharedQueueVersion = 2
        deviceInfo.systemMediaApplication = "com.apple.TVMusic"
        deviceInfo.deviceClass = .iPhone
        deviceInfo.logicalDeviceCount = 1

        var msg = MRP_ProtocolMessage()
        msg.type = .deviceInfoMessage
        msg.MRP_deviceInfoMessage = deviceInfo

        sendAndReceive(&msg, completion: completion)
    }

    // MARK: - Set connection state

    private func sendSetConnectionStateLocked() {
        var connState = MRP_SetConnectionStateMessage()
        connState.state = .connected

        var msg = MRP_ProtocolMessage()
        msg.type = .setConnectionStateMessage
        msg.MRP_setConnectionStateMessage = connState

        sendOverTunnelLocked(msg)
    }

    // MARK: - Client updates config

    private func sendClientUpdatesConfigLocked(completion: @escaping (MRP_ProtocolMessage?) -> Void) {
        var config = MRP_ClientUpdatesConfigMessage()
        config.artworkUpdates = true
        config.nowPlayingUpdates = true
        config.volumeUpdates = true
        config.keyboardUpdates = true
        config.outputDeviceUpdates = true

        var msg = MRP_ProtocolMessage()
        msg.type = .clientUpdatesConfigMessage
        msg.MRP_clientUpdatesConfigMessage = config

        sendAndReceive(&msg, completion: completion)
    }

    // MARK: - Now playing updates

    private func handleSetStateLocked(_ message: MRP_ProtocolMessage) {
        guard message.hasMRP_setStateMessage else { return }
        let state = message.MRP_setStateMessage

        if state.hasPlayerPath && state.playerPath.hasClient && state.playerPath.client.hasBundleIdentifier {
            let bundleID = state.playerPath.client.bundleIdentifier
            if !bundleID.isEmpty {
                DispatchQueue.main.async { self.activeAppBundleID = bundleID }
            }
        }

        if state.hasSupportedCommands {
            let infos = state.supportedCommands.supportedCommands
                .filter { $0.hasEnabled && $0.enabled && $0.hasCommand }
            let cmds = infos.compactMap { MediaCommand($0.command) }
            var intervals: [MediaCommand: Double] = [:]
            for info in infos {
                if let cmd = MediaCommand(info.command) {
                    if !info.preferredIntervals.isEmpty {
                        log.info("MRP cmd \(String(describing: cmd)): preferredIntervals=\(info.preferredIntervals)")
                        intervals[cmd] = info.preferredIntervals.first
                    }
                }
            }
            if !intervals.isEmpty {
                log.info("MRP skip intervals: \(intervals.map { "\($0.key): \($0.value)s" }.joined(separator: ", "))")
            }
            if cmds.isEmpty {
                lastArtworkData = nil
                lastPlaybackRate = 0
                currentContentIdentifier = nil
            }
            DispatchQueue.main.async {
                self.supportedCommands = Set(cmds)
                self.preferredSkipIntervals = intervals
                if cmds.isEmpty {
                    self.nowPlaying = nil
                }
            }
        }

        if state.hasPlaybackQueue {
            let queue = state.playbackQueue
            contentItems = queue.contentItems
            queueLocation = queue.hasLocation ? queue.location : 0
            updateNowPlayingFromContentItemsLocked()
        }

        if state.hasPlaybackState {
            let pbState = state.playbackState
            if pbState == .stopped {
                lastPlaybackRate = 0
                lastArtworkData = nil
                currentContentIdentifier = nil
                artworkUnavailable = false
            } else {
                lastPlaybackRate = (pbState == .playing) ? 1 : 0
            }
            DispatchQueue.main.async {
                if pbState == .stopped {
                    self.nowPlaying = nil
                } else if var current = self.nowPlaying {
                    // Snapshot current position before changing rate
                    current.elapsedTime = current.currentPosition
                    current.playbackRate = (pbState == .playing) ? 1 : 0
                    current.timestamp = Date()
                    self.nowPlaying = current
                } else if pbState == .playing {
                    self.requestArtworkIfNeeded()
                }
            }
        }
    }

    // MARK: - Content item updates

    private func handleUpdateContentItemLocked(_ message: MRP_ProtocolMessage) {
        guard message.hasMRP_updateContentItemMessage else { return }
        let update = message.MRP_updateContentItemMessage

        for item in update.contentItems {
            if item.hasIdentifier {
                if let idx = contentItems.firstIndex(where: { $0.hasIdentifier && $0.identifier == item.identifier }) {
                    contentItems[idx] = item
                } else {
                    contentItems.append(item)
                    while contentItems.count > Self.maxContentItems {
                        let activeIndex = Int(queueLocation) < contentItems.count ? Int(queueLocation) : 0
                        if activeIndex == 0, contentItems.count > 1 {
                            contentItems.remove(at: 1)
                        } else {
                            contentItems.removeFirst()
                            if queueLocation > 0 {
                                queueLocation -= 1
                            }
                        }
                    }
                }
            } else if contentItems.isEmpty {
                contentItems.append(item)
            } else {
                contentItems[0] = item
            }
        }

        updateNowPlayingFromContentItemsLocked()
    }

    // MARK: - Playback queue request

    /// Request the playback queue with artwork, guarded to prevent concurrent requests.
    private func requestArtworkIfNeeded() {
        queue.async { [weak self] in
            self?.requestArtworkIfNeededLocked()
        }
    }

    private func requestArtworkIfNeededLocked() {
        guard !artworkRequestPending else {
            log.info("[ART] request skipped, already pending")
            return
        }
        sendPlaybackQueueRequestLocked()
    }

    private func sendPlaybackQueueRequestLocked() {
        var request = MRP_PlaybackQueueRequestMessage()
        request.location = 0
        request.length = 1
        request.includeMetadata = true
        request.artworkWidth = 600
        request.artworkHeight = 600
        request.returnContentItemAssetsInUserCompletion = true

        var msg = MRP_ProtocolMessage()
        msg.type = .playbackQueueRequestMessage
        msg.MRP_playbackQueueRequestMessage = request

        artworkRequestPending = true
        sendAndReceive(&msg) { [weak self] response in
            guard let self else { return }
            self.onQueue {
                self.artworkRequestPending = false
                guard let response, response.hasMRP_setStateMessage else { return }
                self.handleSetStateLocked(response)
            }
        }
    }

    /// Build NowPlayingState from the current content item in the playback queue.
    private func updateNowPlayingFromContentItemsLocked() {
        guard !contentItems.isEmpty else {
            currentContentIdentifier = nil
            lastArtworkData = nil
            DispatchQueue.main.async { self.nowPlaying = nil }
            return
        }

        let index = Int(queueLocation)
        let item = index < contentItems.count ? contentItems[index] : contentItems[0]

        guard item.hasMetadata else { return }

        let meta = item.metadata
        let hasContent = meta.hasTitle || meta.hasTrackArtistName || meta.hasAlbumName

        guard hasContent else {
            currentContentIdentifier = nil
            lastArtworkData = nil
            DispatchQueue.main.async { self.nowPlaying = nil }
            return
        }

        let itemID = item.hasIdentifier ? item.identifier : nil
        let contentChanged = itemID != currentContentIdentifier
        currentContentIdentifier = itemID

        if contentChanged {
            artworkUnavailable = false
        }

        let playbackRate = meta.hasPlaybackRate ? meta.playbackRate : lastPlaybackRate
        lastPlaybackRate = playbackRate

        // elapsedTimeTimestamp is in Cocoa epoch (Jan 1, 2001)
        let timestamp: Date
        if meta.hasElapsedTimeTimestamp, meta.elapsedTimeTimestamp > 0 {
            let cocoaReferenceDate = Date(timeIntervalSince1970: 978_307_200) // Jan 1, 2001
            timestamp = cocoaReferenceDate.addingTimeInterval(meta.elapsedTimeTimestamp)
        } else {
            timestamp = Date()
        }

        // Only carry forward artwork if the content item hasn't changed
        let artworkData: Data?
        if item.hasArtworkData {
            artworkData = item.artworkData
            lastArtworkData = artworkData
            artworkUnavailable = false
            log.info("[ART] has artworkData (\(item.artworkData.count) bytes) contentChanged=\(contentChanged)")
        } else if contentChanged {
            artworkData = nil
            lastArtworkData = nil
            log.info("[ART] content changed, no artwork yet (id=\(itemID ?? "nil"))")
        } else {
            artworkData = lastArtworkData
            if artworkData == nil {
                artworkUnavailable = true
                log.info("[ART] no artwork, marking unavailable (id=\(itemID ?? "nil"))")
            } else {
                log.info("[ART] carried forward existing artwork (\(artworkData!.count) bytes)")
            }
        }

        let needsArtwork = artworkData == nil && !artworkUnavailable
        log.info("[ART] needsArtwork=\(needsArtwork) artworkUnavailable=\(self.artworkUnavailable) pending=\(self.artworkRequestPending)")

        let updatedState = NowPlayingState(
            title: meta.hasTitle ? meta.title : nil,
            artist: meta.hasTrackArtistName ? meta.trackArtistName : (meta.hasSubtitle ? meta.subtitle : nil),
            album: meta.hasAlbumName ? meta.albumName : nil,
            duration: meta.hasDuration ? meta.duration : nil,
            elapsedTime: meta.hasElapsedTime ? meta.elapsedTime : nil,
            playbackRate: playbackRate,
            timestamp: timestamp,
            artworkData: artworkData
        )

        if needsArtwork {
            log.info("[ART] requesting artwork")
            requestArtworkIfNeededLocked()
        }

        DispatchQueue.main.async {
            self.nowPlaying = updatedState
        }
    }
}
