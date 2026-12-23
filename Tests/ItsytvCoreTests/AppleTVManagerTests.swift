import XCTest
@testable import ItsytvCore

final class AppleTVManagerTests: XCTestCase {

    private var suiteName: String!
    private var defaults: UserDefaults!
    private var manager: AppleTVManager!

    private let testCredentials = HAPCredentials(
        clientLTSK: Data(repeating: 0x11, count: 32),
        clientLTPK: Data(repeating: 0x22, count: 32),
        clientID: "test-client-id",
        serverLTPK: Data(repeating: 0x33, count: 32),
        serverID: "test-server-id"
    )

    private func makeDevice(id: String = "Living Room", host: String = "127.0.0.1") -> AppleTVDevice {
        AppleTVDevice(
            id: id,
            name: id,
            host: host,
            port: 49152,
            modelName: "AppleTV11,1"
        )
    }

    override func setUp() {
        super.setUp()
        suiteName = "AppleTVManagerTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
        defaults.removePersistentDomain(forName: suiteName)
        LastConnectedDeviceStorage.userDefaults = defaults
        LastConnectedDeviceStorage.clear()
        manager = AppleTVManager()
    }

    override func tearDown() {
        manager.stopScanning()
        manager.disconnect()
        manager = nil
        LastConnectedDeviceStorage.clear()
        defaults.removePersistentDomain(forName: suiteName)
        LastConnectedDeviceStorage.userDefaults = .standard
        defaults = nil
        suiteName = nil
        super.tearDown()
    }

    // MARK: - disconnect() state reset

    func testDisconnectResetsHeldButton() {
        manager.pressDown(.menu)
        XCTAssertEqual(manager.heldButton, .menu)

        manager.disconnect()

        XCTAssertNil(manager.heldButton)
    }

    func testDisconnectResetsTouchStateAndBumpsTouchSequence() {
        manager.touchBegan()
        XCTAssertTrue(manager.touchIsActive)
        let sequenceDuringTouch = manager.touchSequenceID

        manager.disconnect()

        XCTAssertFalse(manager.touchIsActive)
        XCTAssertEqual(manager.touchSequenceID, sequenceDuringTouch &+ 1)
    }

    func testDisconnectClearsPendingCompanionCommands() {
        let device = makeDevice()
        manager.connect(to: device, preservingPendingCommands: false, credentials: testCredentials)
        XCTAssertEqual(manager.connectionStatus, .connecting)

        manager.pressButton(.select)
        manager.pressDown(.menu)
        manager.swipe(.up)
        XCTAssertEqual(manager.pendingCompanionCommands.count, 3)
        XCTAssertEqual(manager.heldButton, .menu)

        manager.disconnect()

        XCTAssertTrue(manager.pendingCompanionCommands.isEmpty)
        XCTAssertNil(manager.heldButton)
        XCTAssertEqual(manager.connectionStatus, .disconnected)
    }

    // MARK: - connect -> disconnect lifecycle invariants

