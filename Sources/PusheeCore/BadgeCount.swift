import Foundation

/// The app's badge count, kept in the key-value store shared with the Notification Service Extension
/// (the App Group). A push with the badge option `increment` carries `pushee.badge_increment`; the
/// extension adds it to this count (never below 0) and sets the notification's badge. `set` and
/// `clear` arrive as `aps.badge`, which the extension records as the new count. The app resets the
/// count when it clears the badge (`Pushee.setBadgeCount(0)`).
public enum PusheeBadgeCount {
    public static let storageKey = "pushee.badgeCount"

    public static func current(in store: KeyValueStore) -> Int {
        store.decode(Int.self, forKey: storageKey) ?? 0
    }

    public static func set(_ count: Int, in store: KeyValueStore) {
        store.encode(max(0, count), forKey: storageKey)
    }

    /// Adds `increment` (may be negative) and returns the new count, never below 0.
    @discardableResult
    public static func add(_ increment: Int, in store: KeyValueStore) -> Int {
        let (sum, overflow) = current(in: store).addingReportingOverflow(increment)
        let count = overflow ? (increment > 0 ? Int.max : 0) : max(0, sum)
        set(count, in: store)
        return count
    }

    /// The badge a push asks for: `pushee.badge_increment` applied to the stored count, else `aps.badge`
    /// recorded as the count. Nil when the push says nothing about the badge.
    public static func apply(userInfo: [AnyHashable: Any], in store: KeyValueStore) -> Int? {
        let pushee = userInfo["pushee"] as? [String: Any]
        if let increment = integer(pushee?["badge_increment"]) {
            return add(increment, in: store)
        }
        let aps = userInfo["aps"] as? [String: Any]
        if let badge = integer(aps?["badge"]) {
            set(badge, in: store)
            return max(0, badge)
        }
        return nil
    }

    private static func integer(_ value: Any?) -> Int? {
        if let int = value as? Int { return int }
        if let number = value as? NSNumber { return number.intValue }
        if let string = value as? String { return Int(string) }
        return nil
    }
}
