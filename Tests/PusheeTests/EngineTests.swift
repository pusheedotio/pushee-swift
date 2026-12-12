import XCTest
@testable import Pushee
@testable import PusheeCore

final class EngineRegistrationTests: XCTestCase {
    func testTokenTriggersRegistrationWithContractFields() async throws {
        let h = EngineHarness()
        h.transport.enqueue(Fixtures.registered(201))
        await h.engine.setDeviceToken(Fixtures.tokenBytes)

        let request = try XCTUnwrap(h.transport.sentRequests.first)
        XCTAssertEqual(request.pathAndMethod, "POST /api/v1/sdk/devices")
        XCTAssertJSONEqual(request.jsonBody, [
            "device_secret": Fixtures.secret,
            "platform": "ios",
            "app_identifier": Fixtures.bundleId,
            "token": Fixtures.tokenHex,
            "device_id": Fixtures.deviceId,
            "sdk_version": PusheeSDK.version,
            "apns_environment": "sandbox",
            "notifications_enabled": false,
            "timezone": "Europe/Berlin",
            "language": "de-DE",
            "country": "DE",
            "app_version": "2.4.1",
            "os_version": "17.4.1",
            "device_model": "iPhone15,2",
        ])
        let subscriber = await h.engine.subscriberId
        XCTAssertEqual(subscriber, Fixtures.subscriberId)
        XCTAssertEqual(PusheeKeychain(store: h.secureStore).subscriberId, Fixtures.subscriberId, "kept for the extension")
    }

    func testCredentialsArePersistedBeforeTheFirstRegistration() async throws {
        let h = EngineHarness()
        let store = h.secureStore
        h.transport.onSend = { _ in
            XCTAssertNotNil(try? PusheeKeychain(store: store).credentials(), "credentials must be in the Keychain before POST /sdk/devices")
        }
        h.transport.enqueue(Fixtures.registered(201))
        await h.engine.setDeviceToken(Fixtures.tokenBytes)
        XCTAssertEqual(h.transport.sentRequests.count, 1)
    }

    func testNoRegistrationWhenTheKeychainWriteFails() async {
        let h = EngineHarness()
        h.secureStore.failWritesWithStatus = errSecInteractionNotAllowed
        await h.engine.setDeviceToken(Fixtures.tokenBytes)
        XCTAssertTrue(h.transport.sentRequests.isEmpty)
        XCTAssertTrue(h.logs.all.contains("Keychain"))
    }

    func testUppercaseTokenStringIsSentLowercase() async throws {
        let h = EngineHarness()
        h.transport.enqueue(Fixtures.registered(201))
        await h.engine.setPushToken(Fixtures.tokenHex.uppercased())
        XCTAssertEqual(h.transport.sentRequests.first?.jsonBody?["token"] as? String, Fixtures.tokenHex)
    }

    func testSameTokenAndPermissionDoNotRegisterTwicePerLaunch() async throws {
        let h = EngineHarness()
        try await h.registerDevice()
        await h.engine.setDeviceToken(Fixtures.tokenBytes)
        await h.engine.refresh()
        XCTAssertEqual(h.transport.sentRequests.count, 1)
    }

    func testEveryLaunchRegistersAgainWithTheSameSecretAndDeviceId() async throws {
        let h = EngineHarness()
        try await h.registerDevice()
        h.relaunch()
        h.transport.enqueue(Fixtures.registered(200))
        await h.engine.start()
        let requests = h.transport.sentRequests
        XCTAssertEqual(requests.count, 2)
        XCTAssertEqual(requests[1].jsonBody?["device_secret"] as? String, Fixtures.secret)
        XCTAssertEqual(requests[1].jsonBody?["device_id"] as? String, Fixtures.deviceId)
        XCTAssertEqual(requests[1].jsonBody?["token"] as? String, Fixtures.tokenHex)
    }

    func testPermissionChangeRegistersAgain() async throws {
        let h = EngineHarness()
        try await h.registerDevice()
        h.platform.status = .provisional
        h.transport.enqueue(Fixtures.registered(200))
        await h.engine.refresh()
        XCTAssertEqual(h.transport.sentRequests.count, 2)
        XCTAssertEqual(h.transport.sentRequests[1].jsonBody?["notifications_enabled"] as? Bool, true)

        h.platform.status = .denied
        h.transport.enqueue(Fixtures.registered(200))
        await h.engine.refresh()
        XCTAssertEqual(h.transport.sentRequests[2].jsonBody?["notifications_enabled"] as? Bool, false)
    }

