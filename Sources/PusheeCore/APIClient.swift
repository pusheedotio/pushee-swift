import Foundation

/// How the SDK talks to Pushee.
public struct PusheeEndpoint: Sendable, Equatable {
    /// The Pushee API host.
    static let host = "https://pushee.io"
    /// The public app key (`pk_...`).
    public let appKey: String
    /// Per-request timeout in seconds.
    public var timeout: TimeInterval

    public init(appKey: String, timeout: TimeInterval = 30) {
        self.appKey = appKey
        self.timeout = timeout
    }
}

/// One-to-one client for the SDK routes in `docs/sdk-contract.md`. No retries here: the caller decides.
public struct PusheeAPIClient: Sendable {
    public let endpoint: PusheeEndpoint
    private let transport: HTTPTransport

    public init(endpoint: PusheeEndpoint, transport: HTTPTransport) {
        self.endpoint = endpoint
        self.transport = transport
    }

    // MARK: Routes

    /// `POST /api/v1/sdk/ping`. Returns the project id.
    public func ping() async throws -> String {
        let response = try await send(method: "POST", path: "/api/v1/sdk/ping", body: nil, deviceSecret: nil)
        try Self.check(response, expected: [200])
        guard let json = Self.jsonObject(response.body), let project = json["project"] as? String else {
            throw PusheeError.invalidResponse
        }
        return project
    }

    /// `POST /api/v1/sdk/devices`. The secret goes in the body only.
    public func register(_ request: RegistrationRequest) async throws -> RegistrationResult {
        let response = try await send(method: "POST", path: "/api/v1/sdk/devices", body: request.jsonObject, deviceSecret: nil)
        try Self.check(response, expected: [200, 201])
        guard let json = Self.jsonObject(response.body), let id = json["id"] as? String, !id.isEmpty else {
            throw PusheeError.invalidResponse
        }
        let identity = json["identity"] as? [String: Any]
        return RegistrationResult(
            id: id,
            identity: IdentityRequirement(
                required: identity?["required"] as? Bool ?? false,
                verified: identity?["verified"] as? Bool ?? false
            ),
            created: response.status == 201
        )
    }

    /// `PUT /api/v1/sdk/devices/{id}/identity`. `external_id` is always sent (null clears it);
    /// `identity_hash` only when there is one.
    public func setIdentity(subscriberId: String, deviceSecret: String, externalId: String?, identityHash: String?) async throws -> IdentityResult {
        var body: [String: Any] = ["external_id": externalId.map { $0 as Any } ?? NSNull()]
        if let identityHash, !identityHash.isEmpty { body["identity_hash"] = identityHash }
        let response = try await send(
            method: "PUT",
            path: "/api/v1/sdk/devices/\(Self.pathComponent(subscriberId))/identity",
            body: body,
            deviceSecret: deviceSecret
        )
        try Self.check(response, expected: [200])
        guard let json = Self.jsonObject(response.body), let id = json["id"] as? String else {
            throw PusheeError.invalidResponse
        }
        return IdentityResult(
            subscriberId: id,
            externalId: json["external_id"] as? String,
            identityVerified: json["identity_verified"] as? Bool ?? false
        )
    }

    /// `PUT /api/v1/sdk/devices/{id}/tags`. A nil value removes the tag. Returns the full tag set.
    public func updateTags(subscriberId: String, deviceSecret: String, tags: [String: TagValue?]) async throws -> [String: String] {
        try await updateTagsResult(subscriberId: subscriberId, deviceSecret: deviceSecret, tags: tags).tags
    }

    /// `PUT /api/v1/sdk/devices/{id}/tags`, with the keys the server left out because their value did not fit
    /// the project's declared attribute type (`rejected_tags`, not an error).
    public func updateTagsResult(subscriberId: String, deviceSecret: String, tags: [String: TagValue?]) async throws -> TagUpdateResult {
        var object: [String: Any] = [:]
        for (key, value) in tags { object[key] = value?.jsonValue ?? NSNull() }
        let response = try await send(
            method: "PUT",
            path: "/api/v1/sdk/devices/\(Self.pathComponent(subscriberId))/tags",
            body: ["tags": object],
            deviceSecret: deviceSecret
        )
        try Self.check(response, expected: [200])
        guard let json = Self.jsonObject(response.body), let result = json["tags"] as? [String: Any] else {
            throw PusheeError.invalidResponse
        }
        var tagsOut: [String: String] = [:]
        for (key, value) in result { tagsOut[key] = (value as? String) ?? "\(value)" }
        let rejected = (json["rejected_tags"] as? [Any])?.compactMap { $0 as? String }.filter { !$0.isEmpty } ?? []
        return TagUpdateResult(tags: tagsOut, rejectedTags: rejected)
    }

