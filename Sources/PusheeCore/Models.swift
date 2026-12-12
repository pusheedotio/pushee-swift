import Foundation

public enum PusheeSDK {
    /// Sent as `sdk_version`. At most 32 characters from `[0-9A-Za-z.+_-]`.
    public static let version = "1.3.0"
}

/// The APNs host the server should use for this build (`apns_environment`).
public enum APNsEnvironment: String, Codable, Sendable {
    case sandbox
    case production
}

/// A tag value. The server stores numbers and booleans as strings (`7` becomes `"7"`).
public enum TagValue: Equatable, Sendable, Codable, ExpressibleByStringLiteral, ExpressibleByIntegerLiteral,
    ExpressibleByFloatLiteral, ExpressibleByBooleanLiteral {
    case string(String)
    case int(Int)
    case double(Double)
    case bool(Bool)

    public init(stringLiteral value: String) { self = .string(value) }
    public init(integerLiteral value: Int) { self = .int(value) }
    public init(floatLiteral value: Double) { self = .double(value) }
    public init(booleanLiteral value: Bool) { self = .bool(value) }

    var jsonValue: Any {
        switch self {
        case let .string(value): return value
        case let .int(value): return value
        case let .double(value): return value
        case let .bool(value): return value
        }
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let value = try? container.decode(Bool.self) { self = .bool(value) }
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
        }
    }
}

/// `identity` in the registration answer.
public struct IdentityRequirement: Equatable, Sendable, Codable {
    /// The project requires identity verification.
    public let required: Bool
    /// This device's external id is proven with a hash of the project's current identity secret.
    public let verified: Bool

    public init(required: Bool, verified: Bool) {
        self.required = required
        self.verified = verified
    }
}

/// The answer of `POST /api/v1/sdk/devices`.
public struct RegistrationResult: Equatable, Sendable {
    /// The subscriber id.
    public let id: String
    public let identity: IdentityRequirement
    /// `true` for 201 (a new subscriber), `false` for 200 (a known device or a token rotation).
    public let created: Bool
}

/// The answer of `PUT /api/v1/sdk/devices/{id}/identity`.
public struct IdentityResult: Equatable, Sendable {
    public let subscriberId: String
    public let externalId: String?
    public let identityVerified: Bool
}

/// The answer of `PUT /api/v1/sdk/devices/{id}/tags`.
public struct TagUpdateResult: Equatable, Sendable {
    /// The device's complete tag set after the update.
    public let tags: [String: String]
    /// Keys whose value did not fit the type the project declared for them (`rejected_tags`). The server
    /// left them out and applied the other tags. Empty when nothing was left out.
    public let rejectedTags: [String]
}

/// Event types of `POST /api/v1/sdk/devices/{id}/in-app-messages/{message}/events`.
public enum PusheeInAppEventType: String, Codable, Sendable, CaseIterable {
    case impression
    case click
    case dismiss
}

/// The answer of `GET /api/v1/sdk/devices/{id}/in-app-messages`.
public enum InAppMessagesFetch: Equatable, Sendable {
    /// `200`: the raw JSON body and its `ETag`.
    case modified(body: Data, etag: String?)
    /// `304 Not Modified`: keep the cached list.
    case notModified
}

/// Event types of `POST /api/v1/sdk/events`.
public enum PusheeEventType: String, Codable, Sendable, CaseIterable {
    case received
    case opened
    case clicked
}

/// Body of `POST /api/v1/sdk/devices`.
public struct RegistrationRequest: Equatable, Sendable {
    public var deviceSecret: String
    public var platform: String
    public var appIdentifier: String
    public var token: String
    public var deviceId: String?
    public var sdkVersion: String?
    public var apnsEnvironment: APNsEnvironment?
    public var notificationsEnabled: Bool?
    public var timezone: String?
    public var language: String?
    public var country: String?
    /// The host app's version (`CFBundleShortVersionString`). Not sent when empty or not
    /// `[0-9A-Za-z.+_-]{1,32}`.
    public var appVersion: String?
    /// The OS version, e.g. `17.4.1`. Not sent when empty or not `[0-9A-Za-z.+_-]{1,32}`.
    public var osVersion: String?
    /// The machine identifier, e.g. `iPhone15,2`. Not sent when empty or not `[0-9A-Za-z .,+_()-]{1,64}`.
    public var deviceModel: String?

    public init(
        deviceSecret: String,
        platform: String = "ios",
        appIdentifier: String,
        token: String,
        deviceId: String? = nil,
        sdkVersion: String? = PusheeSDK.version,
        apnsEnvironment: APNsEnvironment? = nil,
        notificationsEnabled: Bool? = nil,
        timezone: String? = nil,
        language: String? = nil,
        country: String? = nil,
        appVersion: String? = nil,
        osVersion: String? = nil,
        deviceModel: String? = nil
    ) {
        self.deviceSecret = deviceSecret
        self.platform = platform
        self.appIdentifier = appIdentifier
        self.token = token
        self.deviceId = deviceId
        self.sdkVersion = sdkVersion
        self.apnsEnvironment = apnsEnvironment
        self.notificationsEnabled = notificationsEnabled
        self.timezone = timezone
        self.language = language
        self.country = country
        self.appVersion = appVersion
        self.osVersion = osVersion
        self.deviceModel = deviceModel
    }

    /// The JSON object. Optional fields that are nil are omitted (an omitted field keeps the stored value).
    public var jsonObject: [String: Any] {
        var body: [String: Any] = [
            "device_secret": deviceSecret,
            "platform": platform,
            "app_identifier": appIdentifier,
            "token": token,
        ]
        if let deviceId { body["device_id"] = deviceId }
        if let sdkVersion { body["sdk_version"] = sdkVersion }
        if let apnsEnvironment { body["apns_environment"] = apnsEnvironment.rawValue }
        if let notificationsEnabled { body["notifications_enabled"] = notificationsEnabled }
        if let timezone, !timezone.isEmpty { body["timezone"] = timezone }
        if let language, !language.isEmpty { body["language"] = language }
        if let country, !country.isEmpty { body["country"] = country }
        // An invalid value would fail the whole registration with 422, so it is left out instead.
        if let appVersion = PusheeValidation.sanitizedVersion(appVersion) { body["app_version"] = appVersion }
        if let osVersion = PusheeValidation.sanitizedVersion(osVersion) { body["os_version"] = osVersion }
        if let deviceModel = PusheeValidation.sanitizedDeviceModel(deviceModel) { body["device_model"] = deviceModel }
        return body
    }
}
