import Foundation

/// Exponential backoff with jitter, as the contract's retry rules ask (1 s, 2 s, 4 s ... capped).
public struct RetryPolicy: Sendable, Equatable {
    /// Delay before the first retry.
    public var baseDelay: TimeInterval
    /// Upper bound of any single delay.
    public var maxDelay: TimeInterval
    /// Attempts made inside one public API call before the work is left in the queue
    /// (it is then retried in the background, with the same backoff).
    public var maxImmediateAttempts: Int
    /// A `Retry-After` longer than this is not waited for inside a call; the work is queued instead.
    public var maxInlineWait: TimeInterval

    public init(baseDelay: TimeInterval = 1, maxDelay: TimeInterval = 300, maxImmediateAttempts: Int = 3, maxInlineWait: TimeInterval = 10) {
        self.baseDelay = baseDelay
        self.maxDelay = maxDelay
        self.maxImmediateAttempts = max(1, maxImmediateAttempts)
        self.maxInlineWait = maxInlineWait
    }

    public static let `default` = RetryPolicy()

    /// The delay before retry number `attempt` (0-based): `base * 2^attempt`, capped, with "equal jitter":
    /// a random value between half of it and all of it. `random` is in `0..<1`.
    public func delay(forAttempt attempt: Int, random: Double) -> TimeInterval {
        let exponent = min(max(attempt, 0), 30)
        let raw = min(maxDelay, baseDelay * pow(2, Double(exponent)))
        let jitter = min(max(random, 0), 1)
        return raw / 2 + raw / 2 * jitter
    }

    /// The delay for a 429: at least `Retry-After`, plus backoff jitter on top.
    public func delay(forRateLimitRetryAfter retryAfter: TimeInterval?, attempt: Int, random: Double) -> TimeInterval {
        let backoff = delay(forAttempt: attempt, random: random)
        guard let retryAfter else { return backoff }
        return retryAfter + backoff * 0.25
    }
}

public protocol PusheeSleeper: Sendable {
    func sleep(seconds: TimeInterval) async throws
}

public struct TaskSleeper: PusheeSleeper {
    public init() {}
    public func sleep(seconds: TimeInterval) async throws {
        guard seconds > 0 else { return }
        try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
    }
}

public protocol PusheeClock: Sendable {
    var now: Date { get }
}

public struct SystemClock: PusheeClock {
    public init() {}
    public var now: Date { Date() }
}

/// Source of jitter, `0..<1`.
public protocol PusheeRandom: Sendable {
    func next() -> Double
}

public struct SystemRandom: PusheeRandom {
    public init() {}
    public func next() -> Double { Double.random(in: 0..<1) }
}
