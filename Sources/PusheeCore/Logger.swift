import Foundation
#if canImport(os)
import os
#endif

/// Severity of an SDK log message.
public enum PusheeLogLevel: Int, Comparable, Sendable, CustomStringConvertible {
    case debug = 0
    case info = 1
    case warning = 2
    case error = 3
    /// Turns logging off.
    case none = 4

    public static func < (lhs: PusheeLogLevel, rhs: PusheeLogLevel) -> Bool { lhs.rawValue < rhs.rawValue }

    public var description: String {
        switch self {
        case .debug: return "debug"
        case .info: return "info"
        case .warning: return "warning"
        case .error: return "error"
        case .none: return "none"
        }
    }
}

/// Receives every log line the SDK writes. Messages never contain the device secret, the push token,
/// the app key or an identity hash: they are not put into messages, and a redactor replaces them
/// as a second line of defence.
public typealias PusheeLogHandler = @Sendable (PusheeLogLevel, String) -> Void

/// Replaces registered sensitive values in log messages. Defence in depth: SDK code never
/// interpolates secrets into messages in the first place.
public final class PusheeRedactor: @unchecked Sendable {
    private let lock = NSLock()
    private var values: Set<String> = []

    public init() {}

    /// Registers a value that must never appear in a log line. Values shorter than 8 characters are ignored
    /// (they would redact ordinary words).
    public func register(_ value: String?) {
        guard let value, value.count >= 8 else { return }
        lock.lock()
        values.insert(value)
        values.insert(value.lowercased())
        values.insert(value.uppercased())
        lock.unlock()
    }

    public func redact(_ message: String) -> String {
        lock.lock()
        let snapshot = values
        lock.unlock()
        var result = message
        for value in snapshot where result.contains(value) {
            result = result.replacingOccurrences(of: value, with: "<redacted>")
        }
        return result
    }
}

/// The SDK's logger. Default output goes to the unified logging system (subsystem `io.pushee.sdk`).
public struct PusheeLogger: Sendable {
    public var minimumLevel: PusheeLogLevel
    public let redactor: PusheeRedactor
    private let handler: PusheeLogHandler

    public init(minimumLevel: PusheeLogLevel = .warning, redactor: PusheeRedactor = PusheeRedactor(), handler: PusheeLogHandler? = nil) {
        self.minimumLevel = minimumLevel
        self.redactor = redactor
        self.handler = handler ?? PusheeLogger.systemHandler
    }

    public func log(_ level: PusheeLogLevel, _ message: @autoclosure () -> String) {
        guard level != .none, level >= minimumLevel else { return }
        handler(level, redactor.redact(message()))
    }

    public func debug(_ message: @autoclosure () -> String) { log(.debug, message()) }
    public func info(_ message: @autoclosure () -> String) { log(.info, message()) }
    public func warning(_ message: @autoclosure () -> String) { log(.warning, message()) }
    public func error(_ message: @autoclosure () -> String) { log(.error, message()) }

    public static let systemHandler: PusheeLogHandler = { level, message in
        #if canImport(os)
        let logger = os.Logger(subsystem: "io.pushee.sdk", category: "Pushee")
        switch level {
        case .debug: logger.debug("\(message, privacy: .public)")
        case .info: logger.info("\(message, privacy: .public)")
        case .warning: logger.warning("\(message, privacy: .public)")
        case .error: logger.error("\(message, privacy: .public)")
        case .none: break
        }
        #else
        print("[Pushee] [\(level)] \(message)")
        #endif
    }
}
