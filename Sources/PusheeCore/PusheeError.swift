import Foundation

/// Every error the SDK reports. Descriptions never contain the device secret, the push token,
/// the app key or an identity hash.
public enum PusheeError: Error, Equatable, Sendable, CustomStringConvertible {
    /// The SDK is not configured (missing app key or bundle identifier).
    case notConfigured(String)
    /// 401. A wrong or revoked app key, a wrong device secret, or a deactivated device. The server gives the
    /// same answer for all of them on purpose.
    case unauthenticated
    /// 402 `subscriber_limit_reached`: the organization's plan admits no more devices. Registration of this
    /// device is paused for at least an hour. Never show this to the end user.
    case subscriberLimitReached
    /// Registration is paused after a 402 until the given date.
    case registrationPaused(until: Date)
    /// 404. For registration: no app with this bundle identifier and platform in the project.
    case notFound
    /// 422. `message` is the first error, `fields` maps each field to its messages (they never contain the
    /// submitted values).
    case validation(message: String, fields: [String: [String]])
    /// 429. `retryAfter` is the server's `Retry-After` in seconds.
    case rateLimited(retryAfter: TimeInterval?)
    /// 5xx.
    case server(status: Int)
    /// Any other HTTP status (405, 413, other 4xx).
    case http(status: Int)
    /// No connection, timeout, TLS failure. `code` is the `URLError` code.
    case network(code: Int)
    /// The server answered with something the SDK could not read.
    case invalidResponse
    /// The Keychain refused to store or read the device credentials (`OSStatus`).
    case storage(status: Int32)
    /// The device has no subscriber id yet (no push token, or registration did not succeed yet).
    case notRegistered
    /// The call was rejected locally before anything was sent (for example an invalid tag key).
    case invalidArgument(String)
    /// The call could not be delivered now and is queued. The SDK retries it on its own; do not call again.
    case queued(underlying: QueuedReason)

    public enum QueuedReason: Equatable, Sendable {
        case notRegistered
        case network
        case rateLimited
        case server
        /// `PusheeOptions.consentRequired` and no consent yet (or revoked): kept in memory and sent once
        /// `setConsentGiven(true)` is called.
        case consentMissing
    }

    /// Whether the request may be repeated unchanged (network, timeout, 5xx, 429).
    public var isTransient: Bool {
        switch self {
        case .network, .server, .rateLimited: return true
        default: return false
        }
    }

    /// True for a 422 on `identity_hash`: ask your backend for a fresh hash (the secret was probably rotated),
    /// do not repeat the same request.
    public var isIdentityHashRejected: Bool {
        if case let .validation(_, fields) = self { return fields["identity_hash"] != nil }
        return false
    }

    public var description: String {
        switch self {
        case let .notConfigured(what): return "Pushee is not configured: \(what)"
        case .unauthenticated: return "Unauthenticated (401)"
        case .subscriberLimitReached: return "Subscriber limit reached for this plan (402 subscriber_limit_reached)"
        case let .registrationPaused(until): return "Registration paused after 402 subscriber_limit_reached until \(until)"
        case .notFound: return "Not found (404)"
        case let .validation(message, fields): return "Validation failed (422): \(message) [fields: \(fields.keys.sorted().joined(separator: ", "))]"
        case let .rateLimited(retryAfter): return "Rate limited (429), retry after \(retryAfter.map { "\(Int($0))s" } ?? "unknown")"
        case let .server(status): return "Server error (\(status))"
        case let .http(status): return "HTTP error (\(status))"
        case let .network(code): return "Network error (URLError \(code))"
        case .invalidResponse: return "Invalid response"
        case let .storage(status): return "Keychain error (OSStatus \(status))"
        case .notRegistered: return "Device is not registered yet"
        case let .invalidArgument(reason): return "Invalid argument: \(reason)"
        case let .queued(reason): return "Queued for retry (\(reason))"
        }
    }
}
