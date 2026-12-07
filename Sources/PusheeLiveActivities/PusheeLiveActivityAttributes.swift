import Foundation
#if canImport(ActivityKit) && os(iOS)
import ActivityKit
#endif

/// What Pushee puts into the attributes of an activity it starts with a push-to-start push:
/// `"pushee": {"activity_id": "<id>"}`. The SDK reads it to register the new activity's update token under the
/// id the server chose.
public struct PusheeLiveActivityAttributeData: Codable, Hashable, Sendable {
    /// The Pushee activity id (`^[A-Za-z0-9._:-]{1,128}$`).
    public var activityId: String

    public init(activityId: String) {
        self.activityId = activityId
    }

    enum CodingKeys: String, CodingKey {
        case activityId = "activity_id"
    }
}

/// Adopt this in your own `ActivityAttributes` type so activities started by Pushee (push-to-start) are
/// registered automatically:
///
/// ```swift
/// struct DeliveryAttributes: ActivityAttributes, PusheeActivityAttributes {
///     struct ContentState: Codable, Hashable { var eta: Date }
///     var orderId: String
///     var pushee: PusheeLiveActivityAttributeData?
/// }
/// ```
///
/// The property must be called `pushee` (it is decoded from the `pushee` key of the attributes JSON) and must
/// be optional: activities your app starts itself do not have it.
public protocol PusheeActivityAttributes {
    var pushee: PusheeLiveActivityAttributeData? { get }
}

/// A ready-made attributes type for apps that do not want their own: free-form `data` for the static
/// attributes and for the content state. Its activity type (the name used in the Pushee API) is
/// `PusheeLiveActivityAttributes`.
public struct PusheeLiveActivityAttributes: PusheeActivityAttributes, Codable, Hashable, Sendable {
    public struct ContentState: Codable, Hashable, Sendable {
        public var data: [String: PusheeJSONValue]

        public init(data: [String: PusheeJSONValue] = [:]) {
            self.data = data
        }

        /// Missing `data` decodes as empty, so a push with `"content-state": {}` is still valid.
        public init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            data = try container.decodeIfPresent([String: PusheeJSONValue].self, forKey: .data) ?? [:]
        }

        enum CodingKeys: String, CodingKey { case data }
    }

    public var data: [String: PusheeJSONValue]
    public var pushee: PusheeLiveActivityAttributeData?

    public init(data: [String: PusheeJSONValue] = [:], pushee: PusheeLiveActivityAttributeData? = nil) {
        self.data = data
        self.pushee = pushee
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        data = try container.decodeIfPresent([String: PusheeJSONValue].self, forKey: .data) ?? [:]
        pushee = try container.decodeIfPresent(PusheeLiveActivityAttributeData.self, forKey: .pushee)
    }

    enum CodingKeys: String, CodingKey { case data, pushee }

    /// The activity type to use in the Pushee API for this attributes type.
    public static let activityType = "PusheeLiveActivityAttributes"
}

#if canImport(ActivityKit) && os(iOS)
@available(iOS 16.1, *)
extension PusheeLiveActivityAttributes: ActivityAttributes {}
#endif
