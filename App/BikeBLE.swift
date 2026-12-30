import Foundation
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
    private enum EncryptionRecovery {
        case none, retryingSubscription, reconnecting
    }

    @Published var ccuId: String = "0008040003FC92"
    @Published var passKey: String = "447848"

    @Published var status: String = "idle"
    @Published var connected = false
    @Published var autoReconnect = true {
        didSet {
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
    private var mediaCounter: UInt8 = 0
    private var writingTrack = false
    @Published private(set) var mediaStatus = "No title sent"
    @Published var syncTFT = UserDefaults.standard.bool(forKey: "r15.tft") {
        didSet {
            UserDefaults.standard.set(syncTFT, forKey: "r15.tft")
            if !syncTFT { queuedTrack = nil; mediaStatus = "Sync off" }
        }
    }
    private let historyKey = "r15link.rideHistory"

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
    private var volumeObserver: NSKeyValueObservation?

    override init() {
        super.init()
        // Passive observation only. Do not activate an audio session.
        volumeObserver = AVAudioSession.sharedInstance().observe(\.outputVolume, options: [.old, .new]) { [weak self] _, change in
            guard let old = change.oldValue, let new = change.newValue, new < old else { return }
            DispatchQueue.main.async {
                guard let self = self, self.connected else { return }
                let speed = self.telemetry.speed.map { "\($0) km/h" } ?? "speed unavailable"
                let route = AVAudioSession.sharedInstance().currentRoute.outputs.map { $0.portType.rawValue }.joined(separator: ", ")
                let detail = "\(Int((old * 100).rounded()))% to \(Int((new * 100).rounded()))% at \(speed)"
                self.lastVolumeDrop = detail
                self.add("ev", "Output volume decreased: \(detail), output: \(route), \(self.telemetryStream.audioContext()), Maps marked on: \(self.mapsTest)")
            }
        }
        routeObserver = NotificationCenter.default.addObserver(forName: AVAudioSession.routeChangeNotification,
              object: nil, queue: .main) { [weak self] _ in
            guard let self = self, self.connected else { return }
            let ports = AVAudioSession.sharedInstance().currentRoute.outputs.map { $0.portType.rawValue }
            self.add("ev", "Audio route: " + ports.joined(separator: ", "))
        }
        add("ev", "R15 Link 0.9.5 launched")
        if let data = UserDefaults.standard.data(forKey: historyKey),
           let rides = try? JSONDecoder().decode([RideSummary].self, from: data) {
            rideHistory = rides
        }
        central = CBCentralManager(delegate: self, queue: nil,
            options: [CBCentralManagerOptionRestoreIdentifierKey: "r15link.central"])
    }

    private let clock = ISO8601DateFormatter()
    func add(_ kind: String, _ text: String) {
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
        (eventHistory + ["Session packets received: \(rxCount)"]).joined(separator: "\n")
    }

    private func requestConnection(_ p: CBPeripheral) {
        if #available(iOS 17.0, *), autoReconnect, wantsConnection {
            central.connect(p, options: [CBConnectPeripheralOptionEnableAutoReconnect: true])
        } else {
            central.connect(p, options: nil)
        }
    }

    func checkSavedBike() {
        guard waitingForBike, wantsConnection, let p = bike, central.state == .poweredOn else { return }
        if p.state == .connected { discover(p); return }
        if p.state == .disconnected { requestConnection(p) }
        guard !central.isScanning else { return }
        status = "Looking for the saved bike nearby"
        add("ev", "Checking for fresh bike advertisements while reconnect remains pending")
        central.scanForPeripherals(withServices: nil, options: nil)
        let end = DispatchWorkItem { [weak self] in
            guard let self = self, self.waitingForBike else { return }
            self.central.stopScan()
            self.status = "Waiting for bike ignition"
            self.add("ev", "Nearby check ended. Saved connection still pending")
        }
        scanEnd = end
        DispatchQueue.main.asyncAfter(deadline: .now() + 12, execute: end)
    }

    func start() {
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
        encryptionRecovery = .none
        wantsConnection = false
        retry?.cancel()
        deadline?.cancel()
        central.stopScan()
        clearLink()
        status = "stopped"
    }

    func connectTo(_ p: CBPeripheral) {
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
        found.removeAll()
        status = "waiting for bike ignition"
        add("ev", "iOS reconnect pending for the saved bike")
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
            setDeadline(seconds: 12) { $0.fail("Bluetooth connection timed out") }
        }
    }

    private func discover(_ p: CBPeripheral) {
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
        scanEnd?.cancel()
        if central.isScanning { central.stopScan() }
        queuedTrack = nil
        writingTrack = false
        mediaStatus = "Bike disconnected"
        let current = bike
        if let summary = activeRide?.summary() {
            rideHistory.insert(summary, at: 0)
            rideHistory = Array(rideHistory.prefix(200))
            UserDefaults.standard.set(try? JSONEncoder().encode(rideHistory), forKey: historyKey)
        }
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
        let task = DispatchWorkItem { [weak self] in
            guard let self = self, self.bike == nil, self.wantsConnection, self.autoReconnect,
                  self.central.state == .poweredOn, !self.central.isScanning else { return }
            self.waitForBike(p)
        }
        retry = task
        DispatchQueue.main.asyncAfter(deadline: .now() + 2, execute: task)
    }

    private func fail(_ reason: String, retryable: Bool = true) {
        guard bike != nil else { return }
        deadline?.cancel()
        encryptionRecovery = .none
        clearLink()
        lastFailure = reason
        status = reason
        add("er", reason)
        guard retryable, autoReconnect, wantsConnection, central.state == .poweredOn else { return }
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
        guard !waitingForAuth, !connected, !retryRegistrationAfterWrite else { return }
        beginAuthentication(register: !UserDefaults.standard.bool(forKey: registrationKey))
    }

    private func beginAuthentication(register: Bool) {
        let defaults = UserDefaults.standard
        let phoneID = defaults.string(forKey: phoneIDKey)
            ?? UUID().uuidString.replacingOccurrences(of: "-", with: "").uppercased()
        defaults.set(phoneID, forKey: phoneIDKey)
        let key = passKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let frame = SccuAuthentication.request(ccuId: normalizedCCU, passKey: key,
                                                     phoneID: phoneID, register: register,
                                                     counter: authCounter) else {
            status = "check bike ID and six-digit passkey"
            add("er", status)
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

    func syncTrack(_ track: TFTTrack?) {
        queuedTrack = syncTFT && connected ? track : nil
        flushTrack()
    }

    private func flushTrack() {
        guard syncTFT, connected, let track = queuedTrack, let p = bike,
              p.identifier == savedBikeID, p.state == .connected, let c = rxChar,
              !waitingForAuth, !writeInFlight, pendingWrite.isEmpty else { return }
        queuedTrack = nil
        pendingWrite = track.frame(counter: mediaCounter)
        mediaCounter &+= 1
        writingTrack = true
        mediaStatus = "Sending track…"
        sendNextChunk(to: p, on: c)
    }

    func sendRaw(_ s: String) {
        guard let p = bike, let c = rxChar, connected, !waitingForAuth,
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
            add("tx", "Yamaha UART write (\(count) bytes)")
        }
        if !writeInFlight, pendingWrite.isEmpty, connected {
            if writingTrack {
                writingTrack = false
                mediaStatus = "Sent via Bluetooth · check TFT"
                add("ev", "TFT track fields sent. Display unconfirmed")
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
            if let restored = bike {
                waitForBike(restored)
            } else if autoReconnect {
                wantsConnection = true
                if !waitForSavedBike() { start() }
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
                add("ev", "Saved bike advertising nearby")
                if p.state == .connected { discover(p) }
                else if p.state == .disconnected { requestConnection(p) }
                else { status = "Bike nearby — iOS connecting" }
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
            attempts = 0
            encryptionRecovery = .none
            return
        }
        if isReconnecting { c.cancelPeripheralConnection(p) }
        centralManager(c, didDisconnectPeripheral: p, error: error)
    }

    func centralManager(_ c: CBCentralManager, didDisconnectPeripheral p: CBPeripheral, error: Error?) {
        guard bike === p else { return }
        if pairingWasRemoved(error) {
            fail("bike removed the saved Bluetooth pairing" + connectionError(error), retryable: false)
            return
        }
        let duration = linkOpenedAt.map { Int(Date().timeIntervalSince($0) * 1000) }
        let reason = "Bluetooth disconnected" + (duration.map { " after \($0) ms" } ?? "") + connectionError(error)
        let transportWasReady = linkReadyAt != nil
        if transportWasReady, error == nil || (duration ?? 0) >= 15_000,
           autoReconnect, wantsConnection, central.state == .poweredOn, p.identifier == savedBikeID {
            add("er", reason)
            clearLink()
            attempts = 0
            lastFailure = nil
            waitForBike(p)
            return
        }
        if attempts == 0 { attempts = 1 }
        fail(reason)
    }
    func centralManager(_ c: CBCentralManager, didFailToConnect p: CBPeripheral, error: Error?) {
        guard bike === p else { return }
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
            setDeadline(seconds: 2) { manager in
                guard manager.central.state == .poweredOn, manager.wantsConnection,
                      manager.autoReconnect, manager.bike == nil else { return }
                manager.waitForBike(p)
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
            let priorEdges = telemetryStream.volumeDownEdges
            let priorRecords = telemetryStream.volumeRecords
            let sampledSpeed = telemetryStream.ingest(d, into: &sample)
            if priorRecords == 0 && telemetryStream.volumeRecords > 0 {
                bikeVolumeSignal = "Volume field seen, no down signal"
                add("ev", "Bike volume field 011D observed")
            }
            if telemetryStream.volumeDownEdges > priorEdges {
                let speed = sample.speed.map { "\($0) km/h" } ?? "speed unavailable"
                bikeVolumeSignal = "Down signal at \(speed), ignored"
                add("ev", "Bike 011D down signal ignored at \(speed), \(telemetryStream.audioContext()), Maps marked on: \(mapsTest)")
            }
            if sampledSpeed, let before = telemetry.speed, let after = sample.speed,
               before <= 100, after > 100 {
                add("ev", "Speed \(before) to \(after) km/h, \(telemetryStream.audioContext()), Maps marked on: \(mapsTest)")
            }
            if sample != telemetry { telemetry = sample }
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
            if writingTrack { writingTrack = false; mediaStatus = "Transfer failed — retry" }
            let reason = "Yamaha UART write failed" + connectionError(error)
            if waitingForAuth || retryRegistration { interruptedSetup(reason) }
            else { add("er", reason) }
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
