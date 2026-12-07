import Foundation

/// Any JSON value, for the free-form `data` object of an inbox message.
public enum PusheeInboxValue: Hashable, Sendable, Codable {
    case string(String)
    case int(Int)
    case double(Double)
    case bool(Bool)
    case object([String: PusheeInboxValue])
    case array([PusheeInboxValue])
    case null

    /// Converts a `JSONSerialization` value. Unknown types become `.null`.
    public init(any value: Any) {
        switch value {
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
        case let object as [String: Any]:
            self = .object(object.mapValues(PusheeInboxValue.init(any:)))
        case let array as [Any]:
            self = .array(array.map(PusheeInboxValue.init(any:)))
        default:
            self = .null
        }
    }

    /// The value as a `JSONSerialization`-compatible object.
    public var anyValue: Any {
        switch self {
        case let .string(value): return value
        case let .int(value): return value
        case let .double(value): return value
        case let .bool(value): return value
        case let .object(value): return value.mapValues(\.anyValue)
        case let .array(value): return value.map(\.anyValue)
        case .null: return NSNull()
        }
    }

    /// The string, when this is a string.
    public var stringValue: String? {
        if case let .string(value) = self { return value }
        return nil
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() { self = .null }
        else if let value = try? container.decode(Bool.self) { self = .bool(value) }
        else if let value = try? container.decode(Int.self) { self = .int(value) }
        else if let value = try? container.decode(Double.self) { self = .double(value) }
        else if let value = try? container.decode(String.self) { self = .string(value) }
        else if let value = try? container.decode([PusheeInboxValue].self) { self = .array(value) }
        else { self = .object(try container.decode([String: PusheeInboxValue].self)) }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case let .string(value): try container.encode(value)
        case let .int(value): try container.encode(value)
        case let .double(value): try container.encode(value)
        case let .bool(value): try container.encode(value)
        case let .object(value): try container.encode(value)
        case let .array(value): try container.encode(value)
        case .null: try container.encodeNil()
        }
    }
}

/// One Message Center (inbox) message, as `GET /api/v1/sdk/devices/{id}/inbox` returns it.
public struct PusheeInboxMessage: Identifiable, Hashable, Sendable {
    /// The inbox message id (lowercase ULID). Use it for `markRead` / `markUnread` / `delete`.
    public let id: String
    /// The Pushee notification id (the same id as in the push payload).
    public let notificationId: String
    /// Rendered for this recipient (localization and merge tags applied).
    public let title: String
    public let body: String?
    /// An https image URL, when the notification has one.
    public let imageURL: URL?
    /// The notification's `data` object (for example `deep_link`). Nil when it has none.
    public let data: [String: PusheeInboxValue]?
    public let isRead: Bool
    public let readAt: Date?
    public let createdAt: Date

    public init(id: String, notificationId: String, title: String, body: String?, imageURL: URL?, data: [String: PusheeInboxValue]?, isRead: Bool, readAt: Date?, createdAt: Date) {
        self.id = id
        self.notificationId = notificationId
        self.title = title
        self.body = body
        self.imageURL = imageURL
        self.data = data
        self.isRead = isRead
        self.readAt = readAt
        self.createdAt = createdAt
    }

    /// Parses one message object of the wire contract. Unknown fields are ignored. Returns nil when a
    /// required field (`id`, `notification`, `title`, `read`, `created_at`) is missing or malformed.
    public init?(json: [String: Any]) {
        guard let id = json["id"] as? String, !id.isEmpty,
              let notification = json["notification"] as? String,
              let title = json["title"] as? String,
              let created = (json["created_at"] as? String).flatMap(PusheeInboxMessage.parseDate)
        else { return nil }
        self.id = id
        self.notificationId = notification
        self.title = title
        self.body = json["body"] as? String
        if let string = json["image_url"] as? String, let url = URL(string: string), url.scheme?.lowercased() == "https" {
            self.imageURL = url
        } else {
            self.imageURL = nil
        }
        if let data = json["data"] as? [String: Any] {
            self.data = data.mapValues(PusheeInboxValue.init(any:))
        } else {
            self.data = nil
        }
        self.isRead = (json["read"] as? Bool) ?? false
        self.readAt = (json["read_at"] as? String).flatMap(PusheeInboxMessage.parseDate)
        self.createdAt = created
    }

    /// A copy with the read state changed (used for optimistic updates).
    public func withRead(_ read: Bool, at date: Date? = nil) -> PusheeInboxMessage {
        PusheeInboxMessage(
            id: id, notificationId: notificationId, title: title, body: body, imageURL: imageURL, data: data,
            isRead: read, readAt: read ? (readAt ?? date ?? Date()) : nil, createdAt: createdAt
        )
    }

    /// `data["deep_link"]` when it is a string.
    public var deepLink: String? { data?["deep_link"]?.stringValue }

    /// ISO 8601, with or without fractional seconds.
    static func parseDate(_ string: String) -> Date? {
        let plain = ISO8601DateFormatter()
        if let date = plain.date(from: string) { return date }
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return fractional.date(from: string)
    }
}