    /// `PUT /api/v1/sdk/devices/{id}/live-activities/{activity_id}`. Registers or replaces this device's update
    /// token for a Live Activity. `token` is the lowercase hex of `Activity.pushTokenUpdates`.
    public func registerLiveActivity(subscriberId: String, deviceSecret: String, activityId: String, activityType: String, token: String) async throws {
        let response = try await send(
            method: "PUT",
            path: "/api/v1/sdk/devices/\(Self.pathComponent(subscriberId))/live-activities/\(Self.pathComponent(activityId))",
            body: ["activity_type": activityType, "token": token],
            deviceSecret: deviceSecret
        )
        try Self.check(response, expected: [200, 201])
    }

    /// `DELETE /api/v1/sdk/devices/{id}/live-activities/{activity_id}`. 204, also for an unknown activity.
    public func removeLiveActivity(subscriberId: String, deviceSecret: String, activityId: String) async throws {
        let response = try await send(
            method: "DELETE",
            path: "/api/v1/sdk/devices/\(Self.pathComponent(subscriberId))/live-activities/\(Self.pathComponent(activityId))",
            body: nil,
            deviceSecret: deviceSecret
        )
        try Self.check(response, expected: [200, 204])
    }

    /// `PUT /api/v1/sdk/devices/{id}/live-activity-types/{activity_type}/push-to-start`. `token` is the lowercase
    /// hex of `Activity<T>.pushToStartTokenUpdates` (iOS 17.2+).
    public func setPushToStartToken(subscriberId: String, deviceSecret: String, activityType: String, token: String) async throws {
        let response = try await send(
            method: "PUT",
            path: "/api/v1/sdk/devices/\(Self.pathComponent(subscriberId))/live-activity-types/\(Self.pathComponent(activityType))/push-to-start",
            body: ["token": token],
            deviceSecret: deviceSecret
        )
        try Self.check(response, expected: [200, 201])
    }

    /// `DELETE /api/v1/sdk/devices/{id}/live-activity-types/{activity_type}/push-to-start`. 204.
    public func removePushToStartToken(subscriberId: String, deviceSecret: String, activityType: String) async throws {
        let response = try await send(
            method: "DELETE",
            path: "/api/v1/sdk/devices/\(Self.pathComponent(subscriberId))/live-activity-types/\(Self.pathComponent(activityType))/push-to-start",
            body: nil,
            deviceSecret: deviceSecret
        )
        try Self.check(response, expected: [200, 204])
    }

    /// `POST /api/v1/sdk/events`. 204 on success, also for unknown notifications.
    public func sendEvent(subscriberId: String, deviceSecret: String, notificationId: String, type: PusheeEventType, action: String?) async throws {
        var body: [String: Any] = [
            "subscriber": subscriberId,
            "notification": notificationId,
            "type": type.rawValue,
        ]
        if let action, !action.isEmpty { body["action"] = action }
        let response = try await send(method: "POST", path: "/api/v1/sdk/events", body: body, deviceSecret: deviceSecret)
        try Self.check(response, expected: [200, 201, 202, 204])
    }

    /// `POST /api/v1/sdk/devices/{id}/events`: 1 to 50 custom events. Returns `accepted` from the answer
    /// (nil when the body does not carry it). A 422 rejects the whole batch.
    @discardableResult
    public func sendCustomEvents(subscriberId: String, deviceSecret: String, events: [PendingCustomEvent]) async throws -> Int? {
        guard (1...PusheeValidation.maxCustomEventsPerRequest).contains(events.count) else {
            throw PusheeError.invalidArgument("1 to \(PusheeValidation.maxCustomEventsPerRequest) events per request")
        }
        let response = try await send(
            method: "POST",
            path: "/api/v1/sdk/devices/\(Self.pathComponent(subscriberId))/events",
            body: ["events": events.map(\.jsonObject)],
            deviceSecret: deviceSecret
        )
        try Self.check(response, expected: [200, 201, 202, 204])
        return Self.jsonObject(response.body)?["accepted"] as? Int
    }

