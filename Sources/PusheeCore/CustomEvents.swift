import Foundation

/// A property value of a custom event (`trackEvent(name:properties:value:)`): a string (at most 256
/// characters), a number, a boolean or null. Nested objects and arrays are not allowed.
public enum PusheeEventProperty: Equatable, Sendable, Codable, ExpressibleByStringLiteral, ExpressibleByIntegerLiteral,
    ExpressibleByFloatLiteral, ExpressibleByBooleanLiteral, ExpressibleByNilLiteral {
    case string(String)
    case int(Int)
    case double(Double)
    case bool(Bool)
    case null

    public init(stringLiteral value: String) { self = .string(value) }
    public init(integerLiteral value: Int) { self = .int(value) }
    public init(floatLiteral value: Double) { self = .double(value) }
    public init(booleanLiteral value: Bool) { self = .bool(value) }
    public init(nilLiteral: ()) { self = .null }

    /// Converts an untyped value (`String`, `Bool`, any integer or floating point number, `NSNumber`,
    /// `NSNull`). Returns nil for anything else (dictionaries, arrays, dates, ...).
    public init?(any value: Any) {
        switch value {
        case let property as PusheeEventProperty:
            self = property
        case let string as String:
            self = .string(string)
        case is NSNull:
            self = .null
        case let number as NSNumber:
            if CFGetTypeID(number) == CFBooleanGetTypeID() {
                self = .bool(number.boolValue)
            } else if CFNumberIsFloatType(number) {
                self = .double(number.doubleValue)
            } else {
                self = .int(number.intValue)
            }
        default:
            return nil
        }
    }

    var jsonValue: Any {
        switch self {
        case let .string(value): return value
        case let .int(value): return value
        case let .double(value): return PusheeEventProperty.jsonNumber(value)
        case let .bool(value): return value
        case .null: return NSNull()
        }
    }

    /// `JSONSerialization` writes a `Double` with 17 significant digits (`9.99` becomes `9.9900000000000002`).
    /// A decimal built from Swift's shortest round-trip description is written as `9.99` and parses to the same
    /// double.
    static func jsonNumber(_ value: Double) -> Any {
        let decimal = NSDecimalNumber(string: "\(value)", locale: Locale(identifier: "en_US_POSIX"))
        return decimal == NSDecimalNumber.notANumber ? value : decimal
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() { self = .null }
        else if let value = try? container.decode(Bool.self) { self = .bool(value) }
        else if let value = try? container.decode(Int.self) { self = .int(value) }
        else if let value = try? container.decode(Double.self) { self = .double(value) }
        else { self = .string(try container.decode(String.self)) }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case let .string(value): try container.encode(value)
        case let .int(value): try container.encode(value)
        case let .double(value): try container.encode(value)
        case let .bool(value): try container.encode(value)
        case .null: try container.encodeNil()
        }
    }
}

/// A custom event waiting to be sent to `POST /api/v1/sdk/devices/{id}/events`.
public struct PendingCustomEvent: Codable, Equatable, Sendable {
    /// Local identity, for removing exactly the events that were sent. Never sent.
    public let id: String
    public let name: String
    public let properties: [String: PusheeEventProperty]?
    public let value: Double?
    /// The Pushee notification the app was opened from, when the event was tracked within the attribution window.
    public let notificationId: String?
    public let createdAt: Date

    public init(id: String = UUID().uuidString, name: String, properties: [String: PusheeEventProperty]?, value: Double?, notificationId: String?, createdAt: Date) {
        self.id = id
        self.name = name
        self.properties = properties
        self.value = value
        self.notificationId = notificationId
        self.createdAt = createdAt
    }

    /// One element of the `events` array. Optional fields that are nil (or empty properties) are omitted.
    public var jsonObject: [String: Any] {
        var object: [String: Any] = ["name": name]
        if let properties, !properties.isEmpty { object["properties"] = properties.mapValues(\.jsonValue) }
        if let value { object["value"] = PusheeEventProperty.jsonNumber(value) }
        if let notificationId, !notificationId.isEmpty { object["notification"] = notificationId }
        return object
    }
}

/// The persisted queue of custom events. Unlike delivery events they are not deduplicated (two purchases are two
/// events). Bounded: events older than `maxAge` are dropped, and beyond `maxCount` the oldest ones go.
public struct CustomEventQueueStore: Sendable {
    public static let storageKey = "io.pushee.custom_events"

    public let store: KeyValueStore
    public let maxAge: TimeInterval
    public let maxCount: Int

    public init(store: KeyValueStore, maxAge: TimeInterval = 24 * 3600, maxCount: Int = 500) {
        self.store = store
        self.maxAge = maxAge
        self.maxCount = max(1, maxCount)
    }

    public func load(now: Date) -> [PendingCustomEvent] {
        let events = store.decode([PendingCustomEvent].self, forKey: Self.storageKey) ?? []
        return events.filter { now.timeIntervalSince($0.createdAt) <= maxAge && $0.createdAt <= now.addingTimeInterval(300) }
    }

