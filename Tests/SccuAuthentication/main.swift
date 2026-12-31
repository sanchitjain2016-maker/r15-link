import Foundation

let bike = "1234ABCDEF5678"
let passKey = "012345"
let phone = "0123456789ABCDEF0123456789ABCDEF"
let registration = SccuAuthentication.request(ccuId: bike, passKey: passKey, phoneID: phone, register: true, counter: 7)
let reconnect = SccuAuthentication.request(ccuId: bike, passKey: passKey, phoneID: phone, register: false, counter: 7)

func hex(_ data: Data?) -> String? {
    data?.map { String(format: "%02x", $0) }.joined()
}

precondition(hex(registration) == "aa017f0035313233344142434445463536373830313233343530313233343536373839414243444546303132333435363738394142434445460107ed")
precondition(hex(reconnect) == "aa017f003530303030303030303030303030303030303030303031323334353637383941424344454630313233343536373839414243444546000796")
precondition(SccuAuthentication.request(ccuId: bike, passKey: "000O00", phoneID: phone, register: true, counter: 0) == nil)

let accepted: [UInt8] = [0x5A, 1, 0x7F, 1, 1, 1, 4, 0x1F]
let rejected: [UInt8] = [0x5A, 1, 0x7F, 1, 1, 0, 4, 0x20]
for split in 1..<accepted.count {
    var parser = SccuAuthentication.ReplyParser()
    precondition(parser.accept(Data([7, 8]) + Data(accepted.prefix(split))) == nil)
    precondition(parser.accept(Data(accepted.dropFirst(split))) == true)
}
var parser = SccuAuthentication.ReplyParser()
precondition(parser.accept(Data(accepted.dropLast()) + Data([0])) == nil)
precondition(parser.accept(Data(rejected)) == false)
precondition(parser.accept(Data(accepted)) == true)
print("SCCU registration, reconnect, and reply validation checks passed.")

func uartFrame(_ records: [UInt8]) -> Data {
    var bytes: [UInt8] = [0x6B] + records + [7]
    bytes.append(0 &- bytes.reduce(0, &+))
    return Data(bytes)
}
// A mixed telemetry/music/volume frame must preserve speed and ignore audio actions.
do {
    let mixed = uartFrame([5, 0,1,3,0,0,101, 1,0x17,1,6, 1,0x1D,1,6, 0,2,1,0, 0,3,1,0])
    for cut in 0...mixed.count {
        var stream = RideTelemetryStream()
        var sample = RideTelemetry()
        _ = stream.ingest(mixed.prefix(cut), into: &sample)
        _ = stream.ingest(mixed.dropFirst(cut), into: &sample)
        precondition(sample.speed == 101 && stream.volumeDownEdges == 1 && stream.volumeRecords == 1)
        _ = stream.ingest(mixed, into: &sample)
        precondition(stream.volumeDownEdges == 1)
        _ = stream.ingest(uartFrame([1,1,0x1D,1,0]), into: &sample)
        _ = stream.ingest(mixed, into: &sample)
        precondition(stream.volumeDownEdges == 2)
    }
    var stream = RideTelemetryStream()
    var sample = RideTelemetry()
    var bad = mixed
    bad[bad.count - 1] ^= 1
    _ = stream.ingest(bad, into: &sample)
    precondition(stream.volumeRecords == 0)
    var clean = RideTelemetryStream()
    _ = clean.ingest(uartFrame([3,1,0x17,1,6,1,0x1D,1,5,1,0x1D,2,6,0]), into: &sample)
    precondition(clean.volumeDownEdges == 0 && clean.volumeRecords == 1)
    print("Bike volume isolation, music separation and fragmentation passed.")
}
var measurements = [UInt8](repeating: 0, count: 20)
measurements[0] = 0x0B
measurements[1] = 0xB8
measurements[2] = 42
measurements[6] = 184
measurements[8] = 64
measurements[14] = 108
measurements[19] = 131
let rideFrame = uartFrame([2, 0, 1, 20] + measurements + [0, 0x48, 4, 0, 0, 0x30, 0x39])
for split in 1..<rideFrame.count {
    var stream = RideTelemetryStream()
    var data = RideTelemetry()
    precondition(!stream.ingest(Data(rideFrame.prefix(split)), into: &data))
    precondition(data.speed == nil)
    precondition(stream.ingest(Data(rideFrame.dropFirst(split)), into: &data))
    precondition(data.speed == 42 && data.rpm == 3_000 && data.gear == 3)
    precondition(data.coolant == 78 && data.throttle == 25 && data.odometer == 1_234.5)
    precondition(abs((data.battery ?? 0) - 13.4765625) < 0.00001)
}
var stream = RideTelemetryStream()
var reading = RideTelemetry()
var invalidRideFrame = rideFrame
invalidRideFrame[invalidRideFrame.count - 1] ^= 1
precondition(!stream.ingest(invalidRideFrame, into: &reading))
precondition(reading.speed == nil)
print("Ride telemetry, fragmentation, checksum, and unit checks passed.")

