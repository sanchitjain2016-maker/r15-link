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

    // Only the three display strings. Exclude clock, phone flags and trip controls.
    func frame(counter: UInt8) -> Data {
        var bytes: [UInt8] = [0x62, 3]
        for (i, value) in [artist, album, title].enumerated() {
            bytes += [0x05, 0x9A + UInt8(i), 30]
            var field: [UInt8] = []
            for character in value {
                guard !character.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else { continue }
                let units = String(character).utf16
                guard field.count + 2 * units.count <= 28 else { break }
                for u in units { field += [UInt8(u >> 8), UInt8(truncatingIfNeeded: u)] }
            }
            bytes += field + Array(repeating: 0, count: 30 - field.count)
        }
        bytes.append(counter)
        bytes.append(0 &- bytes.reduce(0, &+))
        return Data(bytes)
    }
}
