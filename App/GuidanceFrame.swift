import Foundation

// Experimental meter display only. No vehicle control, trip or audio commands.
struct GuidanceFrame: Equatable {
    let instruction: String
    let metres: Int
    let remaining: Int
    let minutes: Int
    var signalMetres: Int? = nil
    var trafficAlert = false
    var displayText: String {
        guard !instruction.isEmpty else { return "" }
        let short: String
        switch icon {
        case 1: short = "Turn right"
        case 4: short = "Turn left"
        case 7: short = "Straight"
        case 36: short = "Arrive"
        default: short = instruction
        }
        if metres <= 120 { return instruction }
        if let m = signalMetres, (1...1000).contains(m) {
            let text = "\(short) | SIG \(m)m"
            if text.utf16.count <= 29 { return text }
        }
        if trafficAlert && short.utf16.count <= 19 { return short + " | Traffic" }
        return instruction
    }
    static let stop = GuidanceFrame(instruction: "", metres: 0, remaining: 0, minutes: 0)

    var icon: UInt8 {
        let words = instruction.lowercased()
        if words.isEmpty { return 255 }
        if words.hasPrefix("turn left ") || words == "turn left" { return 4 }
        if words.hasPrefix("turn right ") || words == "turn right" { return 1 }
        // Reuse the two confirmed arrows. No other meter icon codes are assumed.
        if words.hasPrefix("sharp left ") || words == "sharp left" { return 4 }
        if words.hasPrefix("sharp right ") || words == "sharp right" { return 1 }
        if words.hasPrefix("continue straight") { return 7 }
        if words.hasPrefix("arrive at") { return 36 }
        return 255
    }

    private func distance(_ m: Int) -> (UInt16, UInt8) {
        let bounded = min(6_553_400, max(0, m))
        if bounded < 1000 { return (UInt16(bounded * 10), 0) }
        return (UInt16(bounded / 100), 1)
    }
    func data(_ counter: UInt8, playing: Bool = false) -> Data {
        let (next, unit) = distance(metres)
        let (total, destUnit) = distance(remaining)
        let eta = UInt16(min(4094, max(0, minutes))) << 4 | (UInt16(destUnit) << 2)
        var b: [UInt8] = [0x60, 5, 5, 0x92, 8, instruction.isEmpty ? 0 : 0x10, icon]
        func pair(_ n: UInt16) -> [UInt8] { [UInt8(n >> 8), UInt8(truncatingIfNeeded: n)] }
        b += pair(next)
        b += [255, 0, 0, unit << 6, 5, 0x93, 8]
        b += pair(eta)
        b += pair(total)
        b += [0,0,0,0, 5,0x94,8, playing ? 0xfd : 0xfc,0xff,0,0xfe,0x55,0x55,0x55,0x55, 5,0x95,61,0]
        var field = [UInt8]()
        for char in displayText {
            let units = String(char).utf16
            if field.count + units.count * 2 > 58 { break }
            for u in units where u >= 32 { field += pair(u) }
        }
        b += field + Array(repeating: 0, count: 60 - field.count)
        b += [5,0x98,8]
        b += Array(repeating: 0x55, count: 8)
        b.append(counter)
        b.append(0 &- b.reduce(0, &+))
        return Data(b)
    }
}

struct LinkWatch {
    private(set) var lastPacket: TimeInterval?
    private var warned = false
    mutating func received(_ time: TimeInterval) { lastPacket = time; warned = false }
    mutating func check(_ time: TimeInterval) -> Int {
        guard let t = lastPacket else { return 0 }
        if time - t >= 25 { return 2 }
        if time - t >= 10 && !warned { warned = true; return 1 }
        return 0
    }
}