    /// `GET /api/v1/sdk/devices/{id}/in-app-messages`. Sends `If-None-Match` when an `etag` is given.
    /// `200` returns the raw body and the new `ETag`; `304` returns `.notModified`.
    public func fetchInAppMessages(subscriberId: String, deviceSecret: String, language: String?, etag: String?) async throws -> InAppMessagesFetch {
        var path = "/api/v1/sdk/devices/\(Self.pathComponent(subscriberId))/in-app-messages"
        if let language, !language.isEmpty {
            var allowed = CharacterSet.urlQueryAllowed
            allowed.remove(charactersIn: "&=+#?")
            path += "?language=" + (language.addingPercentEncoding(withAllowedCharacters: allowed) ?? language)
        }
        var headers: [String: String] = [:]
        if let etag, !etag.isEmpty { headers["If-None-Match"] = etag }
        let response = try await send(method: "GET", path: path, body: nil, deviceSecret: deviceSecret, headers: headers)
        if response.status == 304 { return .notModified }
        try Self.check(response, expected: [200])
        guard Self.jsonObject(response.body) != nil else { throw PusheeError.invalidResponse }
        return .modified(body: response.body, etag: response.header("ETag"))
    }

    /// `POST /api/v1/sdk/devices/{id}/in-app-messages/{message}/events`. `button_id` is sent for clicks only.
    public func sendInAppMessageEvent(subscriberId: String, deviceSecret: String, messageId: String, type: PusheeInAppEventType, buttonId: String?) async throws {
        var body: [String: Any] = ["type": type.rawValue]
        if type == .click, let buttonId, !buttonId.isEmpty { body["button_id"] = buttonId }
        let response = try await send(
            method: "POST",
            path: "/api/v1/sdk/devices/\(Self.pathComponent(subscriberId))/in-app-messages/\(Self.pathComponent(messageId))/events",
            body: body,
            deviceSecret: deviceSecret
        )
        try Self.check(response, expected: [200, 201, 202, 204])
    }

    // MARK: Plumbing

    public func makeRequest(method: String, path: String, body: [String: Any]?, deviceSecret: String?, headers: [String: String] = [:]) throws -> URLRequest {
        guard let url = URL(string: PusheeEndpoint.host + path) else {
            throw PusheeError.invalidArgument("path")
        }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: endpoint.timeout)
        request.httpMethod = method
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(endpoint.appKey, forHTTPHeaderField: "X-Pushee-App-Key")
        request.setValue("pushee-swift/\(PusheeSDK.version)", forHTTPHeaderField: "User-Agent")
        if let deviceSecret {
            request.setValue(deviceSecret, forHTTPHeaderField: "X-Pushee-Device-Secret")
        }
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
        }
        return request
    }

    func send(method: String, path: String, body: [String: Any]?, deviceSecret: String?, headers: [String: String] = [:]) async throws -> HTTPResponse {
        let request = try makeRequest(method: method, path: path, body: body, deviceSecret: deviceSecret, headers: headers)
        do {
            return try await transport.send(request)
        } catch let error as PusheeError {
            throw error
        } catch let error as URLError {
            throw PusheeError.network(code: error.code.rawValue)
        } catch is CancellationError {
            throw PusheeError.network(code: URLError.cancelled.rawValue)
        } catch {
            throw PusheeError.network(code: URLError.unknown.rawValue)
        }
    }

    /// Maps a response to the contract's error table.
    public static func check(_ response: HTTPResponse, expected: Set<Int>) throws {
        if expected.contains(response.status) { return }
        throw error(for: response)
    }

    public static func error(for response: HTTPResponse) -> PusheeError {
        let json = jsonObject(response.body)
        switch response.status {
        case 401:
            return .unauthenticated
        case 402:
            if json?["code"] as? String == "subscriber_limit_reached" { return .subscriberLimitReached }
            return .http(status: 402)
        case 404:
            return .notFound
        case 422:
            var fields: [String: [String]] = [:]
            if let errors = json?["errors"] as? [String: Any] {
                for (field, messages) in errors { fields[field] = messages as? [String] ?? [] }
            }
            return .validation(message: json?["message"] as? String ?? "Validation failed.", fields: fields)
        case 429:
            return .rateLimited(retryAfter: retryAfter(response.header("Retry-After")))
        case 500...599:
            return .server(status: response.status)
        default:
            return .http(status: response.status)
        }
    }

    /// `Retry-After` as seconds: an integer, or an HTTP date.
    public static func retryAfter(_ value: String?, now: Date = Date()) -> TimeInterval? {
        guard let value = value?.trimmingCharacters(in: .whitespaces), !value.isEmpty else { return nil }
        if let seconds = Double(value), seconds >= 0 { return seconds }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        if let date = formatter.date(from: value) { return max(0, date.timeIntervalSince(now)) }
        return nil
    }

    static func jsonObject(_ data: Data) -> [String: Any]? {
        guard !data.isEmpty else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    static func pathComponent(_ value: String) -> String {
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "/?#")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }
}
