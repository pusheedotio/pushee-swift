import Foundation

/// An action button from `pushee.actions`.
public struct PusheeAction: Codable, Equatable, Hashable, Sendable {
    public let id: String
    public let title: String

    public init(id: String, title: String) {
        self.id = id
        self.title = title
    }
}

/// A push as Pushee sent it, parsed from the APNs `userInfo`.
public struct PusheeNotification: Equatable, Sendable {
    /// The Pushee notification id (`pushee.id`). Nil for a push that was not sent by Pushee.
    public let id: String?
    public let title: String?
    public let body: String?
    /// `pushee.image`, https only.
    public let imageURL: URL?
    /// `pushee.actions`, at most 3.
    public let actions: [PusheeAction]
    /// The customer's `data` keys (top-level keys other than `aps` and `pushee`), as strings.
    public let data: [String: String]
    /// The launch URL (`pushee.url`), nil when absent or not safe to open (see `PusheeLaunchURL`).
    /// Opened on a tap of the notification body unless `PusheeOptions.opensLaunchURL` is false.
    public let launchURL: URL?
    /// A silent (background) push: `aps` has `content-available: 1` and no alert or sound. Nothing is
    /// shown; it reaches the received listeners through `Pushee.handleBackgroundNotification(userInfo:)`.
    public let isSilent: Bool

    public var isPusheeNotification: Bool { id != nil }

    public init(
        id: String?,
        title: String?,
        body: String?,
        imageURL: URL?,
        actions: [PusheeAction],
        data: [String: String],
        launchURL: URL? = nil,
        isSilent: Bool = false
    ) {
        self.id = id
        self.title = title
        self.body = body
        self.imageURL = imageURL
        self.actions = actions
        self.data = data
        self.launchURL = launchURL
        self.isSilent = isSilent
    }

    public init(userInfo: [AnyHashable: Any]) {
        let aps = userInfo["aps"] as? [String: Any]
        var title: String?
        var body: String?
        if let alert = aps?["alert"] as? [String: Any] {
            title = alert["title"] as? String
            body = alert["body"] as? String
        } else if let alert = aps?["alert"] as? String {
            body = alert
        }
        let pushee = userInfo["pushee"] as? [String: Any]
        let id = (pushee?["id"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        var imageURL: URL?
        if let image = pushee?["image"] as? String, let url = URL(string: image), url.scheme?.lowercased() == "https" {
            imageURL = url
        }
        var actions: [PusheeAction] = []
        if let list = pushee?["actions"] as? [[String: Any]] {
            for item in list {
                if let actionId = item["id"] as? String, let actionTitle = item["title"] as? String, !actionId.isEmpty {
                    actions.append(PusheeAction(id: actionId, title: actionTitle))
                }
            }
        }
        var data: [String: String] = [:]
        for (key, value) in userInfo {
            guard let key = key as? String, key != "aps", !key.lowercased().hasPrefix("pushee") else { continue }
            if let string = value as? String { data[key] = string } else { data[key] = "\(value)" }
        }
        let contentAvailable = (aps?["content-available"] as? NSNumber)?.intValue == 1
        let isSilent = contentAvailable && aps?["alert"] == nil && aps?["sound"] == nil
        self.init(
            id: id,
            title: title,
            body: body,
            imageURL: imageURL,
            actions: Array(actions.prefix(3)),
            data: data,
            launchURL: PusheeLaunchURL.safeURL(pushee?["url"] as? String),
            isSilent: isSilent
        )
    }
}

/// The safety filter for `pushee.url`.
public enum PusheeLaunchURL {
    /// Schemes that are never opened: they run code or read local data instead of navigating.
    static let refusedSchemes: Set<String> = ["javascript", "vbscript", "data", "file", "about", "blob"]

    /// The URL when it is safe to hand to the system: absolute, with a scheme that is not refused, and with
    /// a host for `http`/`https`. Nil for anything else (empty, unparsable, relative, refused).
    public static func safeURL(_ string: String?) -> URL? {
        guard let trimmed = string?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty,
              let url = URL(string: trimmed), let scheme = url.scheme?.lowercased(), !scheme.isEmpty,
              !refusedSchemes.contains(scheme) else { return nil }
        if scheme == "http" || scheme == "https" {
            guard let host = url.host, !host.isEmpty else { return nil }
        }
        return url
    }
}

/// The user opened a push: tapped it (`actionId == nil`) or tapped one of its action buttons.
public struct PusheeNotificationOpen: Equatable, Sendable {
    public let notification: PusheeNotification
    /// The id of the action button that was tapped, or nil for a tap on the notification itself.
    public let actionId: String?
    /// The notification's launch URL (`notification.launchURL`).
    public var launchURL: URL? { notification.launchURL }

    public init(notification: PusheeNotification, actionId: String?) {
        self.notification = notification
        self.actionId = actionId
    }
}

public enum PushToken {
    /// The APNs device token as lowercase hex of its bytes (contract rule 8).
    public static func hex(_ deviceToken: Data) -> String {
        deviceToken.map { String(format: "%02x", $0) }.joined()
    }
}