    func testTokenRotationSendsTheStoredDeviceIdAndSecret() async throws {
        let h = EngineHarness()
        try await h.registerDevice()
        h.transport.enqueue(Fixtures.registered(200))
        await h.engine.setPushToken(Fixtures.rotatedTokenHex)
        let body = try XCTUnwrap(h.transport.sentRequests.last?.jsonBody)
        XCTAssertEqual(body["token"] as? String, Fixtures.rotatedTokenHex)
        XCTAssertEqual(body["device_id"] as? String, Fixtures.deviceId)
        XCTAssertEqual(body["device_secret"] as? String, Fixtures.secret)
    }

    func testParallelRegistrationsShareOneRequest() async throws {
        let h = EngineHarness()
        h.transport.delay = 0.05
        h.transport.enqueue(Fixtures.registered(201))
        try PusheeKeychain(store: h.secureStore).setString(Fixtures.tokenHex, for: PusheeKeychain.Key.pushToken)
        let engine = h.engine!
        async let first = engine.register()
        async let second = engine.register()
        let results = try await [first, second]
        XCTAssertEqual(results.map(\.id), [Fixtures.subscriberId, Fixtures.subscriberId])
        XCTAssertEqual(h.transport.sentRequests.count, 1)
    }

    // MARK: Retry rules

    func testNetworkErrorsAnd5xxAreRetriedWithBackoff() async throws {
        let h = EngineHarness()
        h.transport.enqueue(Fixtures.network, Fixtures.serverError(503), Fixtures.registered(201))
        await h.engine.setDeviceToken(Fixtures.tokenBytes)
        XCTAssertEqual(h.transport.sentRequests.count, 3)
        // base 1 s, 2 s with "equal jitter" at random 0.5: 0.75 and 1.5.
        XCTAssertEqual(h.sleeper.delays, [0.75, 1.5])
        let subscriber = await h.engine.subscriberId
        XCTAssertEqual(subscriber, Fixtures.subscriberId)
    }

    func testExhaustedRetriesLeaveRegistrationPendingForTheNextFlush() async throws {
        let h = EngineHarness()
        h.transport.enqueue(Fixtures.network, Fixtures.network, Fixtures.network)
        await h.engine.setDeviceToken(Fixtures.tokenBytes)
        XCTAssertEqual(h.transport.sentRequests.count, 3, "maxImmediateAttempts")
        h.transport.enqueue(Fixtures.registered(201))
        await h.engine.flush()
        XCTAssertEqual(h.transport.sentRequests.count, 4)
        let subscriber = await h.engine.subscriberId
        XCTAssertEqual(subscriber, Fixtures.subscriberId)
    }

