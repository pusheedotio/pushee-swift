import Foundation
import Security

/// The device secret and `device_id`. Stored together in ONE Keychain item, so they are written atomically.
public struct DeviceCredentials: Codable, Equatable, Sendable {
    public let secret: String
    public let deviceId: String

    enum CodingKeys: String, CodingKey {
        case secret
        case deviceId = "device_id"
    }

    public init(secret: String, deviceId: String) {
        self.secret = secret
        self.deviceId = deviceId
    }
}

public enum DeviceSecret {
    /// 32 random bytes from `SecRandomCopyBytes`, base64url without padding: 43 characters from `[A-Za-z0-9_-]`.
    public static func generate(randomBytes: (Int) throws -> [UInt8] = DeviceSecret.secureRandomBytes) throws -> String {
        for _ in 0..<5 {
            let secret = base64URL(try randomBytes(32))
            if isValid(secret) { return secret }
        }
        throw PusheeError.invalidArgument("could not generate a device secret")
    }

    public static func secureRandomBytes(_ count: Int) throws -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: count)
        let status = SecRandomCopyBytes(kSecRandomDefault, count, &bytes)
        guard status == errSecSuccess else { throw PusheeError.storage(status: status) }
        return bytes
    }

    /// The server's rule: 32 to 128 characters from `[A-Za-z0-9_-]`, at least 8 different characters.
    public static func isValid(_ secret: String) -> Bool {
        guard (32...128).contains(secret.count) else { return false }
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_")
        guard secret.unicodeScalars.allSatisfy({ allowed.contains($0) }) else { return false }
        return Set(secret).count >= 8
    }

    static func base64URL(_ bytes: [UInt8]) -> String {
        Data(bytes).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

/// What the SDK keeps in the Keychain. Shared with the Notification Service Extension through the access group.
public struct PusheeKeychain: Sendable {
    public enum Key {
        public static let credentials = "device_credentials"
        public static let subscriberId = "subscriber_id"
        public static let pushToken = "push_token"
        public static let externalId = "external_id"
        public static let pendingIdentity = "pending_identity"
        /// The privacy consent decision, `true` / `false` (local only, never sent).
        public static let consentGiven = "consent_given"
        /// `true` while consent is required and missing: the Notification Service Extension sends nothing.
        public static let sendingBlocked = "sending_blocked"
    }

    public let store: SecureStore

    public init(store: SecureStore) {
        self.store = store
    }

    public func credentials() throws -> DeviceCredentials? {
        guard let data = try store.read(Key.credentials) else { return nil }
        guard let credentials = try? JSONDecoder().decode(DeviceCredentials.self, from: data),
              DeviceSecret.isValid(credentials.secret) else {
            return nil
        }
        return credentials
    }

    /// Returns the stored credentials, or creates them, writes them and reads them back. Throws when the
    /// write did not stick: the caller must then NOT register (contract rule 2). Never regenerates a
    /// secret that exists.
    public func loadOrCreateCredentials(
        randomBytes: (Int) throws -> [UInt8] = DeviceSecret.secureRandomBytes,
        makeDeviceId: () -> String = { UUID().uuidString.lowercased() }
    ) throws -> DeviceCredentials {
        if let existing = try credentials() { return existing }
        let created = DeviceCredentials(secret: try DeviceSecret.generate(randomBytes: randomBytes), deviceId: makeDeviceId())
        try store.write(try JSONEncoder().encode(created), for: Key.credentials)
        guard let stored = try credentials(), stored == created else {
            throw PusheeError.storage(status: errSecIO)
        }
        return stored
    }

    public func string(_ key: String) -> String? {
        guard let data = try? store.read(key) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    public func setString(_ value: String?, for key: String) throws {
        if let value { try store.write(Data(value.utf8), for: key) } else { try store.delete(key) }
    }

    public var subscriberId: String? { string(Key.subscriberId) }
}