    public func save(_ events: [PendingCustomEvent]) {
        store.encode(events.isEmpty ? nil : Array(events.suffix(maxCount)), forKey: Self.storageKey)
    }

    public func append(_ event: PendingCustomEvent, now: Date) {
        var events = load(now: now)
        events.append(event)
        save(events)
    }

    /// Removes the given events (by id), keeping anything appended meanwhile.
    public func remove(_ sent: [PendingCustomEvent], now: Date) {
        let ids = Set(sent.map(\.id))
        save(load(now: now).filter { !ids.contains($0.id) })
    }
}

/// Remembers the notification of the last open / click the SDK reported, so custom events tracked within the
/// attribution window (24 hours) carry its id. The server checks the window again and ignores it otherwise.
public struct NotificationAttributionStore: Sendable {
    public static let storageKey = "io.pushee.last_open"
    public static let defaultWindow: TimeInterval = 24 * 3600

    struct LastOpen: Codable, Equatable {
        let notificationId: String
        let openedAt: Date
    }

    public let store: KeyValueStore
    public let window: TimeInterval

    public init(store: KeyValueStore, window: TimeInterval = NotificationAttributionStore.defaultWindow) {
        self.store = store
        self.window = window
    }

    public func recordOpen(notificationId: String, at date: Date) {
        guard !notificationId.isEmpty, notificationId.count <= PusheeValidation.notificationIdMaxLength else { return }
        store.encode(LastOpen(notificationId: notificationId, openedAt: date), forKey: Self.storageKey)
    }

    /// The notification id to attach to an event tracked at `now`, or nil outside the window.
    public func notificationId(now: Date) -> String? {
        guard let last = store.decode(LastOpen.self, forKey: Self.storageKey) else { return nil }
        let age = now.timeIntervalSince(last.openedAt)
        guard age >= -300, age <= window else { return nil }
        return last.notificationId
    }
}

extension PusheeValidation {
    public static let maxCustomEventsPerRequest = 50
    public static let eventNameMaxLength = 64
    public static let eventPropertyKeyMaxLength = 64
    public static let maxEventProperties = 20
    public static let eventPropertyStringMaxLength = 256
    public static let eventValueMaxMagnitude: Double = 1_000_000_000
    public static let notificationIdMaxLength = 64

    private static let eventIdentifierCharacters = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_.:-")

    /// `[A-Za-z0-9_.:-]{1,64}`, case sensitive, not starting with `pushee_` (any case).
    public static func validateEventName(_ name: String) throws {
        guard (1...eventNameMaxLength).contains(name.unicodeScalars.count) else {
            throw PusheeError.invalidArgument("event name must be 1 to \(eventNameMaxLength) characters")
        }
        guard name.unicodeScalars.allSatisfy({ eventIdentifierCharacters.contains($0) }) else {
            throw PusheeError.invalidArgument("event name may only contain A-Z, a-z, 0-9, _ . : -")
        }
        guard !name.lowercased().hasPrefix("pushee_") else {
            throw PusheeError.invalidArgument("event names starting with pushee_ are reserved")
        }
    }

    /// At most 20 keys `[A-Za-z0-9_.:-]{1,64}`; strings at most 256 characters; numbers finite.
    public static func validateEventProperties(_ properties: [String: PusheeEventProperty]) throws {
        guard properties.count <= maxEventProperties else {
            throw PusheeError.invalidArgument("an event has at most \(maxEventProperties) properties")
        }
        for (key, value) in properties {
            guard (1...eventPropertyKeyMaxLength).contains(key.unicodeScalars.count),
                  key.unicodeScalars.allSatisfy({ eventIdentifierCharacters.contains($0) }) else {
                throw PusheeError.invalidArgument("event property keys must be 1 to \(eventPropertyKeyMaxLength) characters from A-Z, a-z, 0-9, _ . : -")
            }
            switch value {
            case let .string(string):
                guard string.unicodeScalars.count <= eventPropertyStringMaxLength else {
                    throw PusheeError.invalidArgument("event property strings must be at most \(eventPropertyStringMaxLength) characters")
                }
            case let .double(double):
                guard double.isFinite else { throw PusheeError.invalidArgument("event property numbers must be finite") }
            case .int, .bool, .null:
                break
            }
        }
    }

    /// Converts untyped properties, rejecting nested objects, arrays and other types.
    public static func eventProperties(from untyped: [String: Any]) throws -> [String: PusheeEventProperty] {
        var properties: [String: PusheeEventProperty] = [:]
        for (key, value) in untyped {
            guard let property = PusheeEventProperty(any: value) else {
                throw PusheeError.invalidArgument("event property values must be a string, number, boolean or null (no nested objects or arrays)")
            }
            properties[key] = property
        }
        try validateEventProperties(properties)
        return properties
    }

    /// A finite number with an absolute value of at most 1e9.
    public static func validateEventValue(_ value: Double) throws {
        guard value.isFinite, abs(value) <= eventValueMaxMagnitude else {
            throw PusheeError.invalidArgument("event value must be a finite number between -1e9 and 1e9")
        }
    }
}