    func testConnectThenDisconnectLifecycleInvariants() {
        XCTAssertEqual(manager.connectionStatus, .disconnected)
        XCTAssertNil(manager.connectedDeviceID)
        XCTAssertNil(manager.connectedDeviceName)
        XCTAssertNil(manager.currentCredentials)

        let initialGeneration = manager.connectionGeneration
        let device = makeDevice(id: "Theater Apple TV")

        manager.connect(to: device, preservingPendingCommands: false, credentials: testCredentials)

        XCTAssertEqual(manager.connectionStatus, .connecting)
        XCTAssertEqual(manager.connectedDeviceID, device.id)
        XCTAssertEqual(manager.connectedDeviceName, device.name)
        XCTAssertEqual(manager.lastConnectedDeviceID, device.id)
        XCTAssertNotNil(manager.currentCredentials)
        XCTAssertEqual(manager.connectionGeneration, initialGeneration &+ 1)

        // Mutate transient session state before disconnecting
        manager.osVersion = "18.4"
        manager.installedApps = [("com.example.app", "Example")]
        manager.keyboardFocused = true
        manager.pressDown(.home)
        manager.touchBegan()
        manager.pressButton(.select)

        let generationBeforeDisconnect = manager.connectionGeneration
        let touchSeqBeforeDisconnect = manager.touchSequenceID

        manager.disconnect()

        XCTAssertEqual(manager.connectionStatus, .disconnected)
        XCTAssertNil(manager.connectedDeviceID)
        XCTAssertNil(manager.connectedDeviceName)
        XCTAssertNil(manager.currentCredentials)
        XCTAssertNil(manager.osVersion)
        XCTAssertTrue(manager.installedApps.isEmpty)
        XCTAssertTrue(manager.profiles.isEmpty)
        XCTAssertFalse(manager.keyboardFocused)
        XCTAssertNil(manager.heldButton)
        XCTAssertFalse(manager.touchIsActive)
        XCTAssertTrue(manager.pendingCompanionCommands.isEmpty)
        XCTAssertNil(manager.pairSetup)
        XCTAssertNil(manager.partialCredentials)
        XCTAssertNil(manager.pendingM2)
        XCTAssertNil(manager.pendingPairVerify)
        XCTAssertEqual(manager.connectionGeneration, generationBeforeDisconnect &+ 1)
        XCTAssertEqual(manager.touchSequenceID, touchSeqBeforeDisconnect &+ 1)
    }

    func testConnectingToDifferentDeviceResetsPreviousSessionState() {
        let deviceA = makeDevice(id: "Living Room")
        let deviceB = makeDevice(id: "Bedroom")

        manager.connect(to: deviceA, preservingPendingCommands: false, credentials: testCredentials)
        manager.pressDown(.playPause)
        manager.touchBegan()
        manager.pressButton(.up)
        let genA = manager.connectionGeneration

        manager.connect(to: deviceB, preservingPendingCommands: false, credentials: testCredentials)

        XCTAssertEqual(manager.connectionStatus, .connecting)
        XCTAssertEqual(manager.connectedDeviceID, deviceB.id)
        XCTAssertEqual(manager.connectedDeviceName, deviceB.name)
        XCTAssertNil(manager.heldButton)
        XCTAssertFalse(manager.touchIsActive)
        XCTAssertTrue(manager.pendingCompanionCommands.isEmpty)
        XCTAssertEqual(manager.connectionGeneration, genA &+ 1)
    }

    func testConnectPreservingPendingCommandsKeepsQueuedCommands() {
        let device = makeDevice()
        manager.connect(to: device, preservingPendingCommands: false, credentials: testCredentials)
        manager.pressButton(.select)
        XCTAssertEqual(manager.pendingCompanionCommands.count, 1)

        manager.connect(to: device, preservingPendingCommands: true, credentials: testCredentials)

        XCTAssertEqual(manager.pendingCompanionCommands.count, 1)
        XCTAssertEqual(manager.connectionStatus, .connecting)
    }

    func testCommandWhenDisconnectedWithoutSavedDeviceDropsQueue() {
        XCTAssertNil(manager.lastConnectedDeviceID)

        manager.pressButton(.select)

        XCTAssertTrue(manager.pendingCompanionCommands.isEmpty)
        XCTAssertEqual(manager.connectionStatus, .disconnected)
    }

    func testConnectToLastConnectedDeviceReturnsFalseWhenEmpty() {
        XCTAssertFalse(manager.connectToLastConnectedDevice())
        XCTAssertEqual(manager.connectionStatus, .disconnected)
    }

    // MARK: - Companion reconnect retry exhaustion

    func testCompanionDisconnectExhaustingRetriesExitsConnectedStateCleanly() {
        let device = makeDevice()
        manager.connect(to: device, preservingPendingCommands: false, credentials: testCredentials)
        manager.connectionStatus = .connected
        let generation = manager.connectionGeneration

        for _ in 0..<AppleTVManager.maxCompanionRetries {
            manager.handleCompanionDisconnect(error: nil, generation: generation)
            XCTAssertEqual(manager.connectionStatus, .connected)
            XCTAssertEqual(manager.connectionGeneration, generation)
        }

        // Next disconnect exhausts retries and must exit `.connected`
        manager.handleCompanionDisconnect(error: nil, generation: generation)

        XCTAssertEqual(manager.connectionStatus, .disconnected)
        XCTAssertNil(manager.connectedDeviceID)
        XCTAssertNil(manager.connectedDeviceName)
        XCTAssertNil(manager.currentCredentials)
        XCTAssertNotEqual(manager.connectionGeneration, generation)
    }

