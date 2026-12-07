import Foundation

/// An event waiting to be sent.
public struct PendingEvent: Codable, Equatable, Sendable {
    public let notificationId: String
    public let type: PusheeEventType
    public let action: String?
    public let createdAt: Date

    public init(notificationId: String, type: PusheeEventType, action: String?, createdAt: Date) {
        self.notificationId = notificationId
        self.type = type
        self.action = action
        self.createdAt = createdAt
    }

    func isSameEvent(as other: PendingEvent) -> Bool {
        notificationId == other.notificationId && type == other.type && action == other.action
    }
}

/// A small persisted queue of events (contract rule 15: queue briefly, send when the network is back, drop
/// after a short time). Lives in the App Group defaults when one is configured, so events the Notification
/// Service Extension could not send are flushed by the app later.
public struct EventQueueStore: Sendable {
    public static let storageKey = "io.pushee.events"

    public let store: KeyValueStore
    /// Events older than this are dropped (there is no point in a `received` days later).
    public let maxAge: TimeInterval
    /// The oldest events are dropped beyond this count.
    public let maxCount: Int

    public init(store: KeyValueStore, maxAge: TimeInterval = 6 * 3600, maxCount: Int = 200) {
        self.store = store
        self.maxAge = maxAge
        self.maxCount = maxCount
    }

    public func load(now: Date) -> [PendingEvent] {
        let events = store.decode([PendingEvent].self, forKey: Self.storageKey) ?? []
        return events.filter { now.timeIntervalSince($0.createdAt) <= maxAge && $0.createdAt <= now.addingTimeInterval(300) }
    }

    public func save(_ events: [PendingEvent]) {
        store.encode(events.isEmpty ? nil : Array(events.suffix(maxCount)), forKey: Self.storageKey)
    }

    /// Adds an event unless the same event is already queued. Returns false for a duplicate.
    @discardableResult
    public func append(_ event: PendingEvent, now: Date) -> Bool {
        var events = load(now: now)
        if events.contains(where: { $0.isSameEvent(as: event) }) { return false }
        events.append(event)
        save(events)
        return true
    }

    /// Removes the given events (by identity), keeping anything appended meanwhile.
    public func remove(_ sent: [PendingEvent], now: Date) {
        let remaining = load(now: now).filter { event in !sent.contains(event) }
        save(remaining)
    }
}
