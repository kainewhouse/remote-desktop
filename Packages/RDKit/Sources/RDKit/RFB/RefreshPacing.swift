/// Back off only when successive large screen transfers are occupying the link.
/// The server cannot signal "locked" over RFB. Use only byte counts and times,
/// so no screen contents, input values or credentials are needed here.
struct RefreshPacing {
    private var previousWasHeavy = false
    private var idleUntil: UInt64 = 0
    private var deadline: UInt64 = 0
    private var lastKey: UInt64?
    private var lastMotion: UInt64?

    enum Input { case key, click, motion }

    mutating func input(_ kind: Input, now: UInt64) {
        switch kind {
        case .key: lastKey = now
        case .click:
            // Show the result of the click after giving the server the input.
            idleUntil = min(idleUntil, now + 50_000_000)
        case .motion:
            lastMotion = now
        }
    }

    mutating func completed(bytes: Int, duration: UInt64, now: UInt64) {
        let heavy = bytes >= 512 * 1024 && duration >= 120_000_000
        defer { previousWasHeavy = heavy }
        guard heavy, previousWasHeavy else {
            idleUntil = 0
            deadline = 0
            return
        }
        // Leave a gap between repeated large frames. While actively typing,
        // allow a short quiet period, bounded so the picture cannot freeze.
        idleUntil = now + min(750_000_000, max(250_000_000, duration))
        deadline = now + 1_200_000_000
    }

    func remaining(now: UInt64) -> UInt64 {
        guard now < deadline else { return 0 }
        if let lastMotion, now < lastMotion + 500_000_000 { return 0 }
        let quietUntil = lastKey.map { $0 + 350_000_000 } ?? 0
        let next = min(deadline, max(idleUntil, quietUntil))
        return next > now ? next - now : 0
    }
}
