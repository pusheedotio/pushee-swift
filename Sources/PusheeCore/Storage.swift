import Foundation
import Security

/// Storage for secrets (device secret, push token, subscriber id, pending identity).
public protocol SecureStore: Sendable {
    func read(_ key: String) throws -> Data?
    func write(_ data: Data, for key: String) throws
    func delete(_ key: String) throws
}

/// Keychain storage, `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly` as the contract requires:
/// readable while the phone is locked after its first unlock (background registration, the
/// Notification Service Extension), and never restored to another phone from a backup.
/// Pass the same `accessGroup` (with the Keychain Sharing entitlement) in the app and its
/// Notification Service Extension so the extension can read the credentials.
public final class KeychainStore: SecureStore, @unchecked Sendable {
    public let service: String
    public let accessGroup: String?

    public init(service: String = "io.pushee.sdk", accessGroup: String? = nil) {
        self.service = service
        self.accessGroup = accessGroup
    }

    private func baseQuery(_ key: String) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
        ]
        if let accessGroup { query[kSecAttrAccessGroup as String] = accessGroup }
        return query
    }

    public func read(_ key: String) throws -> Data? {
        if let data = try read(query: baseQuery(key)) { return data }
        // An app that adds `keychainAccessGroup` in a later version stored its items in its default group
        // before. Find them in any group this app can access and copy them into the shared group; otherwise
        // a new device secret would be generated, which the server rejects for a known token (401).
        // The old copy stays where it is (same device-only protection); reads find the shared one first.
        guard accessGroup != nil else { return nil }
        var anyGroup = baseQuery(key)
        anyGroup[kSecAttrAccessGroup as String] = nil
        guard let data = try read(query: anyGroup) else { return nil }
        try? write(data, for: key)
        return data
    }

    private func read(query base: [String: Any]) throws -> Data? {
        var query = base
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        switch status {
        case errSecSuccess: return result as? Data
        case errSecItemNotFound: return nil
        default: throw PusheeError.storage(status: status)
        }
    }

    public func write(_ data: Data, for key: String) throws {
        let query = baseQuery(key)
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        var status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            var add = query
            for (key, value) in attributes { add[key] = value }
            status = SecItemAdd(add as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw PusheeError.storage(status: status) }
    }

    /// Deletes the item in every access group this app can reach, so `read`'s fallback cannot bring an old
    /// copy back.
    public func delete(_ key: String) throws {
        var query = baseQuery(key)
        query[kSecAttrAccessGroup as String] = nil
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw PusheeError.storage(status: status) }
    }
}

/// In-memory secure store, for tests and previews.
public final class InMemorySecureStore: SecureStore, @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String: Data] = [:]
    /// When set, every write fails with this status (to test the "persist before registering" rule).
    public var failWritesWithStatus: Int32?

    public init() {}

    public func read(_ key: String) throws -> Data? {
        lock.lock(); defer { lock.unlock() }
        return items[key]
    }

    public func write(_ data: Data, for key: String) throws {
        lock.lock(); defer { lock.unlock() }
        if let status = failWritesWithStatus { throw PusheeError.storage(status: status) }
        items[key] = data
    }

    public func delete(_ key: String) throws {
        lock.lock(); defer { lock.unlock() }
        items[key] = nil
    }

    public var keys: [String] {
        lock.lock(); defer { lock.unlock() }
        return Array(items.keys)
    }
}

/// Storage for non-secret state (shared configuration, event queue, registration pause).
public protocol KeyValueStore: Sendable {
    func data(forKey key: String) -> Data?
    func set(_ data: Data?, forKey key: String)
}

/// `UserDefaults`, optionally an App Group suite shared with the Notification Service Extension.
public final class UserDefaultsStore: KeyValueStore, @unchecked Sendable {
    private let defaults: UserDefaults

    public init(suiteName: String? = nil) {
        self.defaults = suiteName.flatMap { UserDefaults(suiteName: $0) } ?? .standard
    }

    public func data(forKey key: String) -> Data? { defaults.data(forKey: key) }

    public func set(_ data: Data?, forKey key: String) {
        if let data { defaults.set(data, forKey: key) } else { defaults.removeObject(forKey: key) }
    }
}

public final class InMemoryKeyValueStore: KeyValueStore, @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String: Data] = [:]

    public init() {}

    public func data(forKey key: String) -> Data? {
        lock.lock(); defer { lock.unlock() }
        return items[key]
    }

    public func set(_ data: Data?, forKey key: String) {
        lock.lock(); defer { lock.unlock() }
        items[key] = data
    }
}

extension KeyValueStore {
    public func decode<T: Decodable>(_ type: T.Type, forKey key: String) -> T? {
        guard let data = data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(T.self, from: data)
    }

    public func encode<T: Encodable>(_ value: T?, forKey key: String) {
        set(value.flatMap { try? JSONEncoder().encode($0) }, forKey: key)
    }
}
