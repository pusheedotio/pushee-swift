import XCTest
@testable import Pushee
@testable import PusheeCore

/// `PusheeOptions.consentRequired` / `setConsentGiven(_:)`: nothing is sent or stored for sending before
/// consent, identity and tag calls are replayed after it, revoking stops everything and keeps the secret.
final class ConsentTests: XCTestCase {
    func makeHarness() -> EngineHarness {
        EngineHarness { $0.consentRequired = true }
    }

    func testNothingIsSentOrStoredBeforeConsent() async throws {
        let h = makeHarness()
        await h.engine.start()
        await h.engine.setDeviceToken(Fixtures.tokenBytes)
        await h.engine.refresh()
        await h.engine.flush()
        await h.engine.track(.received, notificationId: Fixtures.notificationId, action: nil)

        XCTAssertTrue(h.transport.sentRequests.isEmpty)
        XCTAssertNil(try PusheeKeychain(store: h.secureStore).credentials(), "no device secret before consent")
        XCTAssertNil(PusheeKeychain(store: h.secureStore).string(PusheeKeychain.Key.pushToken))
        let events = await h.engine.queuedEvents
        XCTAssertTrue(events.isEmpty, "events are dropped, not queued")
        XCTAssertEqual(PusheeKeychain(store: h.secureStore).string(PusheeKeychain.Key.sendingBlocked), "true", "the extension is told not to send")
        let allowed = await h.engine.sendingAllowed
        XCTAssertFalse(allowed)
    }

