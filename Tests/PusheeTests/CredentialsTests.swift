import Security
import XCTest
@testable import PusheeCore

final class CredentialsTests: XCTestCase {
    func testGeneratedSecretFitsTheServerRule() throws {
        let secret = try DeviceSecret.generate()
        XCTAssertEqual(secret.count, 43, "32 bytes as base64url without padding")
        XCTAssertTrue(DeviceSecret.isValid(secret))
        XCTAssertNil(secret.range(of: "[^A-Za-z0-9_-]", options: .regularExpression))
        XCTAssertNotEqual(secret, try DeviceSecret.generate(), "random")
    }

    func testSecretValidationMirrorsTheContract() {
        XCTAssertFalse(DeviceSecret.isValid("too-short"))
        XCTAssertFalse(DeviceSecret.isValid(String(repeating: "a", count: 43)), "weak: fewer than 8 different characters")
        XCTAssertFalse(DeviceSecret.isValid(String(repeating: "abcdefg", count: 7)), "7 different characters")
        XCTAssertTrue(DeviceSecret.isValid(String(repeating: "abcdefgh", count: 4)), "32 characters, 8 different")
        XCTAssertFalse(DeviceSecret.isValid(String(repeating: "abcdefgh", count: 16) + "x"), "129 characters")
        XCTAssertTrue(DeviceSecret.isValid(String(repeating: "abcdefgh", count: 16)), "128 characters")
        XCTAssertFalse(DeviceSecret.isValid("abcdefgh+/abcdefgh+/abcdefgh+/abcd"), "base64 (not base64url) characters")
        XCTAssertTrue(DeviceSecret.isValid("k3Jx9Vb2Qm7Zt1Rw5Ys8Nc4Hd6Fg0LpAeUo-_iXzBq"), "the contract's curl example")
    }

    func testWeakRandomBytesAreRejectedAndRetried() throws {
        var calls = 0
        let secret = try DeviceSecret.generate { count in
            calls += 1
            return calls == 1 ? [UInt8](repeating: 0, count: count) : Array(1...UInt8(count))
        }
        XCTAssertEqual(calls, 2)
        XCTAssertTrue(DeviceSecret.isValid(secret))
    }

    func testCredentialsAreOneKeychainItemAndNeverRegenerated() throws {
        let store = InMemorySecureStore()
        let keychain = PusheeKeychain(store: store)
        let first = try keychain.loadOrCreateCredentials()
        XCTAssertEqual(store.keys, [PusheeKeychain.Key.credentials], "secret and device_id are written atomically, as one item")
        XCTAssertEqual(first.deviceId.count, 36)
        XCTAssertNil(first.deviceId.range(of: "[^a-z0-9-]", options: .regularExpression))
        let second = try PusheeKeychain(store: store).loadOrCreateCredentials()
        XCTAssertEqual(first, second)
    }

    func testFailedWriteThrowsAndStoresNothing() {
        let store = InMemorySecureStore()
        store.failWritesWithStatus = errSecInteractionNotAllowed
        XCTAssertThrowsError(try PusheeKeychain(store: store).loadOrCreateCredentials()) { error in
            XCTAssertEqual(error as? PusheeError, .storage(status: errSecInteractionNotAllowed))
        }
        XCTAssertTrue(store.keys.isEmpty)
    }

    func testRealKeychainRoundTrip() throws {
        let store = KeychainStore(service: "io.pushee.sdk.tests.\(UUID().uuidString)")
        do {
            try store.write(Data("value-1".utf8), for: "k")
        } catch PusheeError.storage(let status) where status == errSecMissingEntitlement || status == errSecInteractionNotAllowed || status == errSecNotAvailable {
            throw XCTSkip("Keychain not available to this test process (OSStatus \(status))")
        }
        defer { try? store.delete("k") }
        XCTAssertEqual(try store.read("k"), Data("value-1".utf8))
        try store.write(Data("value-2".utf8), for: "k")
        XCTAssertEqual(try store.read("k"), Data("value-2".utf8), "update in place")
        try store.delete("k")
        XCTAssertNil(try store.read("k"))
    }

    func testEventQueueDedupesExpiresAndCaps() {
        let store = InMemoryKeyValueStore()
        let queue = EventQueueStore(store: store, maxAge: 60, maxCount: 3)
        let now = Date(timeIntervalSince1970: 1_000_000)
        let event = PendingEvent(notificationId: "n1", type: .received, action: nil, createdAt: now)
        XCTAssertTrue(queue.append(event, now: now))
        XCTAssertFalse(queue.append(PendingEvent(notificationId: "n1", type: .received, action: nil, createdAt: now.addingTimeInterval(1)), now: now), "duplicate")
        XCTAssertTrue(queue.append(PendingEvent(notificationId: "n1", type: .clicked, action: "track", createdAt: now), now: now))
        XCTAssertEqual(queue.load(now: now).count, 2)
        XCTAssertEqual(queue.load(now: now.addingTimeInterval(61)).count, 0, "expired")
        for index in 2...6 { queue.append(PendingEvent(notificationId: "n\(index)", type: .received, action: nil, createdAt: now), now: now) }
        XCTAssertEqual(queue.load(now: now).map(\.notificationId), ["n4", "n5", "n6"], "oldest dropped beyond maxCount")
    }

    func testRetryPolicyDelays() {
        let policy = RetryPolicy(baseDelay: 1, maxDelay: 300)
        XCTAssertEqual(policy.delay(forAttempt: 0, random: 0), 0.5)
        XCTAssertEqual(policy.delay(forAttempt: 0, random: 1), 1)
        XCTAssertEqual(policy.delay(forAttempt: 1, random: 1), 2)
        XCTAssertEqual(policy.delay(forAttempt: 2, random: 1), 4)
        XCTAssertEqual(policy.delay(forAttempt: 20, random: 1), 300, "capped")
        XCTAssertGreaterThanOrEqual(policy.delay(forRateLimitRetryAfter: 30, attempt: 0, random: 0), 30, "never less than Retry-After")
    }
}
