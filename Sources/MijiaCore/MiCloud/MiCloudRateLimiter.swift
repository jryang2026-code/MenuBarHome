import Foundation

final class MiCloudRateLimiter: @unchecked Sendable {
    static let shared = MiCloudRateLimiter()

    // A full 6-second visible poll interval refills 12 read requests (1,200 properties)
    // and 8 reserved writes. Discovery and bursts can spend a full interval's tokens at once.
    private static let readCapacity = 12.0
    private static let writeCapacity = 8.0
    private static let refillInterval: TimeInterval = 6

    enum Admission: Equatable {
        case admitted(generation: UInt64)
        case waitForReadToken(TimeInterval)
        case limited
    }

    private struct AccountState: Sendable {
        var reads = MiCloudRateLimiter.readCapacity
        var writes = MiCloudRateLimiter.writeCapacity
        var lastRefill: TimeInterval
        var readNotBefore: TimeInterval = 0
        var generation: UInt64 = 0
        var consecutiveLimits = 0
        var isInHTTP426State = false
    }

    private let lock = NSLock()
    private var accounts: [String: AccountState] = [:]
    private let uptime: @Sendable () -> TimeInterval
    private let wallClock: @Sendable () -> Date
    private let jitter: @Sendable () -> Double

    init(
        uptime: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        wallClock: @escaping @Sendable () -> Date = { Date() },
        jitter: @escaping @Sendable () -> Double = { Double.random(in: 0...1) }
    ) {
        self.uptime = uptime
        self.wallClock = wallClock
        self.jitter = jitter
    }

    func admit(account: String, write: Bool) -> Admission {
        lock.withLock {
            let now = uptime()
            var state = accounts[account] ?? AccountState(lastRefill: now)
            defer { accounts[account] = state }
            let elapsed = max(0, now - state.lastRefill)
            state.lastRefill = now
            state.reads = min(Self.readCapacity, state.reads + elapsed * Self.readCapacity / Self.refillInterval)
            state.writes = min(Self.writeCapacity, state.writes + elapsed * Self.writeCapacity / Self.refillInterval)

            if write && state.writes >= 1 {
                state.writes -= 1
            } else if now < state.readNotBefore {
                return .limited
            } else if state.reads >= 1 {
                state.reads -= 1
            } else if write {
                return .limited
            } else {
                return .waitForReadToken((1 - state.reads) * Self.refillInterval / Self.readCapacity)
            }
            return .admitted(generation: state.generation)
        }
    }

    func recordLimit(account: String, retryAfter: String?) {
        let minimumDelay = Self.retryAfterDelay(retryAfter, now: wallClock()) ?? 0
        let sample = jitter()
        lock.withLock {
            let now = uptime()
            var state = accounts[account] ?? AccountState(lastRefill: now)
            state.generation &+= 1
            state.consecutiveLimits = min(state.consecutiveLimits + 1, 5)
            let ceiling = min(60 * pow(2, Double(state.consecutiveLimits - 1)), 900)
            state.readNotBefore = max(state.readNotBefore, now + minimumDelay + ceiling * sample)
            accounts[account] = state
        }
    }

    func recordReadSuccess(account: String, generation: UInt64) {
        lock.withLock {
            guard var state = accounts[account], state.generation == generation else { return }
            state.consecutiveLimits = 0
            accounts[account] = state
        }
    }

    func readCooldown(account: String) -> TimeInterval {
        lock.withLock {
            max(0, (accounts[account]?.readNotBefore ?? 0) - uptime())
        }
    }

    /// Marks the account as experiencing HTTP 426. Returns `true` only on the transition into 426,
    /// so callers emit one diagnostic line per outage rather than per endpoint or poll (#625).
    func enterHTTP426(account: String) -> Bool {
        lock.withLock {
            let now = uptime()
            var state = accounts[account] ?? AccountState(lastRefill: now)
            let transitioned = !state.isInHTTP426State
            state.isInHTTP426State = true
            accounts[account] = state
            return transitioned
        }
    }

    /// Resets the HTTP 426 transition latch after a successful response so a later outage logs once.
    func clearHTTP426(account: String) {
        lock.withLock {
            guard var state = accounts[account], state.isInHTTP426State else { return }
            state.isInHTTP426State = false
            accounts[account] = state
        }
    }

    private final class HTTPDateParser: @unchecked Sendable {
        private let lock = NSLock()
        private let formatters: [DateFormatter] = [
            "EEE, dd MMM yyyy HH:mm:ss 'GMT'", "EEEE, dd-MMM-yy HH:mm:ss 'GMT'", "EEE MMM d HH:mm:ss yyyy",
        ].map {
            let f = DateFormatter()
            f.locale = Locale(identifier: "en_US_POSIX"); f.timeZone = TimeZone(secondsFromGMT: 0); f.dateFormat = $0
            return f
        }

        func parse(_ value: String) -> Date? {
            lock.withLock { formatters.lazy.compactMap { $0.date(from: value) }.first }
        }
    }

    private static let httpDateParser = HTTPDateParser()

    private static func retryAfterDelay(_ raw: String?, now: Date) -> TimeInterval? {
        guard let value = raw?.trimmingCharacters(in: .whitespaces), !value.isEmpty else { return nil }
        if value.utf8.allSatisfy({ (48...57).contains($0) }) {
            guard let seconds = TimeInterval(value), seconds.isFinite else { return nil }
            return seconds
        }
        guard let date = httpDateParser.parse(value) else { return nil }
        return max(0, date.timeIntervalSince(now))
    }
}
