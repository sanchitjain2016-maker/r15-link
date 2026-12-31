import Foundation
import UIKit
import AVFoundation
import CoreBluetooth
import Combine
import UserNotifications

// Nordic UART used by Yamaha SCCU.
private let NUS = CBUUID(string: "6E400001-B5A3-F393-E0A9-E50E24DCCA9E")
private let RX  = CBUUID(string: "6E400002-B5A3-F393-E0A9-E50E24DCCA9E") // write (app -> bike)
private let TX  = CBUUID(string: "6E400003-B5A3-F393-E0A9-E50E24DCCA9E") // notify (bike -> app)

struct LogLine: Identifiable {
    let id = UUID()
    let t = Date()
    let kind: String   // tx / rx / ev / er
    let text: String
}

struct Found: Identifiable {
    let id: UUID              // peripheral.identifier
    var name: String
    var rssi: Int
    let peripheral: CBPeripheral
}

final class BikeBLE: NSObject, ObservableObject, CBCentralManagerDelegate, CBPeripheralDelegate {
    // Created at launch, before any screen, so iOS can hand back the link after ending the app.
    static let shared = BikeBLE()
    private enum EncryptionRecovery {
        case none, retryingSubscription, reconnecting
    }

    @Published private(set) var ccuId = BikeCredentials.loadID()
    @Published private(set) var passKey = BikeCredentials.loadKey()
    // A registered phone reconnects without the passkey, exactly as before.
    var needsSetup: Bool {
        !BikeCredentials.validID(normalizedCCU) ||
            (!UserDefaults.standard.bool(forKey: registrationKey) && !BikeCredentials.validKey(passKey))
    }
    func saveCredentials(id: String, key: String) -> String {
        let id = BikeCredentials.clean(id), key = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard BikeCredentials.validID(id) else { return "The bike ID is 14 characters, 0-9 and A-F." }
        guard BikeCredentials.validKey(key) else { return "The passkey is six digits." }
        guard BikeCredentials.save(id: id, key: key) else { return "Could not save. Unlock the iPhone and try again." }
        let otherBike = id != normalizedCCU && !normalizedCCU.isEmpty
        if otherBike {
            stop()
            UserDefaults.standard.removeObject(forKey: savedBikeKey)
        }
        ccuId = id
        passKey = key
        if !connected && !connecting { status = "Bike details saved. Tap Connect." }
        return "Saved on this iPhone."
    }

    var hasSavedBike: Bool { savedBikeID != nil }
    var connecting: Bool { !connected && (bike != nil || central.isScanning) }
    @Published var status: String = "idle"
    @Published var connected = false
    @Published var autoReconnect = (UserDefaults.standard.object(forKey: "r15.auto") as? Bool) ?? true {

        didSet {
            UserDefaults.standard.set(autoReconnect, forKey: "r15.auto")
            if autoReconnect && !oldValue && !connected && central.state == .poweredOn {
                retrySavedLink()
            }
            if !autoReconnect {
                retry?.cancel()
                if waitingForBike {
                    clearLink()
                    status = "automatic reconnect off"
                } else if encryptionRecovery == .reconnecting, bike == nil {
                    deadline?.cancel()
                    encryptionRecovery = .none
                    status = "automatic reconnect off"
                } else if let failure = lastFailure, bike == nil, !central.isScanning {
                    status = failure
                }
            }
        }
    }
    @Published var log: [LogLine] = []
    @Published var found: [Found] = []               // discovered devices (tap to connect)

    @Published var lastOpcode: String = "-"
    @Published var rxCount: Int = 0
    @Published private(set) var telemetry = RideTelemetry()
    @Published private(set) var notificationSharing = false
    @Published private(set) var rideHistory: [RideSummary] = []
    private var telemetryStream = RideTelemetryStream()
    private var activeRide: ActiveRide?
    private var lastPacketLog = Date.distantPast
    private var eventHistory: [String] = UserDefaults.standard.stringArray(forKey: "r15.events") ?? []
    private var routeObserver: NSObjectProtocol?
    private var scanEnd: DispatchWorkItem?
    private var queuedTrack: TFTTrack?
    private var playing = false
    private var lastWasPhone = false
    private var phoneDue = false
    private var nextRefresh = Date.distantPast
    private var lastGuide = GuidanceFrame.stop
    private var guideExpires = Date.distantPast
    private var pendingNotice: MeterDisplay.Notice?
    private var writingNotice = false
    private var noticeCounter: UInt8 = 0
    private var alertUntil = Date.distantPast
    @Published private(set) var alertStatus = "No display test yet"
    @Published var requestAlerts = UserDefaults.standard.bool(forKey: "ride.ancs") {
        didSet { UserDefaults.standard.set(requestAlerts, forKey: "ride.ancs") }
    }
    private var askingANCS = false
    private var fallbackANCS = false
    private var displayWrites = 0
    private var writeStarted: Date?
    private var batteryWasEnabled = false
    private var mediaCounter: UInt8 = 0
    private var writingTrack = false
    @Published private(set) var mediaStatus = "No title sent"
    @Published var syncTFT = (UserDefaults.standard.object(forKey: "r15.tft") as? Bool) ?? true {
        didSet {
            UserDefaults.standard.set(syncTFT, forKey: "r15.tft")
            if !syncTFT { syncTrack(nil); mediaStatus = "Sync off" }
        }
    }
    private let historyKey = "r15link.rideHistory"
    private let openRideKey = "r15link.openRide"
    private var rideSaved = Date.distantPast

    private var central: CBCentralManager!
    private var bike: CBPeripheral?
    private var rxChar: CBCharacteristic?
    private var txChar: CBCharacteristic?
    private var deadline: DispatchWorkItem?
    private var retry: DispatchWorkItem?
    private var attempts = 0
    private var allowAutomaticSelection = false
    private var waitingForAuth = false
    private var registeringPhone = false
    private var authCounter: UInt8 = 0
    private var replyParser = SccuAuthentication.ReplyParser()
    private var pendingWrite = Data()
    private var writeInFlight = false
    private var retryRegistrationAfterWrite = false
    private var waitingForBike = false
    private var recovery = ConnectionRecovery()
    private var authRXStart = 0
    private var encryptionRecovery = EncryptionRecovery.none
    private var pairingWindow = PairingWindow()
    private var linkReadyAt: Date?
    private var linkOpenedAt: Date?
    private var wantsConnection = false
    private var lastFailure: String?
    private let savedBikeKey = "r15link.knownBike"
    private let phoneIDKey = "r15link.sccu.phoneID"
    private var normalizedCCU: String {
        ccuId.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
    }
    private var registrationKey: String { "r15link.sccu.registered." + normalizedCCU }
    private var savedBikeID: UUID? {
        UserDefaults.standard.string(forKey: savedBikeKey).flatMap(UUID.init(uuidString:))
    }
    private var expectedName: String {
        "YCCU_" + normalizedCCU
    }