/// One page of `GET /api/v1/sdk/devices/{id}/inbox`.
public struct PusheeInboxPage: Hashable, Sendable {
    /// Newest first.
    public let messages: [PusheeInboxMessage]
    /// Pass to the next `list` call; nil on the last page.
    public let nextCursor: String?
    /// Unread messages in the whole inbox (not only this page).
    public let unreadCount: Int

    public init(messages: [PusheeInboxMessage], nextCursor: String?, unreadCount: Int) {
        self.messages = messages
        self.nextCursor = nextCursor
        self.unreadCount = unreadCount
    }
}

public enum PusheeInboxLimits {
    public static let defaultPageSize = 20
    public static let maxPageSize = 50
}

// MARK: Routes

extension PusheeAPIClient {
    private func inboxPath(_ subscriberId: String, _ suffix: String = "") -> String {
        "/api/v1/sdk/devices/\(Self.pathComponent(subscriberId))/inbox\(suffix)"
    }

    /// `GET /api/v1/sdk/devices/{id}/inbox?limit=&cursor=&unread=1`.
    public func inboxList(subscriberId: String, deviceSecret: String, limit: Int?, cursor: String?, unreadOnly: Bool) async throws -> PusheeInboxPage {
        var items: [URLQueryItem] = []
        if let limit {
            guard (1...PusheeInboxLimits.maxPageSize).contains(limit) else {
                throw PusheeError.invalidArgument("limit must be 1 to \(PusheeInboxLimits.maxPageSize)")
            }
            items.append(URLQueryItem(name: "limit", value: String(limit)))
        }
        if let cursor, !cursor.isEmpty { items.append(URLQueryItem(name: "cursor", value: cursor)) }
        if unreadOnly { items.append(URLQueryItem(name: "unread", value: "1")) }
        var components = URLComponents()
        components.queryItems = items.isEmpty ? nil : items
        // `+` is legal in a query but read as a space by many servers; encode it for opaque cursors.
        let query = (components.percentEncodedQuery ?? "").replacingOccurrences(of: "+", with: "%2B")
        let path = inboxPath(subscriberId) + (query.isEmpty ? "" : "?" + query)
        let response = try await send(method: "GET", path: path, body: nil, deviceSecret: deviceSecret)
        try Self.check(response, expected: [200])
        guard let json = Self.jsonObject(response.body), let data = json["data"] as? [Any] else {
            throw PusheeError.invalidResponse
        }
        let messages = data.compactMap { ($0 as? [String: Any]).flatMap(PusheeInboxMessage.init(json:)) }
        let next = json["next_cursor"] as? String
        return PusheeInboxPage(
            messages: messages,
            nextCursor: (next?.isEmpty ?? true) ? nil : next,
            unreadCount: max(0, (json["unread_count"] as? Int) ?? 0)
        )
    }

    /// `GET /api/v1/sdk/devices/{id}/inbox/unread-count`.
    public func inboxUnreadCount(subscriberId: String, deviceSecret: String) async throws -> Int {
        let response = try await send(method: "GET", path: inboxPath(subscriberId, "/unread-count"), body: nil, deviceSecret: deviceSecret)
        try Self.check(response, expected: [200])
        guard let count = Self.jsonObject(response.body)?["unread_count"] as? Int else { throw PusheeError.invalidResponse }
        return max(0, count)
    }

    /// `POST /api/v1/sdk/devices/{id}/inbox/{message}/read` or `/unread`. Returns the updated message.
    public func inboxSetRead(subscriberId: String, deviceSecret: String, messageId: String, read: Bool) async throws -> PusheeInboxMessage {
        let suffix = "/\(Self.pathComponent(messageId))/\(read ? "read" : "unread")"
        let response = try await send(method: "POST", path: inboxPath(subscriberId, suffix), body: nil, deviceSecret: deviceSecret)
        try Self.check(response, expected: [200])
        guard let json = Self.jsonObject(response.body), let message = PusheeInboxMessage(json: json) else {
            throw PusheeError.invalidResponse
        }
        return message
    }

    /// `POST /api/v1/sdk/devices/{id}/inbox/read-all`. Returns the new unread count (0).
    public func inboxMarkAllRead(subscriberId: String, deviceSecret: String) async throws -> Int {
        let response = try await send(method: "POST", path: inboxPath(subscriberId, "/read-all"), body: nil, deviceSecret: deviceSecret)
        try Self.check(response, expected: [200])
        return max(0, (Self.jsonObject(response.body)?["unread_count"] as? Int) ?? 0)
    }

    /// `DELETE /api/v1/sdk/devices/{id}/inbox/{message}`. A 404 (unknown or already deleted) counts as success.
    public func inboxDelete(subscriberId: String, deviceSecret: String, messageId: String) async throws {
        let response = try await send(
            method: "DELETE",
            path: inboxPath(subscriberId, "/\(Self.pathComponent(messageId))"),
            body: nil,
            deviceSecret: deviceSecret
        )
        try Self.check(response, expected: [200, 204, 404])
    }
}
