import OSLog

struct StartupTiming: Sendable {
    static let launch = Self(origin: .now)
    static let disabled = Self(origin: nil)

    private static let logger = Logger(subsystem: "com.termrelay.mac", category: "Startup")
    private let origin: ContinuousClock.Instant?

    func mark(_ phase: String, count: Int? = nil) {
        guard let origin else { return }
        let total = Self.milliseconds(origin.duration(to: .now))
        if let count {
            Self.logger.notice("\(phase, privacy: .public) count=\(count, privacy: .public) total_ms=\(total, format: .fixed(precision: 2), privacy: .public)")
        } else {
            Self.logger.notice("\(phase, privacy: .public) total_ms=\(total, format: .fixed(precision: 2), privacy: .public)")
        }
    }

    func begin(_ phase: String) -> ContinuousClock.Instant? {
        guard origin != nil else { return nil }
        let start = ContinuousClock.now
        mark("\(phase) begin")
        return start
    }

    func end(_ phase: String, since start: ContinuousClock.Instant?) {
        guard let origin, let start else { return }
        let now = ContinuousClock.now
        let elapsed = Self.milliseconds(start.duration(to: now))
        let total = Self.milliseconds(origin.duration(to: now))
        Self.logger.notice("\(phase, privacy: .public) end duration_ms=\(elapsed, format: .fixed(precision: 2), privacy: .public) total_ms=\(total, format: .fixed(precision: 2), privacy: .public)")
    }

    func measure<T>(_ phase: String, _ operation: () throws -> T) rethrows -> T {
        let start = begin(phase)
        defer { end(phase, since: start) }
        return try operation()
    }

    private static func milliseconds(_ duration: Duration) -> Double {
        let parts = duration.components
        return Double(parts.seconds) * 1_000 + Double(parts.attoseconds) / 1e15
    }
}
