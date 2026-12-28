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