for speed: UInt8 in [99, 100, 101, 110, 100, 99] {
    measurements[2] = speed
    var simulatedStream = RideTelemetryStream()
    let frame = uartFrame([1, 0, 1, 20] + measurements)
    precondition(simulatedStream.ingest(Data(frame), into: &reading))
    precondition(reading.speed == Int(speed))
}
print("Speed boundary telemetry checks passed.")

var recovery = ConnectionRecovery()
for flags in 0..<15 {
    precondition(!recovery.permitRetry(automatic: flags & 1 != 0, requested: flags & 2 != 0,
                                       powered: flags & 4 != 0, saved: flags & 8 != 0))
}
precondition(recovery.permitRetry(automatic: true, requested: true, powered: true, saved: true))
precondition(!recovery.permitRetry(automatic: true, requested: true, powered: true, saved: true))
recovery.reset()
precondition(recovery.permitRetry(automatic: true, requested: true, powered: true, saved: true))
print("Saved bike retry limit, reset and opt-out checks passed.")

var window = PairingWindow()
for (time, expected) in [(0, 5), (5, 10), (15, 15), (30, 15)] {
    precondition(window.nextDelay(now: Double(time)) == Double(expected))
}
precondition(window.nextDelay(now: 45) == nil)
var slow = PairingWindow()
precondition(slow.nextDelay(now: 100) == 5)
precondition(slow.nextDelay(now: 124) == 6)
precondition(slow.nextDelay(now: 150) == nil)
print("Immediate rejection, delayed callbacks and pairing window exhaustion passed.")

do {
    let track = TFTTrack(artist:"A", album:"B", title:"12345678901234🎵")
    let phone = MeterDisplay.phone(counter:255, date:Date(timeIntervalSince1970:0),
        zone:TimeZone(secondsFromGMT:0)!, battery:50, headset:true, track:track, alert:true)
    precondition(phone.count == 147 && phone.reduce(UInt8(0), &+) == 0)
    precondition(Array(phone.prefix(13)) == [98,7,5,138,8,7,178,1,1,0,0,0,101])
    precondition(Array(phone[13...23]) == [5,139,8,4,0,128,85,85,85,85,255])
    precondition(Array(phone[24...28]) == [5,154,30,0,65])
    precondition(Array(phone[57...61]) == [5,155,30,0,66])
    precondition(Array(phone[90...92]) == [5,156,30])
    precondition(phone[121] == 0 && phone[122] == 0 && phone[145] == 255)
    precondition(Array(phone[123...128]) == [5,157,8,0,0,0])
    precondition(phone[135] == 158)
    let clear = MeterDisplay.phone(counter:0,date:Date(),battery:200,headset:false,track:nil,alert:false)
    precondition(clear[12] == 201 && clear[16] == 0 && clear[18] == 0 && clear[128] == 0)
    let alert = MeterDisplay.notice(.test,counter:12)
    precondition(alert.count == 172 && alert[0] == 97 && alert[1] == 5)
    precondition(alert[71] == 12 && alert[105] == 12 && alert[139] == 12)
    precondition(alert.reduce(UInt8(0), &+) == 0)
    let on = GuidanceFrame.stop.data(9,playing:true)
    let off = GuidanceFrame.stop.data(9)
    precondition(on[27] == 253 && off[27] == 252 && on.reduce(UInt8(0), &+) == 0)
    print("Phone status, Unicode, reset bits, notification sequence and music status passed.")
}

do {
    let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: temp) }
    let store = SessionJournal(folder: temp)
    for i in 0...325 { store.append("ev", "test \(i) YCCU_AB1234") }
    let a = store.current!
    let copy = try store.snapshot(a)
    defer { try? FileManager.default.removeItem(at: copy.deletingLastPathComponent()) }
    store.append("er","end")
    store.finish()
    store.append("ev","new attempt")
    let old = try String(contentsOf: a, encoding: .utf8)
    let snapshot = try String(contentsOf: copy, encoding: .utf8)
    precondition(old.contains("test 0 ") && old.contains("test 325 ") && !old.contains("AB1234"))
    precondition(old.contains("ER end") && !snapshot.contains("ER end") && !old.contains("new attempt"))
    precondition(SessionJournal(folder:temp).files().count == 2)
    let bundle = try store.recentSnapshot()
    defer { try? FileManager.default.removeItem(at:bundle) }
    let recent = try String(contentsOf:bundle,encoding:.utf8)
    precondition(recent.contains("test 325") && recent.contains("new attempt") && !recent.contains("AB1234"))
    var w = LinkWatch()
    w.received(0)
    precondition(w.check(11) == 1)
    precondition(w.check(15) == 0)
    w.received(16)
    precondition(w.check(25) == 0)
    precondition(w.check(41) == 2)
    let turn = GuidanceFrame(instruction:"Turn left onto Main",metres:120,remaining:4200,minutes:12).data(15)
    precondition(turn.count == 112 && turn[5] == 16 && turn[6] == 4 && turn[7] == 4 && turn[8] == 176)
    precondition(Array(turn[13...23]) == [5, 0x93, 8, 0, 196, 0, 42, 0, 0, 0, 0] && turn[110] == 15 && turn.reduce(UInt8(0), &+) == 0)
    precondition(GuidanceFrame.stop.data(0)[5] == 0)
    precondition(GuidanceFrame(instruction:"Turn right",metres:1,remaining:2,minutes:1).icon == 1)
    print("Session archive, privacy, snapshot, stalled link and TFT navigation checks passed.")
}

