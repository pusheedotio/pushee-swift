import Foundation
import PusheeCore

/// What a button of an in-app message does. Every action also closes the message.
public enum PusheeInAppAction: Equatable, Sendable {
    case dismiss
    /// An `http`/`https` URL, opened outside the app.
    case openURL(URL)
    /// A URL for the app's own URL handling (any scheme except `javascript`, `data`, `file`).
    case deepLink(URL)
    /// Asks for notification permission (`Pushee.requestPermission()`).
    case requestPushPermission
    /// Sets a tag through the tags endpoint.
    case setTag(key: String, value: TagValue)
    /// Reported locally as an `event` trigger (`inAppMessages.triggerEvent(name)`).
    case trackEvent(name: String)
}

/// A button tap on an in-app message, passed to the click listener before the SDK performs the action.
public struct PusheeInAppClick: Equatable, Sendable {
    public let messageId: String
    public let buttonId: String
    public let action: PusheeInAppAction
}

/// One message of `GET /api/v1/sdk/devices/{id}/in-app-messages`, already checked to be displayable.
struct InAppMessage: Equatable, Sendable {
    let id: String
    let priority: Int
    let triggers: [InAppCondition]
    let frequency: InAppFrequency
    let startsAt: Date?
    let endsAt: Date?
    let content: InAppContent
    /// What the server knows: impressions this device reported, and the last one.
    let serverShownCount: Int
    let serverLastShownAt: Date?
}

enum InAppTriggerOp: String, Sendable {
    case eq, neq, gt, lt, exists
}

enum InAppCondition: Equatable, Sendable {
    case sessionStart
    case event(name: String)
    case trigger(key: String, op: InAppTriggerOp, value: TagValue?)
    case sessionTime(seconds: Int)
}

struct InAppFrequency: Equatable, Sendable {
    enum Kind: String, Sendable {
        case once
        case everySession = "every_session"
        case interval
    }

    let kind: Kind
    let hours: Int?
    let maxTimes: Int?
}

enum InAppLayout: String, Sendable {
    case modal
    case bannerTop = "banner_top"
    case bannerBottom = "banner_bottom"
    case fullscreen
    case card

    var isBanner: Bool { self == .bannerTop || self == .bannerBottom }
}

/// An RGBA color, components 0...1.
struct InAppColor: Equatable, Sendable {
    let red: Double
    let green: Double
    let blue: Double
    let alpha: Double

    /// `#RRGGBB` or `#RRGGBBAA`.
    init?(hex: String) {
        guard hex.hasPrefix("#") else { return nil }
        let digits = hex.dropFirst()
        guard digits.count == 6 || digits.count == 8, let value = UInt64(digits, radix: 16) else { return nil }
        let rgba = digits.count == 6 ? (value << 8) | 0xFF : value
        red = Double((rgba >> 24) & 0xFF) / 255
        green = Double((rgba >> 16) & 0xFF) / 255
        blue = Double((rgba >> 8) & 0xFF) / 255
        alpha = Double(rgba & 0xFF) / 255
    }
}

struct InAppColors: Equatable, Sendable {
    var background = InAppColor(hex: "#FFFFFF")!
    var text = InAppColor(hex: "#111827")!
    var buttonBackground = InAppColor(hex: "#4F46E5")!
    var buttonText = InAppColor(hex: "#FFFFFF")!
    var overlay = InAppColor(hex: "#00000080")!

    static let `default` = InAppColors()
}

struct InAppButton: Equatable, Sendable {
    enum Style: String, Sendable {
        case primary, secondary
    }

    let id: String
    let label: String
    let style: Style
    let action: PusheeInAppAction
}

struct InAppContent: Equatable, Sendable {
    let layout: InAppLayout
    let title: String?
    let body: String?
    let imageURL: URL?
    let colors: InAppColors
    /// Nil: `colors` in dark mode too.
    let darkColors: InAppColors?
    let buttons: [InAppButton]
    let closeButton: Bool
    let dismissAfterSeconds: Int?
}

/// Lenient reading of the list: a message with an unknown layout, trigger, frequency or action type (or
/// otherwise unreadable) is skipped, the rest of the list stays usable (newer servers may add kinds).
enum InAppMessageDecoder {
    /// Nil when the body is not a `{"messages": [...]}` object at all.
    static func decodeList(_ data: Data) -> [InAppMessage]? {
        guard let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let list = json["messages"] as? [Any] else { return nil }
        return list.compactMap { ($0 as? [String: Any]).flatMap(message) }
    }

    static func message(_ json: [String: Any]) -> InAppMessage? {
        guard let id = string(json["id"]),
              let rawTriggers = json["triggers"] as? [Any],
              let frequency = (json["frequency"] as? [String: Any]).flatMap(frequency),
              let content = (json["content"] as? [String: Any]).flatMap(content) else { return nil }
        var triggers: [InAppCondition] = []
        for raw in rawTriggers {
            guard let condition = (raw as? [String: Any]).flatMap(condition) else { return nil }
            triggers.append(condition)
        }
        // A date that is present but unreadable must not widen the window: skip the message.
        guard let startsAt = optionalDate(json["starts_at"]), let endsAt = optionalDate(json["ends_at"]) else { return nil }
        let state = json["state"] as? [String: Any]
        guard let lastShown = optionalDate(state?["last_shown_at"]) else { return nil }
        return InAppMessage(
            id: id,
            priority: int(json["priority"]) ?? 0,
            triggers: triggers,
            frequency: frequency,
            startsAt: startsAt,
            endsAt: endsAt,
            content: content,
            serverShownCount: max(0, int(state?["shown_count"]) ?? 0),
            serverLastShownAt: lastShown
        )
    }