    @Published private(set) var lastVolumeDrop = "None observed this session"
    @Published private(set) var bikeVolumeSignal = "No volume field observed"
    @Published var mapsTest = false {
        didSet {
            if connected && mapsTest != oldValue {
                add("ev", mapsTest ? "Rider marked Google Maps guidance on" : "Rider cleared Maps marker")
            }
        }
    }
    let journal = SessionJournal()
    private var monitor: Timer?
    private var lastOutput: Float?
    private var lastPulse = Date.distantPast
    private var watch = LinkWatch()
    private var pendingStarted: Date?
    private var stalls = 0
    private var probe: Timer?
    private var systemHeld = false
    private var retired: CBCentralManager?
    private static let restoreKey = "r15link.restoreIndex"
    @Published private(set) var pairingBlocked = false
    private var nearbyTimeout: DispatchWorkItem?
    private var pendingGuide: GuidanceFrame?
    private var writingGuide = false
    private var guideCounter: UInt8 = 0
    @Published private(set) var guideStatus = "Ready"
    @Published private(set) var lastOdo = UserDefaults.standard.object(forKey: "ride.odo") as? Double
    @Published private(set) var lastBattery = UserDefaults.standard.object(forKey: "ride.battery") as? Double
    @Published private(set) var lastSeen = UserDefaults.standard.object(forKey: "ride.seen") as? Date
    @Published private(set) var routeWarning = ""
    private var routeChanges: [Date] = []
    private var lastBurst: [Date] = []
    @Published var isolateBurst = UserDefaults.standard.bool(forKey: "r15.isolateBurst") {
        didSet { UserDefaults.standard.set(isolateBurst, forKey: "r15.isolateBurst") }
    }
    var navigating = false
    private var pausedForBurst = false
    private var volumeObserver: NSKeyValueObservation?

    override init() {
        super.init()
        // Passive observation only. Do not activate an audio session.
        volumeObserver = AVAudioSession.sharedInstance().observe(\.outputVolume, options: [.old, .new]) { [weak self] _, change in
            guard let new = change.newValue else { return }
            DispatchQueue.main.async { self?.readOutput(new, source: "observer") }
        }
        routeObserver = NotificationCenter.default.addObserver(forName: AVAudioSession.routeChangeNotification,
              object: nil, queue: .main) { [weak self] note in
            guard let self = self, self.connected else { return }
            let ports = AVAudioSession.sharedInstance().currentRoute.outputs.map { $0.portType.rawValue }
            let reason = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt ?? 0
            self.add("ev", "Audio route: " + ports.joined(separator: ", ") + " reason=\(reason)")
            self.routeChanges = self.routeChanges.filter { Date().timeIntervalSince($0) < 45 } + [Date()]
            if self.routeChanges.count >= 3 { self.routeWarning = "Audio output changed repeatedly. Check the cable and DAC while parked." }
            self.readOutput(AVAudioSession.sharedInstance().outputVolume, source: "route")
        }
        if !eventHistory.isEmpty && !UserDefaults.standard.bool(forKey: "r15.import96") {
            for item in eventHistory { journal.append("previous", item) }
            journal.finish()
            if journal.failure == nil { UserDefaults.standard.set(true, forKey: "r15.import96") }
        }
        add("ev", "R15 Link \(SessionJournal.version) launched")
        if let data = UserDefaults.standard.data(forKey: historyKey),
           let rides = try? JSONDecoder().decode([RideSummary].self, from: data) {
            rideHistory = rides
        }
        // A ride still open here means iOS ended the app mid-ride. Keep what was recorded.
        if let data = UserDefaults.standard.data(forKey: openRideKey),
           let ride = try? JSONDecoder().decode(RideSummary.self, from: data) {
            storeRide(ride)
            add("ev", "Recovered a ride that was not closed")
        }
        central = makeCentral()
    }

    private func storeRide(_ ride: RideSummary) {
        rideHistory.insert(ride, at: 0)
        rideHistory = Array(rideHistory.prefix(200))
        if let data = try? JSONEncoder().encode(rideHistory) { UserDefaults.standard.set(data, forKey: historyKey) }
        UserDefaults.standard.removeObject(forKey: openRideKey)
    }

    // A short retry timer never fires once iOS suspends the app. Hold it awake until the
    // retry has run and a pending connection is back with iOS.
    private var awake = UIBackgroundTaskIdentifier.invalid
    private var awakeEnd: DispatchWorkItem?
    private func holdAwake() {
        awakeEnd?.cancel()
        if awake == .invalid {
            awake = UIApplication.shared.beginBackgroundTask(withName: "r15.reconnect") { [weak self] in self?.releaseAwake() }
        }
        let end = DispatchWorkItem { [weak self] in self?.releaseAwake() }
        awakeEnd = end
        DispatchQueue.main.asyncAfter(deadline: .now() + 25, execute: end)
    }
    private func releaseAwake() {
        awakeEnd?.cancel()
        guard awake != .invalid else { return }
        let task = awake
        awake = .invalid
        UIApplication.shared.endBackgroundTask(task)
    }

    private func readOutput(_ value: Float, source: String) {
        guard connected, value.isFinite else { return }
        defer { lastOutput = value }
        guard let previous = lastOutput, abs(previous - value) > 0.001 else { return }
        let speed = telemetry.speed.map { "\($0) km/h" } ?? "speed unknown"
        let info = "\(Int((previous * 100).rounded()))% to \(Int((value * 100).rounded()))% at \(speed)"
        if value < previous { lastVolumeDrop = info }
        add("ev", "Output volume \(info), \(source), \(telemetryStream.audioContext()), Maps marked on: \(mapsTest)")
    }

    private func tick() {
        guard connected else { return }
        let session = AVAudioSession.sharedInstance()
        readOutput(session.outputVolume, source: "sample")
        let now = Date()
        if let started = writeStarted, now.timeIntervalSince(started) > 10 {
            fail("TFT write stalled for 10 seconds", retryable: autoReconnect)
            return
        }
        if (now >= guideExpires || (testRunning && (telemetry.speed != 0 || navigating))) && lastGuide != .stop {
            testRunning = false
            add("ev","Expired TFT cue cleared")
            lastGuide = .stop
            pendingGuide = .stop
        }
        if alertUntil != .distantPast && now >= alertUntil {
            alertUntil = .distantPast
            phoneDue = true
        }
        if now >= nextRefresh {
            nextRefresh = now.addingTimeInterval(2)
            phoneDue = true
            pendingGuide = lastGuide
        }
        flushTrack()
        if now.timeIntervalSince(rideSaved) >= 20, let ride = activeRide?.summary(),
           let data = try? JSONEncoder().encode(ride) {
            rideSaved = now
            UserDefaults.standard.set(data, forKey: openRideKey)
        }
        if Date().timeIntervalSince(lastPulse) >= 15 {
            lastPulse = Date()
            let ports = session.currentRoute.outputs.map { $0.portType.rawValue }.joined(separator: ",")
            add("ev", "Snapshot: TFT writes=\(displayWrites), ANCS=\(notificationSharing), packets=\(rxCount), km/h=\(telemetry.speed ?? -1), rpm=\(telemetry.rpm ?? -1), output=\(ports), iOS reading=\(Int(session.outputVolume * 100))%, \(telemetryStream.audioContext())")
        }
        switch watch.check(ProcessInfo.processInfo.systemUptime) {
        case 1: add("er", "No bike data for 10 seconds")
        case 2:
            if autoReconnect && wantsConnection { fail("Bike data stalled for 25 seconds") }
        default: break
        }
    }

    private let clock = ISO8601DateFormatter()
    func add(_ kind: String, _ text: String) {
        journal.append(kind, text)
        DispatchQueue.main.async {
            let line = LogLine(kind: kind, text: text)
            self.log.append(line)
            if self.log.count > 300 { self.log.removeFirst(self.log.count - 300) }
            if kind == "ev" || kind == "er" {
                self.eventHistory.append("\(self.clock.string(from: line.t)) \(kind.uppercased()) \(text)")
                if self.eventHistory.count > 300 { self.eventHistory.removeFirst(self.eventHistory.count - 300) }
                UserDefaults.standard.set(self.eventHistory, forKey: "r15.events")
            }
        }
    }