    func testRateLimitWaitsAtLeastRetryAfter() async throws {
        let h = EngineHarness()
        h.transport.enqueue(Fixtures.rateLimited(retryAfter: "3"), Fixtures.registered(201))
        await h.engine.setDeviceToken(Fixtures.tokenBytes)
        XCTAssertEqual(h.transport.sentRequests.count, 2)
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(h.sleeper.delays.first), 3)
    }

    func testLongRetryAfterIsNotWaitedInlineButQueued() async throws {
        let h = EngineHarness()
        h.transport.enqueue(Fixtures.rateLimited(retryAfter: "120"))
        await h.engine.setDeviceToken(Fixtures.tokenBytes)
        XCTAssertEqual(h.transport.sentRequests.count, 1)
        XCTAssertTrue(h.sleeper.delays.isEmpty)
        let subscriber = await h.engine.subscriberId
        XCTAssertNil(subscriber)
    }

    func testForegroundAndNetworkChangeDoNotSendBeforeRetryAfter() async throws {
        let h = EngineHarness()
        h.transport.enqueue(Fixtures.rateLimited(retryAfter: "120"))
        await h.engine.setDeviceToken(Fixtures.tokenBytes)
        XCTAssertEqual(h.transport.sentRequests.count, 1)

        // What the foreground and network-change observers do.
        await h.engine.resetBackoff()
        await h.engine.refresh()
        await h.engine.flush()
        XCTAssertEqual(h.transport.sentRequests.count, 1, "nothing is sent while Retry-After runs")

        h.clock.advance(121)
        h.transport.enqueue(Fixtures.registered(201))
        await h.engine.refresh()
        XCTAssertEqual(h.transport.sentRequests.count, 2)
        let subscriber = await h.engine.subscriberId
        XCTAssertEqual(subscriber, Fixtures.subscriberId)
    }

    func testBackgroundRetryWaitsAtLeastRetryAfter() async throws {
        let h = EngineHarness { $0.automaticBackgroundRetry = true }
        h.transport.enqueue(Fixtures.rateLimited(retryAfter: "120"))
        h.transport.handler = { _ in HTTPResponse(status: 201, body: Data(#"{"id":"\#(Fixtures.subscriberId)","identity":{"required":false,"verified":false}}"#.utf8)) }
        await h.engine.setDeviceToken(Fixtures.tokenBytes)
        for _ in 0..<50 where await h.engine.subscriberId == nil { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(h.sleeper.delays.first), 120, "the scheduled retry waits for Retry-After")
        let subscriber = await h.engine.subscriberId
        XCTAssertEqual(subscriber, Fixtures.subscriberId)
    }

    func test402PausesRegistrationForAnHourAndIsLoggedOnceWithTheCode() async throws {
        let h = EngineHarness()
        h.transport.enqueue(Fixtures.limitReached)
        await h.engine.setDeviceToken(Fixtures.tokenBytes)
        XCTAssertEqual(h.transport.sentRequests.count, 1, "402 is not retried")
        XCTAssertTrue(h.sleeper.delays.isEmpty)

        do {
            _ = try await h.engine.register()
            XCTFail("expected the pause")
        } catch PusheeError.registrationPaused(let until) {
            XCTAssertEqual(until, h.clock.now.addingTimeInterval(3600))
        }
        await h.engine.refresh()
        await h.engine.flush()
        h.relaunch()
        await h.engine.start()
        XCTAssertEqual(h.transport.sentRequests.count, 1, "no request during the pause, also after a relaunch")

        let errors = h.logs.lines.filter { $0.0 == .error && $0.1.contains("subscriber_limit_reached") }
        XCTAssertEqual(errors.count, 1, "logged once; no request (and no log) while paused")

        h.clock.advance(3601)
        h.transport.enqueue(Fixtures.registered(201))
        await h.engine.refresh()
        XCTAssertEqual(h.transport.sentRequests.count, 2)
    }

    func test401OnRegistrationIsNotRetriedAndKeepsTheSecret() async throws {
        let h = EngineHarness()
        h.transport.enqueue(Fixtures.unauthenticated)
        await h.engine.setDeviceToken(Fixtures.tokenBytes)
        await h.engine.flush()
        XCTAssertEqual(h.transport.sentRequests.count, 1)
        XCTAssertEqual(try PusheeKeychain(store: h.secureStore).credentials()?.secret, Fixtures.secret, "never regenerated")
        XCTAssertTrue(h.logs.all.contains("401"))
    }

    func test404And422AreNotRetried() async throws {
        for reply in [
            MockTransport.Reply.response(HTTPResponse(status: 404, body: Data(#"{"message":"Not found."}"#.utf8))),
            .response(HTTPResponse(status: 422, body: Data(#"{"message":"The token field is required.","errors":{"token":["The token field is required."]}}"#.utf8))),
        ] {
            let h = EngineHarness()
            h.transport.enqueue(reply)
            await h.engine.setDeviceToken(Fixtures.tokenBytes)
            await h.engine.flush()
            XCTAssertEqual(h.transport.sentRequests.count, 1)
            XCTAssertTrue(h.sleeper.delays.isEmpty)
        }
    }
}

final class EngineDeviceRequestTests: XCTestCase {
    func testLoginSendsExternalIdAndHash() async throws {
        let h = EngineHarness()
        try await h.registerDevice()
        h.transport.enqueue(Fixtures.identity("user-42", verified: true))
        let result = try await h.engine.login(externalId: "user-42", identityHash: Fixtures.identityHash)
        XCTAssertTrue(result.identityVerified)
        let request = try XCTUnwrap(h.transport.sentRequests.last)
        XCTAssertEqual(request.pathAndMethod, "PUT /api/v1/sdk/devices/\(Fixtures.subscriberId)/identity")
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-Pushee-Device-Secret"), Fixtures.secret)
        XCTAssertJSONEqual(request.jsonBody, ["external_id": "user-42", "identity_hash": Fixtures.identityHash])
    }

    func testLogoutSendsNull() async throws {
        let h = EngineHarness()
        try await h.registerDevice()
        h.transport.enqueue(Fixtures.identity(nil, verified: false))
        _ = try await h.engine.logout()
        XCTAssertEqual(h.transport.sentRequests.last?.bodyString, #"{"external_id":null}"#)
        let externalId = await h.engine.externalId
        XCTAssertNil(externalId)
    }

    func testLoginBeforeRegistrationIsQueuedAndSentAfterwards() async throws {
        let h = EngineHarness()
        do {
            _ = try await h.engine.login(externalId: "user-42", identityHash: Fixtures.identityHash)
            XCTFail("expected queued")
        } catch {
            XCTAssertEqual(error as? PusheeError, .queued(underlying: .notRegistered))
        }
        XCTAssertTrue(h.transport.sentRequests.isEmpty)
        XCTAssertNotNil(try h.secureStore.read(PusheeKeychain.Key.pendingIdentity), "pending identity (with its hash) is kept in the Keychain")

        h.transport.enqueue(Fixtures.registered(201), Fixtures.identity("user-42", verified: true))
        await h.engine.setDeviceToken(Fixtures.tokenBytes)
        await h.engine.flush()
        XCTAssertEqual(h.transport.sentRequests.map(\.pathAndMethod), [
            "POST /api/v1/sdk/devices",
            "PUT /api/v1/sdk/devices/\(Fixtures.subscriberId)/identity",
        ])
        XCTAssertNil(try h.secureStore.read(PusheeKeychain.Key.pendingIdentity))
    }

    func testRejectedHashIsNotRetried() async throws {
        let h = EngineHarness()
        try await h.registerDevice()
        h.transport.enqueue(status: 422, json: #"{"message":"Identity hash is invalid.","errors":{"identity_hash":["Identity hash is invalid."]}}"#)
        do {
            _ = try await h.engine.login(externalId: "user-43", identityHash: Fixtures.identityHash)
            XCTFail("expected 422")
        } catch let error as PusheeError {
            XCTAssertTrue(error.isIdentityHashRejected)
        }
        await h.engine.flush()
        XCTAssertEqual(h.transport.sentRequests.count, 2, "registration + one identity call")
    }

    func testLocalValidationOfIdentity() async throws {
        let h = EngineHarness()
        for (externalId, hash) in [("", nil), (String(repeating: "x", count: 256), nil), ("user\n42", nil), ("user-42", "not-a-hash")] as [(String, String?)] {
            do {
                _ = try await h.engine.login(externalId: externalId, identityHash: hash)
                XCTFail("expected a local error for \(externalId.prefix(10))")
            } catch {
                guard case .invalidArgument = error as? PusheeError else { return XCTFail("\(error)") }
            }
        }
        XCTAssertTrue(h.transport.sentRequests.isEmpty)
    }

    func testReverificationAfterRegistrationUsesTheHashProviderOncePerLaunch() async throws {
        let h = EngineHarness()
        try await h.registerDevice()
        h.transport.enqueue(Fixtures.identity("user-42", verified: false))
        _ = try await h.engine.login(externalId: "user-42", identityHash: nil)

        // Next launch: the project now requires verification and the device is unverified.
        h.relaunch()
        let calls = LockedCounter()
        await h.engine.setIdentityHashProvider { externalId in
            calls.increment()
            XCTAssertEqual(externalId, "user-42")
            return Fixtures.identityHash
        }
        h.transport.enqueue(Fixtures.registered(200, required: true, verified: false), Fixtures.identity("user-42", verified: true))
        await h.engine.start()
        await h.engine.flush()
        XCTAssertEqual(calls.value, 1)
        let last = try XCTUnwrap(h.transport.sentRequests.last)
        XCTAssertEqual(last.pathAndMethod, "PUT /api/v1/sdk/devices/\(Fixtures.subscriberId)/identity")
        XCTAssertJSONEqual(last.jsonBody, ["external_id": "user-42", "identity_hash": Fixtures.identityHash])

        // A second registration in the same launch does not ask again.
        h.platform.status = .authorized
        h.transport.enqueue(Fixtures.registered(200, required: true, verified: false))
        await h.engine.refresh()
        XCTAssertEqual(calls.value, 1)
    }

    func testRequiredVerificationWithoutProviderEmitsAnEvent() async throws {
        let h = EngineHarness()
        try PusheeKeychain(store: h.secureStore).setString("user-42", for: PusheeKeychain.Key.externalId)
        let events = LockedCounter()
        await h.engine.setEventHandler { event in
            if case .identityVerificationNeeded("user-42") = event { events.increment() }
        }
        h.transport.enqueue(Fixtures.registered(201, required: true, verified: false))
        await h.engine.setDeviceToken(Fixtures.tokenBytes)
        await h.engine.flush()
        XCTAssertEqual(events.value, 1)
        XCTAssertEqual(h.transport.sentRequests.count, 1, "no identity call without a hash")
    }

    func testTagsAreSentMergedAndTheResultReturned() async throws {
        let h = EngineHarness()
        try await h.registerDevice()
        h.transport.enqueue(status: 200, json: #"{"tags":{"level":"7","plan":"pro"}}"#)
        let tags = try await h.engine.updateTags(["plan": .set("pro"), "level": .set(7), "old": .remove])
        XCTAssertEqual(tags, ["level": "7", "plan": "pro"])
        XCTAssertEqual(h.transport.sentRequests.last?.bodyString, #"{"tags":{"level":7,"old":null,"plan":"pro"}}"#)
    }

    func testRejectedTagsAreLoggedAsAWarningNotAnError() async throws {
        let h = EngineHarness()
        try await h.registerDevice()
        h.transport.enqueue(status: 200, json: #"{"tags":{"plan":"pro"},"rejected_tags":["level","birthday"]}"#)
        let tags = try await h.engine.updateTags(["plan": .set("pro"), "level": .set("high"), "birthday": .set("soon")])
        XCTAssertEqual(tags, ["plan": "pro"])
        let warnings = h.logs.lines.filter { $0.0 == .warning }.map(\.1)
        XCTAssertEqual(warnings.count, 1)
        XCTAssertTrue(warnings[0].contains("birthday, level"), warnings[0])
        XCTAssertFalse(warnings[0].contains("high"), "values are never logged")
        XCTAssertFalse(h.logs.lines.contains { $0.0 == .error })
    }

    func testTagsAreValidatedLocally() async throws {
        let h = EngineHarness()
        try await h.registerDevice()
        let invalid: [[String: PendingTagChange]] = [
            ["pushee_internal": .set("x")],
            ["Pushee_x": .remove],
            ["bad key": .set("x")],
            [String(repeating: "k", count: 65): .set("x")],
            ["k": .set(.string(String(repeating: "v", count: 257)))],
            Dictionary(uniqueKeysWithValues: (0...100).map { ("k\($0)", PendingTagChange.set("v")) }),
            [:],
        ]
        for changes in invalid {
            do {
                _ = try await h.engine.updateTags(changes)
                XCTFail("expected a local error")
            } catch {
                guard case .invalidArgument = error as? PusheeError else { return XCTFail("\(error)") }
            }
        }
        XCTAssertEqual(h.transport.sentRequests.count, 1, "only the registration")
    }

    func testTagsBeforeRegistrationAreQueuedAndMerged() async throws {
        let h = EngineHarness()
        for changes: [String: PendingTagChange] in [["plan": .set("free")], ["plan": .set("pro"), "beta": .set(true)]] {
            do {
                _ = try await h.engine.updateTags(changes)
                XCTFail("expected queued")
            } catch {
                XCTAssertEqual(error as? PusheeError, .queued(underlying: .notRegistered))
            }
        }
        h.transport.enqueue(Fixtures.registered(201))
        h.transport.enqueue(status: 200, json: #"{"tags":{"beta":"true","plan":"pro"}}"#)
        await h.engine.setDeviceToken(Fixtures.tokenBytes)
        await h.engine.flush()
        XCTAssertEqual(h.transport.sentRequests.last?.bodyString, #"{"tags":{"beta":true,"plan":"pro"}}"#)
    }

    func test401OnTagsRegistersAgainOnceThenRetries() async throws {
        let h = EngineHarness()
        try await h.registerDevice()
        h.transport.enqueue(Fixtures.unauthenticated, Fixtures.registered(200))
        h.transport.enqueue(status: 200, json: #"{"tags":{"plan":"pro"}}"#)
        let tags = try await h.engine.updateTags(["plan": .set("pro")])
        XCTAssertEqual(tags, ["plan": "pro"])
        XCTAssertEqual(h.transport.sentRequests.map(\.pathAndMethod), [
            "POST /api/v1/sdk/devices",
            "PUT /api/v1/sdk/devices/\(Fixtures.subscriberId)/tags",
            "POST /api/v1/sdk/devices",
            "PUT /api/v1/sdk/devices/\(Fixtures.subscriberId)/tags",
        ])
        let reRegistration = h.transport.sentRequests[2].jsonBody
        XCTAssertEqual(reRegistration?["device_secret"] as? String, Fixtures.secret, "same secret")
        XCTAssertEqual(reRegistration?["token"] as? String, Fixtures.tokenHex, "same token")
    }

    func test401AgainAfterReRegistrationGivesUp() async throws {
        let h = EngineHarness()
        try await h.registerDevice()
        h.transport.enqueue(Fixtures.unauthenticated, Fixtures.registered(200), Fixtures.unauthenticated)
        do {
            _ = try await h.engine.updateTags(["plan": .set("pro")])
            XCTFail("expected 401")
        } catch {
            XCTAssertEqual(error as? PusheeError, .unauthenticated)
        }
        await h.engine.flush()
        XCTAssertEqual(h.transport.sentRequests.count, 4, "no loop")
    }

    // MARK: Events and the offline queue

    func testEventIsSentWithTheContractBody() async throws {
        let h = EngineHarness()
        try await h.registerDevice()
        h.transport.enqueue(Fixtures.noContent)
        await h.engine.track(.clicked, notificationId: Fixtures.notificationId, action: "track")
        let request = try XCTUnwrap(h.transport.sentRequests.last)
        XCTAssertJSONEqual(request.jsonBody, ["subscriber": Fixtures.subscriberId, "notification": Fixtures.notificationId, "type": "clicked", "action": "track"])
        let queued = await h.engine.queuedEvents
        XCTAssertTrue(queued.isEmpty)
    }

    func testOfflineEventsSurviveARelaunchAndAreSentWhenOnline() async throws {
        let h = EngineHarness()
        try await h.registerDevice()
        h.transport.enqueue(Fixtures.network, Fixtures.network, Fixtures.network)
        await h.engine.track(.received, notificationId: Fixtures.notificationId, action: nil)
        let queued = await h.engine.queuedEvents
        XCTAssertEqual(queued.count, 1)

        h.relaunch()
        h.clock.advance(60)
        h.transport.enqueue(Fixtures.registered(200), Fixtures.noContent)
        await h.engine.start()
        XCTAssertEqual(h.transport.sentRequests.suffix(2).map(\.pathAndMethod), ["POST /api/v1/sdk/devices", "POST /api/v1/sdk/events"])
        let remaining = await h.engine.queuedEvents
        XCTAssertTrue(remaining.isEmpty)
    }

    func testOldEventsAreDropped() async throws {
        let h = EngineHarness { $0.eventMaxAge = 600 }
        try await h.registerDevice()
        h.transport.enqueue(Fixtures.network, Fixtures.network, Fixtures.network)
        await h.engine.track(.received, notificationId: Fixtures.notificationId, action: nil)
        h.clock.advance(601)
        await h.engine.flush()
        XCTAssertEqual(h.transport.sentRequests.count, 4, "nothing sent after expiry")
    }

    func testEventsBeforeRegistrationWaitForIt() async throws {
        let h = EngineHarness()
        await h.engine.track(.clicked, notificationId: Fixtures.notificationId, action: nil)
        XCTAssertTrue(h.transport.sentRequests.isEmpty)
        h.transport.enqueue(Fixtures.registered(201), Fixtures.noContent)
        await h.engine.setDeviceToken(Fixtures.tokenBytes)
        await h.engine.flush()
        XCTAssertEqual(h.transport.sentRequests.map(\.pathAndMethod), ["POST /api/v1/sdk/devices", "POST /api/v1/sdk/events"])
    }

    func testRejectedEventIsDroppedNotRetried() async throws {
        let h = EngineHarness()
        try await h.registerDevice()
        h.transport.enqueue(status: 422, json: #"{"message":"The selected type is invalid.","errors":{"type":["The selected type is invalid."]}}"#)
        await h.engine.track(.received, notificationId: Fixtures.notificationId, action: nil)
        await h.engine.flush()
        XCTAssertEqual(h.transport.sentRequests.count, 2)
        let queued = await h.engine.queuedEvents
        XCTAssertTrue(queued.isEmpty)
    }

    func testEventsQueuedByTheExtensionAreFlushedByTheApp() async throws {
        let h = EngineHarness()
        try await h.registerDevice()
        EventQueueStore(store: h.keyValueStore).append(PendingEvent(notificationId: "from-extension", type: .received, action: nil, createdAt: h.clock.now), now: h.clock.now)
        h.transport.enqueue(Fixtures.noContent)
        await h.engine.flush()
        XCTAssertEqual(h.transport.sentRequests.last?.jsonBody?["notification"] as? String, "from-extension")
    }
}

/// Contract rule 6: never log the secret, the push token, the app key (and the identity hash).
final class SecretLoggingTests: XCTestCase {
    func testNoSecretAppearsInAnyLogLine() async throws {
        let h = EngineHarness()
        h.transport.enqueue(Fixtures.network, Fixtures.serverError(), Fixtures.registered(201))
        await h.engine.setDeviceToken(Fixtures.tokenBytes)
        h.transport.enqueue(status: 422, json: #"{"message":"Identity hash is invalid.","errors":{"identity_hash":["Identity hash is invalid."]}}"#)
        _ = try? await h.engine.login(externalId: "user-43", identityHash: Fixtures.identityHash)
        h.transport.enqueue(Fixtures.unauthenticated, Fixtures.unauthenticated)
        _ = try? await h.engine.updateTags(["plan": .set("pro")])
        h.transport.enqueue(Fixtures.network, Fixtures.network, Fixtures.network)
        await h.engine.track(.received, notificationId: Fixtures.notificationId, action: nil)
        h.transport.enqueue(Fixtures.limitReached)
        await h.engine.setPushToken(Fixtures.rotatedTokenHex)

        let log = h.logs.all
        XCTAssertFalse(h.logs.lines.isEmpty)
        for secret in [Fixtures.secret, Fixtures.tokenHex, Fixtures.tokenHex.uppercased(), Fixtures.rotatedTokenHex, Fixtures.appKey, Fixtures.identityHash] {
            XCTAssertFalse(log.contains(secret), "a log line contains a secret value")
        }
    }

    func testRedactorIsASecondLineOfDefence() {
        let logs = LogCapture()
        let logger = PusheeLogger(minimumLevel: .debug, handler: logs.handler)
        logger.redactor.register(Fixtures.secret)
        logger.redactor.register("short")
        logger.error("oops \(Fixtures.secret) short")
        XCTAssertEqual(logs.lines.first?.1, "oops <redacted> short")
    }

    func testLogLevelFilters() {
        let logs = LogCapture()
        let logger = PusheeLogger(minimumLevel: .warning, handler: logs.handler)
        logger.debug("d"); logger.info("i"); logger.warning("w"); logger.error("e")
        XCTAssertEqual(logs.lines.map(\.1), ["w", "e"])
        let silent = PusheeLogger(minimumLevel: .none, handler: logs.handler)
        silent.error("x")
        XCTAssertEqual(logs.lines.count, 2)
    }
}

final class LockedCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.lock(); defer { lock.unlock() }; return count }
    func increment() { lock.lock(); count += 1; lock.unlock() }
}