    static func condition(_ json: [String: Any]) -> InAppCondition? {
        switch json["type"] as? String {
        case "session_start":
            return .sessionStart
        case "event":
            guard let name = string(json["name"]) else { return nil }
            return .event(name: name)
        case "trigger":
            guard let key = string(json["key"]), let op = (json["op"] as? String).flatMap(InAppTriggerOp.init(rawValue:)) else { return nil }
            if op == .exists { return .trigger(key: key, op: op, value: nil) }
            guard let value = tagValue(json["value"]) else { return nil }
            return .trigger(key: key, op: op, value: value)
        case "session_time":
            guard let seconds = int(json["seconds"]), seconds >= 0 else { return nil }
            return .sessionTime(seconds: seconds)
        default:
            return nil
        }
    }

    static func frequency(_ json: [String: Any]) -> InAppFrequency? {
        guard let kind = (json["type"] as? String).flatMap(InAppFrequency.Kind.init(rawValue:)) else { return nil }
        let hours = int(json["hours"])
        if kind == .interval, (hours ?? 0) < 1 { return nil }
        return InAppFrequency(kind: kind, hours: hours, maxTimes: int(json["max_times"]).flatMap { $0 >= 1 ? $0 : nil })
    }

    static func content(_ json: [String: Any]) -> InAppContent? {
        guard let layout = (json["layout"] as? String).flatMap(InAppLayout.init(rawValue:)) else { return nil }
        var buttons: [InAppButton] = []
        for raw in json["buttons"] as? [Any] ?? [] {
            guard let button = (raw as? [String: Any]).flatMap(button) else { return nil }
            buttons.append(button)
        }
        let title = string(json["title"])
        let body = string(json["body"])
        let imageURL = string(json["image_url"]).flatMap(URL.init(string:)).flatMap { $0.scheme?.lowercased() == "https" ? $0 : nil }
        guard title != nil || body != nil || imageURL != nil else { return nil }
        let dismissAfter = int(json["dismiss_after_seconds"]).flatMap { $0 >= 1 ? $0 : nil }
        return InAppContent(
            layout: layout,
            title: title,
            body: body,
            imageURL: imageURL,
            colors: colors(json["colors"]) ?? .default,
            darkColors: colors(json["dark_colors"]),
            buttons: Array(buttons.prefix(3)),
            closeButton: json["close_button"] as? Bool ?? true,
            dismissAfterSeconds: dismissAfter
        )
    }

    static func button(_ json: [String: Any]) -> InAppButton? {
        guard let id = string(json["id"]), let label = string(json["label"]),
              let action = (json["action"] as? [String: Any]).flatMap(action) else { return nil }
        let style = (json["style"] as? String).flatMap(InAppButton.Style.init(rawValue:)) ?? .primary
        return InAppButton(id: id, label: label, style: style, action: action)
    }

    static func action(_ json: [String: Any]) -> PusheeInAppAction? {
        switch json["type"] as? String {
        case "dismiss":
            return .dismiss
        case "open_url":
            guard let url = string(json["url"]).flatMap(URL.init(string:)),
                  let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http" else { return nil }
            return .openURL(url)
        case "deep_link":
            guard let url = string(json["url"]).flatMap(URL.init(string:)),
                  let scheme = url.scheme?.lowercased(), !["javascript", "data", "file"].contains(scheme) else { return nil }
            return .deepLink(url)
        case "request_push_permission":
            return .requestPushPermission
        case "set_tag":
            guard let key = string(json["key"]), let value = tagValue(json["value"]) else { return nil }
            return .setTag(key: key, value: value)
        case "track_event":
            guard let name = string(json["name"]) else { return nil }
            return .trackEvent(name: name)
        default:
            return nil
        }
    }

    static func colors(_ raw: Any?) -> InAppColors? {
        guard let json = raw as? [String: Any] else { return nil }
        var colors = InAppColors.default
        func read(_ key: String, _ target: inout InAppColor) {
            if let color = (json[key] as? String).flatMap(InAppColor.init(hex:)) { target = color }
        }
        read("background", &colors.background)
        read("text", &colors.text)
        read("button_background", &colors.buttonBackground)
        read("button_text", &colors.buttonText)
        read("overlay", &colors.overlay)
        return colors
    }

    // MARK: JSON helpers

    private static func string(_ raw: Any?) -> String? {
        guard let value = raw as? String, !value.isEmpty else { return nil }
        return value
    }

    private static func int(_ raw: Any?) -> Int? {
        guard let number = raw as? NSNumber, !isBool(number) else { return nil }
        let double = number.doubleValue
        guard double.isFinite, double == double.rounded(), abs(double) < 1e15 else { return nil }
        return Int(double)
    }

    /// A trigger or tag value: string, number or boolean.
    static func tagValue(_ raw: Any?) -> TagValue? {
        if let string = raw as? String { return .string(string) }
        guard let number = raw as? NSNumber else { return nil }
        if isBool(number) { return .bool(number.boolValue) }
        let double = number.doubleValue
        guard double.isFinite else { return nil }
        if double == double.rounded(), abs(double) < 1e15 { return .int(Int(double)) }
        return .double(double)
    }

    private static func isBool(_ number: NSNumber) -> Bool {
        CFGetTypeID(number) == CFBooleanGetTypeID()
    }

    /// `.some(nil)` for null or absent, `.some(date)` for a readable timestamp, `nil` for anything else.
    private static func optionalDate(_ raw: Any?) -> Date?? {
        guard let raw, !(raw is NSNull) else { return .some(nil) }
        guard let string = raw as? String, let date = parseDate(string) else { return nil }
        return .some(date)
    }

    static func parseDate(_ string: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: string) { return date }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: string)
    }
}