    func clearLog() {
        log.removeAll()
        eventHistory.removeAll()
        UserDefaults.standard.removeObject(forKey: "r15.events")
    }

    var diagnosticLog: String {
        (eventHistory.map(SessionJournal.redact) + ["Session packets received: \(rxCount)"]).joined(separator: "\n")
    }

    private func requestConnection(_ p: CBPeripheral) {
        askingANCS = requestAlerts && !fallbackANCS && p.identifier == savedBikeID && !p.ancsAuthorized
        // A plain request already waits for ever. iOS auto-reconnect is left out: it never took over
        // after ignition off, and it can hide the reason a paired bike is refused.
        let options: [String: Any] = askingANCS ? [CBConnectPeripheralOptionRequiresANCS: true] : [:]
        add("ev","Bluetooth request · saved=\(p.identifier == savedBikeID), state=\(p.state.rawValue), iPhone holds link=\(systemLink(p.identifier) != nil)")
        central.connect(p, options: options)
        if askingANCS { add("ev", "Requesting iOS notification sharing on saved bike") }
    }

    func retrySavedLink() {
        guard !connected, central.state == .poweredOn, let id = savedBikeID,
              let saved = central.retrievePeripherals(withIdentifiers: [id]).first else { start(); return }
        if let active = bike, active.state == .connected {
            if waitingForBike { discover(active) }
            return
        }
        pausedForBurst = false
        fallbackANCS = false
        wantsConnection = true
        stalls = 0
        attempts = 0
        recovery.reset()
        encryptionRecovery = .none
        retry?.cancel()
        deadline?.cancel()
        clearLink()
        add("ev","Retry requested using existing iOS pairing")
        scheduleSaved(saved, delay: 0.8, userInitiated: true)
    }