    func testCompanionDisconnectExhaustingRetriesWithErrorTransitionsToError() {
        let device = makeDevice()
        manager.connect(to: device, preservingPendingCommands: false, credentials: testCredentials)
        manager.connectionStatus = .connected
        let generation = manager.connectionGeneration
        let disconnectError = NSError(
            domain: "AppleTVManagerTests",
            code: 54,
            userInfo: [NSLocalizedDescriptionKey: "Connection reset by peer"]
        )

        for _ in 0..<AppleTVManager.maxCompanionRetries {
            manager.handleCompanionDisconnect(error: disconnectError, generation: generation)
        }
        manager.handleCompanionDisconnect(error: disconnectError, generation: generation)

        XCTAssertEqual(manager.connectionStatus, .error("Connection reset by peer"))
        XCTAssertNil(manager.connectedDeviceID)
        XCTAssertNil(manager.connectedDeviceName)
        XCTAssertNil(manager.currentCredentials)
        XCTAssertNotEqual(manager.connectionGeneration, generation)
    }

    func testStaleGenerationCompanionDisconnectIsIgnored() {
        let deviceA = makeDevice(id: "Living Room")
        let deviceB = makeDevice(id: "Office")

        manager.connect(to: deviceA, preservingPendingCommands: false, credentials: testCredentials)
        let staleGeneration = manager.connectionGeneration

        manager.connect(to: deviceB, preservingPendingCommands: false, credentials: testCredentials)
        manager.handleCompanionDisconnect(error: nil, generation: staleGeneration)

        XCTAssertEqual(manager.connectionStatus, .connecting)
        XCTAssertEqual(manager.connectedDeviceID, deviceB.id)
    }

    // MARK: - MRP tunnel reconnect exhaustion & generation guards

    func testMRPTunnelMaxRetriesExhaustedDisconnectsFullSession() {
        let device = makeDevice()
        manager.connect(to: device, preservingPendingCommands: false, credentials: testCredentials)
        manager.connectionStatus = .connected
        manager.pressDown(.select)
        let generation = manager.connectionGeneration

        manager.startMRPViaTunnel()

        for _ in 0..<AppleTVManager.maxMRPRetries {
            manager.mrpManager.onDisconnect?(nil)
            XCTAssertEqual(manager.connectionStatus, .connected)
        }

        // Next disconnect exceeds maxMRPRetries and calls full disconnect()
        manager.mrpManager.onDisconnect?(nil)

        XCTAssertEqual(manager.connectionStatus, .disconnected)
        XCTAssertNil(manager.connectedDeviceID)
        XCTAssertNil(manager.connectedDeviceName)
        XCTAssertNil(manager.currentCredentials)
        XCTAssertNil(manager.heldButton)
        XCTAssertFalse(manager.mrpManager.isConnected)
        XCTAssertNotEqual(manager.connectionGeneration, generation)
    }

    func testMRPTunnelDisconnectAfterGenerationChangeIsIgnored() {
        let deviceA = makeDevice(id: "Living Room")
        let deviceB = makeDevice(id: "Office")

        manager.connect(to: deviceA, preservingPendingCommands: false, credentials: testCredentials)
        manager.connectionStatus = .connected
        manager.startMRPViaTunnel()
        let staleMRPDisconnect = manager.mrpManager.onDisconnect

        manager.connect(to: deviceB, preservingPendingCommands: false, credentials: testCredentials)
        manager.connectionStatus = .connected

        for _ in 0...(AppleTVManager.maxMRPRetries + 1) {
            staleMRPDisconnect?(nil)
        }

        XCTAssertEqual(manager.connectionStatus, .connected)
        XCTAssertEqual(manager.connectedDeviceID, deviceB.id)
    }
}
