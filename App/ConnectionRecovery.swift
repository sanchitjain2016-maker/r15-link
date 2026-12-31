// A silent connection gets one clean retry. Never retry a rejection here.
struct ConnectionRecovery {
    private var usedRetry = false

    mutating func permitRetry(automatic: Bool, requested: Bool, powered: Bool, saved: Bool) -> Bool {
        guard automatic, requested, powered, saved, !usedRetry else { return false }
        usedRetry = true
        return true
    }

    mutating func reset() { usedRetry = false }
}

// Only re-request the protected notification subscription. iOS handles pairing.
struct PairingWindow {
    private var started: Double?
    private var index = 0
    private let offsets: [Double] = [5, 15, 30, 45]

    mutating func nextDelay(now: Double) -> Double? {
        if started == nil { started = now }
        let elapsed = now - (started ?? now)
        while index < offsets.count && offsets[index] <= elapsed { index += 1 }
        guard index < offsets.count else { return nil }
        defer { index += 1 }
        return offsets[index] - elapsed
    }
}

import Foundation

struct TFTTrack: Equatable {
    let artist: String
    let album: String
    let title: String

    static func field(_ text: String) -> [UInt8] {
        var bytes = [UInt8]()
        for character in text {
            if character.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) { continue }
            let units = String(character).utf16
            guard bytes.count + 2 * units.count <= 30 else { break }
            for u in units { bytes += [UInt8(u >> 8), UInt8(truncatingIfNeeded: u)] }
        }
        return bytes + Array(repeating: 0, count: 30 - bytes.count)
    }
}

// Each local identifier has a big-endian ID and one-byte payload length.
enum MeterDisplay {
    private static func packet(_ kind: UInt8, _ counter: UInt8, _ items: [(UInt8,[UInt8])]) -> Data {
        var bytes = [kind, UInt8(items.count)]
        for (id, payload) in items {
            bytes += [5, id, UInt8(payload.count)]
            bytes += payload
        }
        bytes.append(counter)
        bytes.append(0 &- bytes.reduce(0, &+))
        return Data(bytes)
    }

    static func phone(counter: UInt8, date: Date, zone: TimeZone = .current,
                      battery: Int, headset: Bool, track: TFTTrack?, alert: Bool) -> Data {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        let parts = calendar.dateComponents([.year,.month,.day,.hour,.minute,.second], from: date)
        let year = parts.year ?? 0
        let clock: [UInt8] = [UInt8(year >> 8), UInt8(truncatingIfNeeded: year),
            UInt8(parts.month ?? 0), UInt8(parts.day ?? 0), UInt8(parts.hour ?? 0),
            UInt8(parts.minute ?? 0), UInt8(parts.second ?? 0), UInt8(min(100,max(0,battery))) << 1 | 1]
        // Notification slot 3, headset bit, reserved bytes and unknown signal indicators.
        let flags: [UInt8] = [alert ? 4 : 0, 0, headset ? 128 : 0, 85,85,85,85,255]
        // Neutral screen and language fields. Neither reset bit may ever be set.
        let neutral: [UInt8] = [0,0,0,85,255,255,255,255]
        return packet(0x62,counter,[
            (0x8A,clock), (0x8B,flags), (0x9A,TFTTrack.field(track?.artist ?? "")),
            (0x9B,TFTTrack.field(track?.album ?? "")), (0x9C,TFTTrack.field(track?.title ?? "")),
            (0x9D,neutral), (0x9E,Array(repeating: 255, count: 8))
        ])
    }

    enum Notice: String { case test = "Test alert", arrival = "Arrived" }
    static func notice(_ notice: Notice, counter: UInt8) -> Data {
        let empty = TFTTrack.field("")
        let source = [counter] + TFTTrack.field("R15 Link")
        return packet(0x61, counter, [(0x8C,empty),(0x8D,empty),(0x8E,source),
            (0x8F,[counter] + TFTTrack.field(notice.rawValue)),(0x91,source)])
    }
}
