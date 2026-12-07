import Foundation

/// The non-secret settings the app writes to its App Group so the Notification Service Extension can send
/// events without its own configuration (contract: "use an App Group for non-secret settings such as the
/// app key").
public struct PusheeSharedConfiguration: Codable, Equatable, Sendable {
    public static let storageKey = "io.pushee.configuration"

    public let appKey: String
    public let keychainAccessGroup: String?

    public init(appKey: String, keychainAccessGroup: String?) {
        self.appKey = appKey
        self.keychainAccessGroup = keychainAccessGroup
    }

    public static func load(from store: KeyValueStore) -> PusheeSharedConfiguration? {
        store.decode(PusheeSharedConfiguration.self, forKey: storageKey)
    }

    public func save(to store: KeyValueStore) {
        store.encode(self, forKey: Self.storageKey)
    }
}

/// Local checks that mirror the server's rules, so obviously wrong calls fail before a request is sent.
public enum PusheeValidation {
    public static let maxTagsPerRequest = 100
    public static let tagKeyMaxLength = 64
    public static let tagValueMaxLength = 256
    public static let externalIdMaxLength = 255

    private static let versionCharacters = Set("0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz.+_-")
    private static let deviceModelCharacters = versionCharacters.union(" ,()")

    /// `app_version` / `os_version` as the server accepts them (`[0-9A-Za-z.+_-]{1,32}`), or nil.
    public static func sanitizedVersion(_ value: String?) -> String? {
        sanitized(value, allowed: versionCharacters, maxLength: 32)
    }

    /// `device_model` as the server accepts it (`[0-9A-Za-z .,+_()-]{1,64}`), or nil.
    public static func sanitizedDeviceModel(_ value: String?) -> String? {
        sanitized(value, allowed: deviceModelCharacters, maxLength: 64)
    }

    private static func sanitized(_ value: String?, allowed: Set<Character>, maxLength: Int) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              (1...maxLength).contains(trimmed.count),
              trimmed.allSatisfy({ allowed.contains($0) }) else { return nil }
        return trimmed
    }

    public static func validateTagKey(_ key: String) throws {
        guard (1...tagKeyMaxLength).contains(key.count) else {
            throw PusheeError.invalidArgument("tag key must be 1 to \(tagKeyMaxLength) characters")
        }
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_.:-")
        guard key.unicodeScalars.allSatisfy({ allowed.contains($0) }) else {
            throw PusheeError.invalidArgument("tag key may only contain A-Z, a-z, 0-9, _ . : -")
        }
        guard !key.lowercased().hasPrefix("pushee_") else {
            throw PusheeError.invalidArgument("tag keys starting with pushee_ are reserved")
        }
    }

    public static func validateTagValue(_ value: TagValue) throws {
        if case let .string(string) = value {
            guard string.unicodeScalars.count <= tagValueMaxLength else {
                throw PusheeError.invalidArgument("tag value must be at most \(tagValueMaxLength) characters")
            }
            guard !string.contains("\u{0}") else { throw PusheeError.invalidArgument("tag value contains a NUL byte") }
        }
        if case let .double(double) = value, !double.isFinite {
            throw PusheeError.invalidArgument("tag value must be a finite number")
        }
    }

    public static func validateExternalId(_ externalId: String) throws {
        let trimmed = externalId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw PusheeError.invalidArgument("external id is empty; use logout() to clear it") }
        guard externalId.unicodeScalars.count <= externalIdMaxLength else {
            throw PusheeError.invalidArgument("external id must be at most \(externalIdMaxLength) characters")
        }
        guard !externalId.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            throw PusheeError.invalidArgument("external id contains control characters")
        }
    }

    public static func validateIdentityHash(_ hash: String) throws {
        let hex = CharacterSet(charactersIn: "0123456789abcdefABCDEF")
        guard hash.count == 64, hash.unicodeScalars.allSatisfy({ hex.contains($0) }) else {
            throw PusheeError.invalidArgument("identity hash must be 64 hexadecimal characters")
        }
    }
}