    private func scheduleSaved(_ p: CBPeripheral, delay: Double, userInitiated: Bool = false) {
        retry?.cancel()
        holdAwake()
        status = "Retrying saved bike"
        let task = DispatchWorkItem { [weak self] in
            guard let self = self, self.bike == nil, self.wantsConnection,
                  userInitiated || self.autoReconnect, self.central.state == .poweredOn else { return }
            self.waitForBike(p)
            self.checkSavedBike()
        }
        retry = task
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: task)
    }

    func prepareBackgroundScan() {
        guard autoReconnect, waitingForBike, wantsConnection, central.state == .poweredOn,
              nearbyTimeout == nil, !filteredScan else { return }
        scanEnd?.cancel()
        central.stopScan()
        filteredScan = true
        central.scanForPeripherals(withServices: [NUS], options: nil)
        add("ev", "Background scan armed for saved bike service")
    }

    private var filteredScan = false
    func checkSavedBike() {
        guard waitingForBike, wantsConnection, let p = bike, central.state == .poweredOn else { return }
        if p.state == .connected { discover(p); return }
        if central.isScanning && filteredScan && UIApplication.shared.applicationState == .active {
            central.stopScan()
        }
        guard !central.isScanning, nearbyTimeout == nil else { return }
        if let active = systemLink(p.identifier), p.state == .disconnected {
            add("ev","Attaching to existing system connection")
            bike = active
            active.delegate = self
            requestConnection(active)
            observeNearby(active)
            return
        }
        if p.state == .disconnected, let start = pendingStarted, Date().timeIntervalSince(start) > 1 {
            requestConnection(p)
        }
        filteredScan = UIApplication.shared.applicationState == .background
        status = "Looking for the saved bike nearby"
        add("ev", "Checking for fresh bike advertisements while reconnect remains pending")
        central.scanForPeripherals(withServices: filteredScan ? [NUS] : nil, options: nil)
        if filteredScan { return }
        let end = DispatchWorkItem { [weak self] in
            guard let self = self, self.waitingForBike else { return }
            self.central.stopScan()
            if !self.systemHeld {
                // No bike in range. Earlier stalls say nothing about the next ignition.
                self.stalls = 0
                self.pairingBlocked = false
            }
            self.status = "Waiting for bike ignition"
            self.add("ev", "Waiting for ignition with bike service scan and saved connection pending")
            if self.autoReconnect && self.wantsConnection && self.central.state == .poweredOn {
                self.filteredScan = true
                self.central.scanForPeripherals(withServices: [NUS], options: nil)
            }
        }
        scanEnd = end
        DispatchQueue.main.asyncAfter(deadline: .now() + 12, execute: end)
    }

    func start() {
        pausedForBurst = false
        guard central.state == .poweredOn else {
            status = bluetoothStatus(central.state)
            add("er", status)
            return
        }
        if encryptionRecovery == .reconnecting && bike == nil && autoReconnect && wantsConnection {
            add("ev", "Saved bike retry already scheduled")
            return
        }
        if waitingForBike {
            checkSavedBike()
            return
        }
        guard bike == nil, !central.isScanning else { return }
        guard !needsSetup else {
            status = "Add your bike ID and passkey in Settings"
            return
        }
        retry?.cancel()
        wantsConnection = true
        recovery.reset()
        attempts = 0
        lastFailure = nil
        encryptionRecovery = .none
        beginScan(automatic: true)
    }

    private func beginScan(automatic: Bool) {
        allowAutomaticSelection = automatic
        status = "scanning"
        found.removeAll()
        add("ev", "scanning (all devices)…")
        central.scanForPeripherals(withServices: nil,
            options: [CBCentralManagerScanOptionAllowDuplicatesKey: false])
        setDeadline(seconds: 15) { manager in
            manager.central.stopScan()
            let sawBike = manager.found.contains {
                $0.id == manager.savedBikeID || $0.name.uppercased() == manager.expectedName
            }
            if (!sawBike || !automatic), manager.autoReconnect, manager.wantsConnection,
               manager.waitForSavedBike() {
                return
            }
            if let failure = manager.lastFailure {
                manager.status = "connection failed — tap to retry"
                manager.add("er", "last failure: \(failure)")
            } else {
                manager.status = manager.found.isEmpty ? "no Bluetooth devices found" : "bike not found — select it or retry"
                manager.add("er", "\(manager.status) (\(manager.found.count) devices)")
            }
        }
    }

    func stop() {
        add("ev", "Stop requested")
        pairingBlocked = false
        stalls = 0
        encryptionRecovery = .none
        wantsConnection = false
        retry?.cancel()
        deadline?.cancel()
        central.stopScan()
        clearLink()
        status = "stopped"
        journal.finish()
    }

    func connectTo(_ p: CBPeripheral) {
        if p.identifier == savedBikeID, bike?.identifier == p.identifier, !connected {
            retrySavedLink()
            return
        }
        if waitingForBike && p.identifier != bike?.identifier && found.contains(where: { $0.id == p.identifier && $0.name.uppercased() == expectedName }) {
            clearLink()
        }
        guard central.state == .poweredOn, bike == nil else { return }
        wantsConnection = true
        recovery.reset()
        lastFailure = nil
        encryptionRecovery = .none
        attempts = 0
        beginConnection(p)
    }

    private func waitForSavedBike() -> Bool {
        guard let id = savedBikeID,
              let saved = central.retrievePeripherals(withIdentifiers: [id]).first else { return false }
        waitForBike(saved)
        return true
    }

    private func waitForBike(_ p: CBPeripheral) {
        retry?.cancel()
        deadline?.cancel()
        central.stopScan()
        bike = p
        p.delegate = self
        waitingForBike = true
        pendingStarted = Date()
        found.removeAll()
        status = "waiting for bike ignition"
        add("ev", "iOS reconnect pending for the saved bike")
        central.registerForConnectionEvents(options: [.peripheralUUIDs: [p.identifier]])
        startProbe()
        switch p.state {
        case .connected:
            discover(p)
        case .connecting:
            break
        default:
            requestConnection(p)
        }
    }

    private func beginConnection(_ p: CBPeripheral) {
        retry?.cancel()
        central.stopScan()
        attempts += 1
        bike = p
        p.delegate = self
        status = "connecting"
        add("ev", "connecting to \(p.name ?? p.identifier.uuidString) (attempt \(attempts) of 3)")
        if p.state == .connected {
            discover(p)
        } else {
            requestConnection(p)
            setDeadline(seconds: 12) { manager in
                if manager.askingANCS { manager.fallbackANCS = true }
                manager.fail("Bluetooth connection timed out")
            }
        }
    }

    // The bike is here but iOS has not handed over the link. Each stall tries something different.
    private func observeNearby(_ p: CBPeripheral) {
        guard nearbyTimeout == nil, autoReconnect else { return }
        let task = DispatchWorkItem { [weak self, weak p] in
            guard let self = self, let p = p, self.bike === p, self.waitingForBike,
                  self.autoReconnect, self.wantsConnection, self.central.state == .poweredOn else { return }
            if p.state == .connected { self.discover(p); return }
            self.stalls += 1
            self.add("er", "Link stalled \(self.stalls)x. App link=\(p.state.rawValue), iPhone holds link=\(self.systemLink(p.identifier) != nil)")
            if self.askingANCS { self.fallbackANCS = true }
            if self.stalls == 2 {
                self.rebuildCentral()
                return
            }
            self.pairingBlocked = self.stalls >= 3
            self.deadline?.cancel()
            self.clearLink()
            self.attempts = 1
            self.scheduleSaved(p, delay: self.pairingBlocked ? 6 : 1)
            if self.pairingBlocked { self.status = "iPhone pairing is blocking the bike. Follow the steps below" }
        }
        nearbyTimeout = task
        DispatchQueue.main.asyncAfter(deadline: .now() + (stalls == 0 ? 5 : 8), execute: task)
    }

    // The bike can be connected to the iPhone itself, for example for notification sharing, while
    // this app has no link. The standard services find it even if the UART was never looked up.
    private func systemLink(_ id: UUID) -> CBPeripheral? {
        central.retrieveConnectedPeripherals(withServices: [NUS, CBUUID(string: "1800"), CBUUID(string: "1801"),
                                                            CBUUID(string: "180A"), CBUUID(string: "180F")])
            .first { $0.identifier == id }
    }

    // While waiting, notice an iPhone-level link even if the bike no longer advertises.
    private func startProbe() {
        probe?.invalidate()
        systemHeld = false
        let timer = Timer(timeInterval: 2, repeats: true) { [weak self] _ in self?.checkSystemLink() }
        RunLoop.main.add(timer, forMode: .common)
        probe = timer
    }
    private func checkSystemLink() {
        guard waitingForBike, let p = bike, central.state == .poweredOn else { return }
        if p.state == .connected { discover(p); return }
        let held = systemLink(p.identifier) != nil
        if held != systemHeld {
            systemHeld = held
            add("ev", held ? "iPhone is connected to the bike, app link=\(p.state.rawValue)" : "iPhone-level bike link ended")
            if held && p.state == .disconnected { requestConnection(p) }
        }
        if held { observeNearby(p) }
    }

    // A pending connection kept by iOS across launches can wedge its restore identity. Start clean.
    private func rebuildCentral() {
        guard let old = central else { return }
        add("ev", "Restarting the app's Bluetooth session")
        holdAwake()
        retry?.cancel()
        deadline?.cancel()
        clearLink()
        old.stopScan()
        old.delegate = nil
        retired = old
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in self?.retired = nil }
        let next = UserDefaults.standard.integer(forKey: Self.restoreKey) + 1
        UserDefaults.standard.set(next, forKey: Self.restoreKey)
        status = "Restarting Bluetooth link"
        // centralManagerDidUpdateState then queues the saved bike again.
        central = makeCentral()
    }
    private func makeCentral() -> CBCentralManager {
        let n = UserDefaults.standard.integer(forKey: Self.restoreKey)
        return CBCentralManager(delegate: self, queue: nil,
            options: [CBCentralManagerOptionRestoreIdentifierKey: n == 0 ? "r15link.central" : "r15link.central.\(n)"])
    }

    func centralManager(_ c: CBCentralManager, connectionEventDidOccur event: CBConnectionEvent, for p: CBPeripheral) {
        guard p.identifier == savedBikeID else { return }
        add("ev", event == .peerConnected ? "iOS event: bike connected to iPhone" : "iOS event: bike left iPhone")
        guard event == .peerConnected, waitingForBike, let current = bike else { return }
        if current.state == .disconnected { requestConnection(current) }
        observeNearby(current)
    }

    private func discover(_ p: CBPeripheral) {
        probe?.invalidate()
        stalls = 0
        pairingBlocked = false
        nearbyTimeout?.cancel()
        nearbyTimeout = nil
        pendingStarted = nil
        scanEnd?.cancel()
        central.stopScan()
        waitingForBike = false
        pairingWindow = PairingWindow()
        linkOpenedAt = Date()
        if p.name?.uppercased() == expectedName {
            UserDefaults.standard.set(p.identifier.uuidString, forKey: savedBikeKey)
        }
        status = "discovering services"
        add("ev", "Bluetooth connected, discovering the bike service")
        p.discoverServices([NUS])
        setDeadline(seconds: 10) { $0.fail("service discovery timed out", retryable: false) }
    }

    private func setDeadline(seconds: Double, action: @escaping (BikeBLE) -> Void) {
        deadline?.cancel()
        let task = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            action(self)
        }
        deadline = task
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: task)
    }

    private func clearLink(keepPending: Bool = false) {
        probe?.invalidate()
        nearbyTimeout?.cancel()
        nearbyTimeout = nil
        if connected && !batteryWasEnabled { UIDevice.current.isBatteryMonitoringEnabled = false }
        writeStarted = nil
        displayWrites = 0
        lastWasPhone = false
        nextRefresh = .distantPast
        playing = false
        phoneDue = false
        lastGuide = .stop
        guideExpires = .distantPast
        testRunning = false
        pendingNotice = nil
        alertUntil = .distantPast
        writingNotice = false
        alertStatus = "No display test yet"
        monitor?.invalidate()
        monitor = nil
        lastOutput = nil
        lastBurst.removeAll()
        routeChanges.removeAll()
        pendingGuide = nil
        writingGuide = false
        guideStatus = "Waiting for bike"
        pendingStarted = nil
        if connected {
            add("ev", "Session closed. Received \(rxCount) packets. \(telemetryStream.audioContext())")
            journal.finish()
            rxCount = 0
        }
        scanEnd?.cancel()
        if central.isScanning { central.stopScan() }
        queuedTrack = nil
        writingTrack = false
        mediaStatus = "Bike disconnected"
        let current = bike
        if let summary = activeRide?.summary() { storeRide(summary) }
        if connected { postConnectionAlert(connected: false) }
        activeRide = nil
        telemetry = RideTelemetry()
        telemetryStream = RideTelemetryStream()
        mapsTest = false
        bikeVolumeSignal = "No volume field observed"
        notificationSharing = false
        bike = nil
        rxChar = nil
        txChar = nil
        waitingForAuth = false
        waitingForBike = false
        replyParser = SccuAuthentication.ReplyParser()
        pendingWrite.removeAll()
        writeInFlight = false
        retryRegistrationAfterWrite = false
        linkReadyAt = nil
        linkOpenedAt = nil
        connected = false
        if !keepPending, let current = current, current.state != .disconnected {
            central.cancelPeripheralConnection(current)
        }
    }

    private func interruptedSetup(_ reason: String) {
        guard let p = bike else { return }
        let retryOnce = recovery.permitRetry(automatic: autoReconnect, requested: wantsConnection,
                                              powered: central.state == .poweredOn, saved: p.identifier == savedBikeID)
        // Drop stale write acknowledgements and parser state before a new connection.
        fail(reason, retryable: false)
        guard retryOnce else {
            status = reason + " — tap Connect to retry"
            return
        }
        status = "Retrying saved bike once"
        add("ev", status)
        holdAwake()
        let task = DispatchWorkItem { [weak self] in
            guard let self = self, self.bike == nil, self.wantsConnection, self.autoReconnect,
                  self.central.state == .poweredOn, !self.central.isScanning else { return }
            self.waitForBike(p)
            self.checkSavedBike()
        }
        retry = task
        DispatchQueue.main.asyncAfter(deadline: .now() + 2, execute: task)
    }

    private func fail(_ reason: String, retryable: Bool = true) {
        guard bike != nil else { return }
        deadline?.cancel()
        encryptionRecovery = .none
        add("er", reason)
        clearLink()
        lastFailure = reason
        status = reason
        guard retryable, autoReconnect, wantsConnection, central.state == .poweredOn else { return }
        holdAwake()
        if attempts == 1, let id = savedBikeID,
           let saved = central.retrievePeripherals(withIdentifiers: [id]).first {
            scheduleSaved(saved, delay: 1.5)
            attempts = 2
            return
        }
        let delay = attempts >= 3 ? 4 : Double(max(1, attempts) * 2)
        status = attempts >= 3 ? "retry limit reached — checking nearby devices" : "retrying in \(Int(delay))s"
        add("ev", status)
        let task = DispatchWorkItem { [weak self] in
            guard let self = self, self.autoReconnect, self.wantsConnection,
                  self.central.state == .poweredOn, self.bike == nil else { return }
            self.beginScan(automatic: self.attempts < 3)
        }
        retry = task
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: task)
    }

    private func bluetoothStatus(_ state: CBManagerState) -> String {
        switch state {
        case .poweredOn: return "Bluetooth ready"
        case .poweredOff: return "Bluetooth is off"
        case .unauthorized: return "Bluetooth permission denied — allow it in Settings"
        case .unsupported: return "Bluetooth LE unavailable"
        case .resetting: return "Bluetooth is restarting"
        default: return "Bluetooth is starting"
        }
    }

    private func connectionError(_ error: Error?) -> String {
        guard let failure = error as NSError? else { return "" }
        return ": \(failure.localizedDescription) [\(failure.domain) \(failure.code)]"
    }

    private func pairingWasRemoved(_ error: Error?) -> Bool {
        guard let failure = error as NSError? else { return false }
        return failure.domain == CBErrorDomain && failure.code == CBError.Code.peerRemovedPairingInformation.rawValue
    }

    // MARK: frame building
    private func hexToBytes(_ s: String) -> [UInt8] {
        let clean = s.filter { $0.isHexDigit }
        var out = [UInt8](); var i = clean.startIndex
        while i < clean.endIndex {
            let j = clean.index(i, offsetBy: 2, limitedBy: clean.endIndex) ?? clean.endIndex
            if let b = UInt8(clean[i..<j], radix: 16) { out.append(b) }
            i = j
        }
        return out
    }
    func sendAuth() {
        guard linkReadyAt != nil, bike?.state == .connected else { return }
        guard !waitingForAuth, !connected, !retryRegistrationAfterWrite else { return }
        beginAuthentication(register: !UserDefaults.standard.bool(forKey: registrationKey))
    }

    private func beginAuthentication(register: Bool) {
        let defaults = UserDefaults.standard
        let phoneID = defaults.string(forKey: phoneIDKey)
            ?? UUID().uuidString.replacingOccurrences(of: "-", with: "").uppercased()
        defaults.set(phoneID, forKey: phoneIDKey)
        if passKey.isEmpty { passKey = BikeCredentials.loadKey() }
        if register && !BikeCredentials.validKey(passKey) {
            fail("Bike asked for registration. Add your passkey in Settings", retryable: false)
            return
        }
        // Resuming sends zeros in place of the passkey, so any valid placeholder gives the same frame.
        let key = BikeCredentials.validKey(passKey) ? passKey : "000000"
        guard let frame = SccuAuthentication.request(ccuId: normalizedCCU, passKey: key,
                                                     phoneID: phoneID, register: register,
                                                     counter: authCounter) else {
            fail("check bike ID and six-digit passkey", retryable: false)
            return
        }
        guard let p = bike, let c = rxChar, linkReadyAt != nil, p.state == .connected,
              pendingWrite.isEmpty, !writeInFlight else {
            add("er", "bike Bluetooth write is not ready")
            return
        }
        authCounter &+= 1
        registeringPhone = register
        waitingForAuth = true
        replyParser = SccuAuthentication.ReplyParser()
        status = register ? "registering phone with Yamaha SCCU" : "resuming Yamaha SCCU session"
        add("ev", status)
        pendingWrite = frame
        authRXStart = rxCount
        setDeadline(seconds: 15) { manager in
            guard manager.waitingForAuth else { return }
            manager.add("ev", "Bike notifications during authentication: \(manager.rxCount - manager.authRXStart)")
            let reason = manager.pendingWrite.isEmpty && !manager.writeInFlight
                ? "no Yamaha SCCU authentication reply"
                : "Yamaha SCCU Bluetooth write timed out"
            manager.interruptedSetup(reason)
        }
        sendNextChunk(to: p, on: c)
    }

    private func finishAuthentication(accepted: Bool, reason: String) {
        deadline?.cancel()
        waitingForAuth = false
        pendingWrite.removeAll()
        connected = accepted
        status = reason
        add(accepted ? "ev" : "er", reason)
        if accepted {
            recovery.reset()
            attempts = 0
            UserDefaults.standard.set(true, forKey: registrationKey)
            activeRide = ActiveRide()
            stalls = 0
            routeWarning = ""
            lastVolumeDrop = "None observed this session"
            batteryWasEnabled = UIDevice.current.isBatteryMonitoringEnabled
            UIDevice.current.isBatteryMonitoringEnabled = true
            add("ev", "Starting phone, playback and navigation status. ANCS authorized: \(notificationSharing)")
            lastPulse = .distantPast
            watch.received(ProcessInfo.processInfo.systemUptime)
            monitor?.invalidate()
            let pulse = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in self?.tick() }
            // Common modes keep the meter updated while a list is being scrolled.
            RunLoop.main.add(pulse, forMode: .common)
            monitor = pulse
            rideSaved = Date()
            lastSeen = Date()
            UserDefaults.standard.set(lastSeen, forKey: "ride.seen")
            tick()
            postConnectionAlert(connected: true)
        }
    }

    private func postConnectionAlert(connected: Bool) {
        guard UserDefaults.standard.bool(forKey: "r15link.connectionAlerts") else { return }
        let content = UNMutableNotificationContent()
        content.title = connected ? "Bike connected" : "Bike disconnected"
        content.body = connected ? "Yamaha Bluetooth authentication succeeded." : "R15 Link lost the Bluetooth session."
        UNUserNotificationCenter.current().add(
            UNNotificationRequest(identifier: "r15link.connection", content: content, trigger: nil)
        ) { _ in }
    }

    func syncTrack(_ track: TFTTrack?, playing: Bool = false) {
        guard connected else { return }
        queuedTrack = syncTFT ? track : nil
        self.playing = playing && queuedTrack != nil
        phoneDue = true
        pendingGuide = lastGuide
        flushTrack()
    }

    private var testRunning = false
    func testGuidance() {
        guard connected, !navigating, telemetry.speed == 0 else { return }
        sendGuide(GuidanceFrame(instruction: "TEST ONLY", metres: 0, remaining: 0, minutes: 0))
        testRunning = true
        guideExpires = Date().addingTimeInterval(6)
        add("ev","Stationary TFT guidance test requested")
    }

    func sendGuide(_ guide: GuidanceFrame) {
        guard connected else { guideStatus = "Waiting for bike"; return }
        testRunning = false
        if guide != lastGuide && (guide.instruction != lastGuide.instruction) {
            add("ev",guide == .stop ? "TFT guidance cleared" : "TFT guidance queued · icon \(guide.icon)")
        }
        lastGuide = guide
        guideExpires = Date().addingTimeInterval(12)
        pendingGuide = guide
        flushTrack()
    }

    func sendNotice(_ notice: MeterDisplay.Notice) {
        guard connected, !writingNotice, pendingNotice == nil else { return }
        if notice == .arrival && !requestAlerts { return }
        if notice == .test && telemetry.speed != 0 { return }
        pendingNotice = notice
        alertStatus = "Queued for TFT"
        flushTrack()
    }

    // Serialize whole messages, including when the negotiated MTU splits a frame.
    private func flushTrack() {
        guard connected, let p = bike, p.identifier == savedBikeID,
              p.state == .connected, let c = rxChar, !waitingForAuth,
              !writeInFlight, pendingWrite.isEmpty, writeStarted == nil else { return }
        if let notice = pendingNotice {
            pendingNotice = nil
            noticeCounter &+= 1
            pendingWrite = MeterDisplay.notice(notice, counter: noticeCounter)
            writingNotice = true
        } else if phoneDue && (!lastWasPhone || pendingGuide == nil) {
            lastWasPhone = true
            phoneDue = false
            let headset = AVAudioSession.sharedInstance().currentRoute.outputs.contains {
                [.headphones, .bluetoothA2DP, .bluetoothHFP, .bluetoothLE].contains($0.portType)
            }
            let level = Int((UIDevice.current.batteryLevel * 100).rounded())
            pendingWrite = MeterDisplay.phone(counter: mediaCounter, date: Date(), battery: level,
                headset: headset, track: queuedTrack, alert: alertUntil > Date())
            mediaCounter &+= 1
            writingTrack = true
        } else if let guide = pendingGuide {
            lastWasPhone = false
            pendingGuide = nil
            pendingWrite = guide.data(guideCounter, playing: playing)
            guideCounter &+= 1
            writingGuide = true
        } else { return }
        writeStarted = Date()
        sendNextChunk(to: p, on: c)
    }

    func sendRaw(_ s: String) {
        guard let p = bike, let c = rxChar, connected, !waitingForAuth, telemetry.speed == 0,
              pendingWrite.isEmpty, !writeInFlight else { return }
        pendingWrite = Data(hexToBytes(s))
        sendNextChunk(to: p, on: c)
    }

    private func sendNextChunk(to p: CBPeripheral, on c: CBCharacteristic) {
        let type: CBCharacteristicWriteType =
            c.properties.contains(.write) ? .withResponse : .withoutResponse
        let mtu = max(1, min(p.maximumWriteValueLength(for: type),
                             p.maximumWriteValueLength(for: .withoutResponse)))
        while !pendingWrite.isEmpty, !writeInFlight,
              type == .withResponse || p.canSendWriteWithoutResponse {
            let count = min(mtu, pendingWrite.count)
            let chunk = Data(pendingWrite.prefix(count))
            pendingWrite.removeFirst(count)
            writeInFlight = type == .withResponse
            p.writeValue(chunk, for: c, type: type)
            if writeStarted == nil { add("tx", "Yamaha UART write (\(count) bytes)") }
        }
        if !writeInFlight, pendingWrite.isEmpty, connected {
            if writeStarted != nil {
                displayWrites += 1
                writeStarted = nil
                if displayWrites <= 2 { add("ev", writingTrack ? "Phone status write completed" : "Guidance and playback write completed") }
            }
            if writingNotice {
                writingNotice = false
                alertStatus = "Alert written · display unconfirmed"
                alertUntil = Date().addingTimeInterval(4)
                phoneDue = true
                add("ev","R15 notification write completed")
            }
            if writingGuide {
                writingGuide = false
                let state = lastGuide == .stop ? "Waiting for route" : testRunning ? "Test written · check TFT" : "Turn written · display unconfirmed"
                if guideStatus != state { add("ev",state) }
                if guideStatus != state { guideStatus = state }
            }
            if writingTrack {
                writingTrack = false
                let state = !syncTFT ? "Sync off" : queuedTrack == nil ? "Waiting for track" : "Title written · display unconfirmed"
                if mediaStatus != state { mediaStatus = state }
            }
            flushTrack()
        }
    }

    func peripheralIsReady(toSendWriteWithoutResponse p: CBPeripheral) {
        guard bike === p, let c = rxChar else { return }
        sendNextChunk(to: p, on: c)
    }

    // MARK: CBCentralManagerDelegate
    func centralManager(_ c: CBCentralManager, willRestoreState dict: [String : Any]) {
        if let ps = dict[CBCentralManagerRestoredStatePeripheralsKey] as? [CBPeripheral],
           let p = ps.first(where: { $0.identifier == savedBikeID }) {
            bike = p; p.delegate = self
            wantsConnection = true
            add("ev", "restored known bike")
        }
    }
    func centralManagerDidUpdateState(_ c: CBCentralManager) {
        status = bluetoothStatus(c.state)
        add(c.state == .poweredOn ? "ev" : "er", status)
        if c.state == .poweredOn {
            if let restored = bike, autoReconnect && !pausedForBurst {
                waitForBike(restored)
                checkSavedBike()
            } else if bike != nil {
                wantsConnection = false
                clearLink()
            } else if autoReconnect && !pausedForBurst {
                wantsConnection = true
                if !waitForSavedBike() { start() } else { checkSavedBike() }
            }
        } else if c.state != .unknown {
            retry?.cancel()
            deadline?.cancel()
            encryptionRecovery = .none
            clearLink()
        }
    }
    func centralManager(_ c: CBCentralManager, didDiscover p: CBPeripheral,
                        advertisementData: [String : Any], rssi: NSNumber) {
        let advName = advertisementData[CBAdvertisementDataLocalNameKey] as? String
        let name = advName ?? p.name ?? ""
        if c.isScanning, waitingForBike, let saved = bike {
            guard p.identifier == saved.identifier || name.uppercased() == expectedName else { return }
            guard (advertisementData[CBAdvertisementDataIsConnectable] as? NSNumber)?.boolValue != false else { return }
            scanEnd?.cancel()
            c.stopScan()
            if p.identifier == saved.identifier {
                if saved !== p {
                    bike = p
                    p.delegate = self
                }
                add("ev", "Saved bike advertising nearby")
                if p.state == .connected { discover(p) }
                else if p.state == .disconnected { requestConnection(p) }
                else { status = "Bike nearby — iOS connecting" }
                if waitingForBike { observeNearby(p) }
            } else {
                add("ev", "Bike name found with a changed Bluetooth identifier. Select it to confirm.")
                found = [Found(id: p.identifier, name: name, rssi: rssi.intValue, peripheral: p)]
                status = "Select your bike below to reconnect"
            }
            return
        }
        guard c.isScanning, bike == nil else { return }
        // update the discovered list (dedup by identifier)
        if let idx = found.firstIndex(where: { $0.id == p.identifier }) {
            found[idx].rssi = rssi.intValue
            if !name.isEmpty { found[idx].name = name }
        } else {
            found.append(Found(id: p.identifier,
                               name: name.isEmpty ? "(unnamed)" : name,
                               rssi: rssi.intValue, peripheral: p))
            if name.uppercased() == expectedName || p.identifier == savedBikeID {
                add("ev", "found bike: \(name.isEmpty ? "(unnamed)" : name) — RSSI \(rssi)")
            }
        }
        let isConnectable = (advertisementData[CBAdvertisementDataIsConnectable] as? NSNumber)?.boolValue ?? true
        if allowAutomaticSelection, isConnectable,
           name.uppercased() == expectedName || p.identifier == savedBikeID {
            if name.uppercased() == expectedName {
                UserDefaults.standard.set(p.identifier.uuidString, forKey: savedBikeKey)
            }
            beginConnection(p)
        }
    }
    func centralManager(_ c: CBCentralManager, didConnect p: CBPeripheral) {
        guard bike === p, waitingForBike || status == "connecting" else { return }
        discover(p)
    }

    func centralManager(_ c: CBCentralManager, didUpdateANCSAuthorizationFor p: CBPeripheral) {
        guard bike === p else { return }
        notificationSharing = p.ancsAuthorized
        add("ev","Notification sharing changed: \(notificationSharing)")
    }
    func centralManager(_ c: CBCentralManager, didDisconnectPeripheral p: CBPeripheral,
                        timestamp: CFAbsoluteTime, isReconnecting: Bool, error: Error?) {
        guard bike === p else { return }
        if isReconnecting, autoReconnect, wantsConnection, !pairingWasRemoved(error),
           p.identifier == savedBikeID, c.state == .poweredOn {
            deadline?.cancel()
            retry?.cancel()
            add("ev", "iOS retained auto-reconnect after disconnect" + connectionError(error))
            clearLink(keepPending: true)
            bike = p
            p.delegate = self
            waitingForBike = true
            found.removeAll()
            status = "Waiting for bike ignition"
            pendingStarted = Date()
            checkSavedBike()
            attempts = 0
            encryptionRecovery = .none
            return
        }
        if isReconnecting { c.cancelPeripheralConnection(p) }
        centralManager(c, didDisconnectPeripheral: p, error: error)
    }

    func centralManager(_ c: CBCentralManager, didDisconnectPeripheral p: CBPeripheral, error: Error?) {
        guard bike === p else { return }
        if askingANCS && linkOpenedAt == nil { fallbackANCS = true }
        if pairingWasRemoved(error) {
            fail("bike removed the saved Bluetooth pairing" + connectionError(error), retryable: false)
            return
        }
        if waitingForBike, error == nil, let start = pendingStarted, Date().timeIntervalSince(start) < 1.5 {
            add("ev", "Coalescing immediate disconnect while reconnect is pending")
            setDeadline(seconds: 1.6) { manager in
                guard manager.waitingForBike, manager.bike === p, manager.wantsConnection else { return }
                if p.state == .disconnected && manager.central.isScanning { manager.requestConnection(p) }
                manager.checkSavedBike()
            }
            return
        }
        let duration = linkOpenedAt.map { Int(Date().timeIntervalSince($0) * 1000) }
        let reason = "Bluetooth disconnected" + (duration.map { " after \($0) ms" } ?? "") + connectionError(error)
        let transportWasReady = linkReadyAt != nil
        if transportWasReady,
           autoReconnect, wantsConnection, central.state == .poweredOn, p.identifier == savedBikeID {
            add("er", reason)
            clearLink()
            attempts = 0
            lastFailure = nil
            retry?.cancel()
            status = "Waiting for bike"
            // A delayed timer may never run once iOS suspends us after ignition off.
            waitForBike(p)
            checkSavedBike()
            return
        }
        if attempts == 0 { attempts = 1 }
        fail(reason)
    }
    func centralManager(_ c: CBCentralManager, didFailToConnect p: CBPeripheral, error: Error?) {
        guard bike === p else { return }
        if askingANCS && linkOpenedAt == nil { fallbackANCS = true }
        if pairingWasRemoved(error) {
            fail("bike removed the saved Bluetooth pairing" + connectionError(error), retryable: false)
            return
        }
        if attempts == 0 { attempts = 1 }
        fail("Bluetooth connection failed" + connectionError(error))
    }

    // MARK: CBPeripheralDelegate
    func peripheral(_ p: CBPeripheral, didDiscoverServices error: Error?) {
        guard bike === p else { return }
        if let e = error { fail("service discovery: \(e.localizedDescription)", retryable: false); return }
        guard let svc = p.services?.first(where: { $0.uuid == NUS }) else {
            if let all = p.services { add("ev", "services: " + all.map{$0.uuid.uuidString}.joined(separator: ", ")) }
            fail("bike Bluetooth service missing", retryable: false)
            return
        }
        status = "discovering bike characteristics"
        add("ev", status)
        p.discoverCharacteristics([RX, TX], for: svc)
        setDeadline(seconds: 10) { $0.fail("characteristic discovery timed out", retryable: false) }
    }
    func peripheral(_ p: CBPeripheral, didDiscoverCharacteristicsFor svc: CBService, error: Error?) {
        guard bike === p, svc.uuid == NUS else { return }
        if let error = error {
            fail("characteristic discovery: \(error.localizedDescription)", retryable: false)
            return
        }
        guard let write = svc.characteristics?.first(where: { $0.uuid == RX }),
              write.properties.contains(.write) || write.properties.contains(.writeWithoutResponse),
              let notify = svc.characteristics?.first(where: { $0.uuid == TX }),
              notify.properties.contains(.notify) || notify.properties.contains(.indicate) else {
            fail("bike write or notification characteristic missing", retryable: false)
            return
        }
        rxChar = write
        txChar = notify
        status = "enabling bike notifications"
        add("ev", status)
        subscribe(p, to: notify)
    }

    private func subscribe(_ p: CBPeripheral, to notify: CBCharacteristic) {
        if notify.isNotifying {
            notificationsReady(p)
            return
        }
        status = "Waiting for Bluetooth pairing — tap Pair if prompted"
        p.setNotifyValue(true, for: notify)
        setDeadline(seconds: 45) { $0.interruptedSetup("Bluetooth pairing or notification setup timed out") }
    }

    private func recoverEncryption(_ p: CBPeripheral, on ch: CBCharacteristic, error: Error) -> Bool {
        let failure = error as NSError
        guard failure.domain == CBATTErrorDomain,
              failure.code == CBATTError.Code.insufficientEncryption.rawValue ||
              failure.code == CBATTError.Code.insufficientAuthentication.rawValue else { return false }
        add("er", "bike rejected the protected notification subscription" + connectionError(error))
        let authentication = failure.code == CBATTError.Code.insufficientAuthentication.rawValue
        if encryptionRecovery != .reconnecting,
           let delay = pairingWindow.nextDelay(now: ProcessInfo.processInfo.systemUptime) {
            encryptionRecovery = .retryingSubscription
            status = "Bluetooth pairing pending — tap Pair if prompted"
            add("ev", "Keeping Bluetooth connected. Checking protected notifications again in \(Int(delay.rounded()))s")
            setDeadline(seconds: delay) { manager in
                guard manager.bike === p, manager.txChar === ch, manager.linkReadyAt == nil,
                      manager.wantsConnection, p.state == .connected else { return }
                manager.subscribe(p, to: ch)
            }
        } else if encryptionRecovery != .reconnecting && autoReconnect && wantsConnection && p.identifier == savedBikeID {
            encryptionRecovery = .reconnecting
            clearLink()
            status = "reconnecting once with the saved pairing"
            add("ev", status)
            holdAwake()
            setDeadline(seconds: 2) { manager in
                guard manager.central.state == .poweredOn, manager.wantsConnection,
                      manager.autoReconnect, manager.bike == nil else { return }
                manager.waitForBike(p)
                manager.checkSavedBike()
            }
        } else {
            let reason = authentication ? "Bluetooth pairing rejected (5)" : "Bluetooth encryption required (15)"
            fail(reason + " — check the saved YCCU pairing", retryable: false)
            encryptionRecovery = .none
        }
        return true
    }

    func peripheral(_ p: CBPeripheral, didUpdateNotificationStateFor ch: CBCharacteristic, error: Error?) {
        guard bike === p, txChar === ch else { return }
        guard error == nil, ch.isNotifying else {
            if linkReadyAt == nil, let error = error, recoverEncryption(p, on: ch, error: error) { return }
            fail("bike notification subscription failed" + connectionError(error), retryable: false)
            return
        }
        notificationsReady(p)
    }

    private func notificationsReady(_ p: CBPeripheral) {
        guard bike === p, linkReadyAt == nil else { return }
        deadline?.cancel()
        encryptionRecovery = .none
        linkReadyAt = Date()
        notificationSharing = p.ancsAuthorized
        askingANCS = false
        UserDefaults.standard.set(p.identifier.uuidString, forKey: savedBikeKey)
        status = "Bluetooth ready — authenticating"
        add("ev", "bike notifications enabled")
        sendAuth()
    }
    func peripheral(_ p: CBPeripheral, didUpdateValueFor ch: CBCharacteristic, error: Error?) {
        guard bike === p, txChar === ch else { return }
        if let error = error { add("er", "bike notification: \(error.localizedDescription)"); return }
        guard let d = ch.value, !d.isEmpty else { return }
        rxCount += 1
        if d.count >= 2 { lastOpcode = String(format: "0x%02X%02X", d[0], d[1]) }
        if Date().timeIntervalSince(lastPacketLog) >= 30 || waitingForAuth {
            lastPacketLog = Date()
            add("rx", "Bike data received · \(rxCount) packets")
        }
        if waitingForAuth, let accepted = replyParser.accept(d) {
            let retryRegistration = !accepted && !registeringPhone
            finishAuthentication(accepted: accepted,
                                 reason: accepted ? "Yamaha SCCU authenticated" : "Yamaha SCCU rejected authentication")
            if !accepted && !retryRegistration {
                fail("Yamaha rejected registration — check bike ID and passkey", retryable: false)
                return
            }
            if retryRegistration {
                UserDefaults.standard.removeObject(forKey: registrationKey)
                if writeInFlight {
                    retryRegistrationAfterWrite = true
                    setDeadline(seconds: 10) { $0.interruptedSetup("Bluetooth write acknowledgement timed out") }
                }
                else { beginAuthentication(register: true) }
            }
        }
        if connected {
            var sample = telemetry
            watch.received(ProcessInfo.processInfo.systemUptime)
            let priorEdges = telemetryStream.volumeDownEdges
            let priorRecords = telemetryStream.volumeRecords
            let sampledSpeed = telemetryStream.ingest(d, into: &sample)
            if priorRecords == 0 && telemetryStream.volumeRecords > 0 {
                bikeVolumeSignal = "Volume field seen, no down signal"
                add("ev", "Bike volume field 011D observed")
            }
            if telemetryStream.volumeDownEdges > priorEdges {
                let speed = sample.speed.map { "\($0) km/h" } ?? "speed unavailable"
                let now = Date()
                lastBurst = lastBurst.filter { now.timeIntervalSince($0) <= 2 }
                for _ in priorEdges..<telemetryStream.volumeDownEdges { lastBurst.append(now) }
                bikeVolumeSignal = lastBurst.count >= 3 ? "\(lastBurst.count) down signals in 2s at \(speed)" : "Down signal at \(speed), ignored"
                readOutput(AVAudioSession.sharedInstance().outputVolume, source: "bike signal")
                add("ev", "Bike 011D down signal ignored at \(speed), \(telemetryStream.audioContext()), Maps marked on: \(mapsTest)")
            }
            if telemetryStream.volumeDownEdges > priorEdges && lastBurst.count >= 3 && isolateBurst && !navigating {
                pausedForBurst = true
                add("ev", "Optional isolation: pausing app link after repeated volume-down signals")
                stop()
                status = "Bike link paused after repeated volume signals. Tap Connect bike to resume."
                return
            }
            if sampledSpeed, let before = telemetry.speed, let after = sample.speed,
               before <= 100, after > 100 {
                add("ev", "Speed \(before) to \(after) km/h, \(telemetryStream.audioContext()), Maps marked on: \(mapsTest)")
            }
            if sample != telemetry {
                telemetry = sample
                if let km = sample.odometer, km > 0, km != lastOdo {
                    lastOdo = km
                    UserDefaults.standard.set(km, forKey: "ride.odo")
                }
                if let volts = sample.battery, volts > 0, volts != lastBattery {
                    lastBattery = volts
                    UserDefaults.standard.set(volts, forKey: "ride.battery")
                }
            }
            activeRide?.update(sample, sampledSpeed: sampledSpeed)
        }
    }
    func peripheral(_ p: CBPeripheral, didWriteValueFor ch: CBCharacteristic, error: Error?) {
        guard bike === p, rxChar === ch, writeInFlight else { return }
        writeInFlight = false
        let retryRegistration = retryRegistrationAfterWrite
        retryRegistrationAfterWrite = false
        if let error = error {
            pendingWrite.removeAll()
            writeStarted = nil
            if writingNotice { writingNotice = false; alertStatus = "Alert transfer failed" }
            if writingGuide { writingGuide = false; guideStatus = "Display transfer failed" }
            if writingTrack { writingTrack = false; mediaStatus = "Transfer failed — retry" }
            let reason = "Yamaha UART write failed" + connectionError(error)
            if waitingForAuth || retryRegistration { interruptedSetup(reason) }
            else { add("er", reason); flushTrack() }
            return
        }
        if retryRegistration {
            beginAuthentication(register: true)
            return
        }
        if waitingForAuth, pendingWrite.isEmpty {
            add("ev", "iOS acknowledged all authentication writes")
        }
        sendNextChunk(to: p, on: ch)
    }
}
