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