    func testIdentityAndTagCallsAreKeptAndReplayedAfterConsent() async throws {
        let h = makeHarness()
        await h.engine.start()
        await h.engine.setDeviceToken(Fixtures.tokenBytes)

        do {
            _ = try await h.engine.login(externalId: "user-42", identityHash: nil)
            XCTFail("expected queued")
        } catch let error as PusheeError {
            XCTAssertEqual(error, .queued(underlying: .consentMissing))
        }
        do {
            _ = try await h.engine.updateTags(["plan": .set(.string("pro"))])
            XCTFail("expected queued")
        } catch let error as PusheeError {
            XCTAssertEqual(error, .queued(underlying: .consentMissing))
        }
        // Invalid input still throws at once.
        do {
            _ = try await h.engine.updateTags(["pushee_x": .set(.string("1"))])
            XCTFail("expected invalid")
        } catch let error as PusheeError {
            if case .invalidArgument = error {} else { XCTFail("\(error)") }
        }
        XCTAssertTrue(h.transport.sentRequests.isEmpty)
        XCTAssertNil(PusheeKeychain(store: h.secureStore).string(PusheeKeychain.Key.externalId), "kept in memory only")

        h.transport.handler = { request in
            switch request.pathAndMethod {
            case "POST /api/v1/sdk/devices":
                return HTTPResponse(status: 201, body: Data(#"{"id":"\#(Fixtures.subscriberId)","identity":{"required":false,"verified":false}}"#.utf8))
            case let path where path.hasSuffix("/identity"):
                return HTTPResponse(status: 200, body: Data(#"{"id":"\#(Fixtures.subscriberId)","external_id":"user-42","identity_verified":false}"#.utf8))
            default:
                return HTTPResponse(status: 200, body: Data(#"{"tags":{"plan":"pro"}}"#.utf8))
            }
        }
        await h.engine.setConsentGiven(true)

        let paths = h.transport.sentRequests.map(\.pathAndMethod)
        XCTAssertEqual(paths.first, "POST /api/v1/sdk/devices", "registration comes first")
        XCTAssertTrue(paths.contains("PUT /api/v1/sdk/devices/\(Fixtures.subscriberId)/identity"))
        XCTAssertTrue(paths.contains("PUT /api/v1/sdk/devices/\(Fixtures.subscriberId)/tags"))
        let identity = h.transport.sentRequests.first { $0.pathAndMethod.hasSuffix("/identity") }
        XCTAssertEqual(identity?.jsonBody?["external_id"] as? String, "user-42")
        XCTAssertEqual(h.transport.sentRequests.first?.jsonBody?["token"] as? String, Fixtures.tokenHex, "the token delivered before consent is used")
        XCTAssertNotNil(try PusheeKeychain(store: h.secureStore).credentials())
        XCTAssertNil(PusheeKeychain(store: h.secureStore).string(PusheeKeychain.Key.sendingBlocked))
    }

    func testCustomEventsAreDroppedAndLiveActivityTokensKeptBeforeConsent() async throws {
        let h = makeHarness()
        await h.engine.start()

        try await h.engine.trackCustomEvent(name: "purchase", properties: nil, value: 9.99)
        do {
            try await h.engine.enterLiveActivity(activityId: "order-42", activityType: "DeliveryAttributes", token: String(repeating: "ab", count: 16))
            XCTFail("expected queued")
        } catch let error as PusheeError {
            XCTAssertEqual(error, .queued(underlying: .consentMissing))
        }

        XCTAssertTrue(h.transport.sentRequests.isEmpty)
        let state = await h.engine.liveActivities
        XCTAssertEqual(state, LiveActivityState(), "nothing stored for sending before consent")
    }

    func testConsentIsPersistedAcrossLaunches() async throws {
        let h = makeHarness()
        await h.engine.setConsentGiven(true)
        XCTAssertEqual(PusheeKeychain(store: h.secureStore).string(PusheeKeychain.Key.consentGiven), "true")

        h.relaunch()
        h.transport.enqueue(Fixtures.registered(201))
        await h.engine.start()
        await h.engine.setDeviceToken(Fixtures.tokenBytes)
        XCTAssertEqual(h.transport.sentRequests.map(\.pathAndMethod), ["POST /api/v1/sdk/devices"])
    }

    func testRevokingStopsAllRequestsAndKeepsTheSecret() async throws {
        let h = makeHarness()
        await h.engine.setConsentGiven(true)
        try await h.registerDevice()
        let secret = try PusheeKeychain(store: h.secureStore).credentials()?.secret
        XCTAssertNotNil(secret)

        await h.engine.setConsentGiven(false)
        await h.engine.setPushToken(Fixtures.rotatedTokenHex)
        h.platform.status = .authorized
        await h.engine.refresh()
        await h.engine.track(.clicked, notificationId: Fixtures.notificationId, action: nil)
        do {
            _ = try await h.engine.updateTags(["plan": .set(.string("free"))])
            XCTFail("expected queued")
        } catch let error as PusheeError {
            XCTAssertEqual(error, .queued(underlying: .consentMissing))
        }
        XCTAssertEqual(h.transport.sentRequests.count, 1, "nothing after the revoke")
        XCTAssertEqual(try PusheeKeychain(store: h.secureStore).credentials()?.secret, secret, "the secret is kept")
        XCTAssertEqual(PusheeKeychain(store: h.secureStore).string(PusheeKeychain.Key.consentGiven), "false")
        XCTAssertEqual(PusheeKeychain(store: h.secureStore).string(PusheeKeychain.Key.sendingBlocked), "true")

        // Consent again: same secret, the new token, the tag call made while revoked.
        h.transport.handler = { request in
            request.pathAndMethod.hasSuffix("/tags")
                ? HTTPResponse(status: 200, body: Data(#"{"tags":{"plan":"free"}}"#.utf8))
                : HTTPResponse(status: 200, body: Data(#"{"id":"\#(Fixtures.subscriberId)","identity":{"required":false,"verified":false}}"#.utf8))
        }
        await h.engine.setConsentGiven(true)
        let sent = h.transport.sentRequests.dropFirst()
        let registration = sent.first { $0.pathAndMethod == "POST /api/v1/sdk/devices" }
        XCTAssertEqual(registration?.jsonBody?["device_secret"] as? String, secret)
        XCTAssertEqual(registration?.jsonBody?["token"] as? String, Fixtures.rotatedTokenHex)
        XCTAssertTrue(sent.contains { $0.pathAndMethod.hasSuffix("/tags") })
    }

    func testWithoutConsentRequiredNothingChanges() async throws {
        let h = EngineHarness()
        let allowed = await h.engine.sendingAllowed
        XCTAssertTrue(allowed)
        try await h.registerDevice()
        XCTAssertNil(PusheeKeychain(store: h.secureStore).string(PusheeKeychain.Key.sendingBlocked))
    }

    func testFacadeSetConsentGiven() async throws {
        let h = makeHarness()
        let pushee = Pushee(
            appKey: Fixtures.appKey,
            options: PusheeOptions(appIdentifier: Fixtures.bundleId, apnsEnvironment: .sandbox, consentRequired: true),
            dependencies: h.dependencies,
            integrateWithSystem: false,
            automaticBackgroundRetry: false
        )
        await pushee.engine.start()
        await pushee.engine.setDeviceToken(Fixtures.tokenBytes)
        var given = await pushee.consentGiven
        XCTAssertFalse(given)
        XCTAssertTrue(h.transport.sentRequests.isEmpty)

        h.transport.enqueue(Fixtures.registered(201))
        await pushee.setConsentGiven(true)
        given = await pushee.consentGiven
        XCTAssertTrue(given)
        let subscriber = await pushee.subscriberId
        XCTAssertEqual(subscriber, Fixtures.subscriberId)
        Pushee.resetSharedForTesting()
    }
}
