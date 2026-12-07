import Foundation
import PusheeCore

/// What this device remembers about one message (the server's state is combined with it).
struct InAppMessageState: Codable, Equatable, Sendable {
    var shownCount: Int = 0
    var lastShownAt: Date?
    /// The session number of the last impression (for `every_session`).
    var lastSession: Int?
}

/// The evaluation point that runs the evaluation. `session_start` and `event` conditions hold only during
/// the evaluation they cause.
enum InAppMoment: Equatable, Sendable {
    case none
    case sessionStart
    case event(String)
}

/// Everything an evaluation looks at, besides the messages.
struct InAppEvaluationContext: Sendable {
    var now: Date
    var moment: InAppMoment
    /// Nil before the first session of the process.
    var sessionStartedAt: Date?
    var session: Int
    var triggers: [String: TagValue]
    var states: [String: InAppMessageState]
}

/// The client algorithm of docs/in-app-messages.md, without side effects.
enum InAppEvaluator {
    /// The message to show now: eligible ones, highest `priority` first, ties by the smallest `id`.
    static func select(from messages: [InAppMessage], context: InAppEvaluationContext) -> InAppMessage? {
        messages
            .filter { isEligible($0, context: context) }
            .min { a, b in a.priority != b.priority ? a.priority > b.priority : a.id < b.id }
    }

    static func isEligible(_ message: InAppMessage, context: InAppEvaluationContext) -> Bool {
        if let startsAt = message.startsAt, context.now < startsAt { return false }
        if let endsAt = message.endsAt, context.now >= endsAt { return false }
        guard message.triggers.allSatisfy({ holds($0, context: context) }) else { return false }
        return frequencyAllows(message, state: context.states[message.id], session: context.session, now: context.now)
    }

    static func holds(_ condition: InAppCondition, context: InAppEvaluationContext) -> Bool {
        switch condition {
        case .sessionStart:
            return context.moment == .sessionStart
        case let .event(name):
            return context.moment == .event(name)
        case let .trigger(key, op, value):
            return compare(context.triggers[key], op, value)
        case let .sessionTime(seconds):
            guard let started = context.sessionStartedAt else { return false }
            return context.now.timeIntervalSince(started) >= TimeInterval(seconds)
        }
    }

    /// Uses `max(local, server)` of the shown count and the later of the two last-shown times.
    static func frequencyAllows(_ message: InAppMessage, state: InAppMessageState?, session: Int, now: Date) -> Bool {
        let shownCount = max(state?.shownCount ?? 0, message.serverShownCount)
        let lastShown = [state?.lastShownAt, message.serverLastShownAt].compactMap { $0 }.max()
        let frequency = message.frequency
        switch frequency.kind {
        case .once:
            return shownCount == 0
        case .everySession:
            if let maxTimes = frequency.maxTimes, shownCount >= maxTimes { return false }
            return state?.lastSession != session
        case .interval:
            if let maxTimes = frequency.maxTimes, shownCount >= maxTimes { return false }
            guard let lastShown, let hours = frequency.hours else { return true }
            return now.timeIntervalSince(lastShown) >= TimeInterval(hours) * 3600
        }
    }

    // MARK: Trigger comparison

    /// `eq` / `neq` compare strings (numbers in their shortest decimal form, booleans `true` / `false`);
    /// `gt` / `lt` compare numbers (numeric strings count, anything else never matches); `neq` also holds
    /// for an unset key, `exists` for a set one.
    static func compare(_ actual: TagValue?, _ op: InAppTriggerOp, _ expected: TagValue?) -> Bool {
        switch op {
        case .exists:
            return actual != nil
        case .eq:
            guard let actual, let expected else { return false }
            return string(actual) == string(expected)
        case .neq:
            guard let actual else { return true }
            guard let expected else { return true }
            return string(actual) != string(expected)
        case .gt, .lt:
            guard let a = actual.flatMap(number), let b = expected.flatMap(number) else { return false }
            return op == .gt ? a > b : a < b
        }
    }

    static func string(_ value: TagValue) -> String {
        switch value {
        case let .string(string): return string
        case let .int(int): return String(int)
        case let .double(double): return decimal(double)
        case let .bool(bool): return bool ? "true" : "false"
        }
    }

    static func number(_ value: TagValue) -> Double? {
        switch value {
        case let .int(int): return Double(int)
        case let .double(double): return double.isFinite ? double : nil
        case .bool: return nil
        case let .string(string):
            guard string.range(of: #"^-?[0-9]+(\.[0-9]+)?$"#, options: .regularExpression) != nil else { return nil }
            return Double(string)
        }
    }

    /// The shortest decimal form: `7.0` is `7`, `7.5` stays `7.5`.
    static func decimal(_ double: Double) -> String {
        if double == double.rounded(), abs(double) < 1e15 { return String(Int(double)) }
        return String(double)
    }
}