do {
    func pin(_ link:String) -> String? { MapDestination.extract(URL(string:link)!) }
    precondition(pin("https://www.google.com/maps/dir/?api=1&destination=New+Delhi") == "New Delhi")
    precondition(pin("https://www.google.co.in/maps/dir//India+Gate/@1,2,10z/data=x") == "India Gate")
    precondition(pin("https://www.google.com/maps/place/Gate/@1,2,10z/data=!3d28.61!4d77.22") == "28.61,77.22")
    precondition(pin("https://www.google.com/maps/@1,2,10z") == nil)
    precondition(pin("https://www.google.com.invalid/maps/place/Gate") == nil)
    precondition(MapDestination.point("91,0") == nil && MapDestination.point("28.61, 77.22")?.1 == 77.22)
    print("Google Maps destination parsing, redirect restrictions and recent logs passed.")
}

do {
    let roads = NCRRoads(URL(fileURLWithPath:"App/DelhiNCR.bin"))!
    let route = roads.route(NCRPoint(28.632968,77.220958), NCRPoint(28.613021,77.227666))!
    precondition(route.points.count > 5 && route.seconds > 0 && !route.lights.isEmpty)
    let data = try Data(contentsOf:URL(fileURLWithPath:"App/DelhiNCR.json"))
    let places = try JSONDecoder().decode([NCRPlace].self,from:data)
    precondition(places.count > 1000)
    print("Delhi route \(route.points.count) nodes, \(route.lights.count) signals, \(places.count) places")
    let signals: [Double] = [1100,2500]
    precondition(SignalAhead.next(signals,progress:99) == nil)
    precondition(SignalAhead.next(signals,progress:100)?.metres == 1000)
    precondition(SignalAhead.next(signals,progress:1100) == nil)
    precondition(SignalAhead.next(signals,progress:2000)?.index == 1)
    var cue = GuidanceFrame(instruction:"Turn left onto Road",metres:500,remaining:950,minutes:3)
    cue.signalMetres = 700
    precondition(cue.displayText.contains("SIG 700m") && cue.icon == 4 && cue.data(0).count == 112)
    let close = GuidanceFrame(instruction:"Turn left onto Road",metres:120,remaining:950,minutes:3,signalMetres:100,trafficAlert:true)
    precondition(close.displayText == close.instruction)
}

do {
    // Every left or right prompt must sit at a real junction, and routes must join up.
    let roads = NCRRoads(URL(fileURLWithPath:"App/DelhiNCR.bin"))!
    let ghaziabad = NCRPoint(28.6692,77.4538), cp = NCRPoint(28.632968,77.220958)
    guard case .path(let route) = roads.plan(ghaziabad,cp) else { preconditionFailure("no route") }
    precondition(route.points.first!.distance(ghaziabad) <= 65 && route.points.last!.distance(cp) <= 400)
    precondition(route.turns.allSatisfy { $0.0 > 0 && $0.0 < route.points.count-1 })
    precondition(route.lights.allSatisfy { route.points.indices.contains($0) })
    precondition(!route.turns.contains { $0.1 == "Sharp turn" })
    guard case .arrived = roads.plan(cp,cp) else { preconditionFailure("arrival") }
    guard case .noGoal = roads.plan(cp,NCRPoint(27.1,78.0)) else { preconditionFailure("coverage") }
    guard case .noStart = roads.plan(NCRPoint(27.1,78.0),cp) else { preconditionFailure("start") }
    precondition(GuidanceFrame(instruction:"Sharp left onto Road",metres:200,remaining:900,minutes:2).icon == 4)
    precondition(GuidanceFrame(instruction:"Sharp right",metres:200,remaining:900,minutes:2).icon == 1)
    let places = try JSONDecoder().decode([NCRPlace].self,from:Data(contentsOf:URL(fileURLWithPath:"App/DelhiNCR.json")))
    let pumps = NCRPlace.search(places,"Petrol station",near:cp)
    precondition(pumps.count == 15 && pumps.first!.point.distance(cp) <= pumps.last!.point.distance(cp))
    precondition(NCRPlace.search(places,"rajiv chowk",near:ghaziabad).filter { $0.name == "Rajiv Chowk" }.count == 1)
    precondition(SessionJournal.redact("connecting to YCCU_0123456789ABCD now") == "connecting to [bike] now")
    print("Route endpoints, failure reasons, sharp turns, fuel search and redaction passed.")
}
