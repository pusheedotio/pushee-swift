import XCTest
@testable import Pushee
@testable import PusheeCore

final class LiveActivityEngineTests: XCTestCase {
    static let activityId = "order-1042"
    static let activityType = "DeliveryAttributes"
    static let token = "aabbccddeeff00112233445566778899"
    static let rotatedToken = "99887766554433221100ffeeddccbbaa"
    static var activityPath: String { "/api/v1/sdk/devices/\(Fixtures.subscriberId)/live-activities/\(activityId)" }
    static var pushToStartPath: String { "/api/v1/sdk/devices/\(Fixtures.subscriberId)/live-activity-types/\(activityType)/push-to-start" }
    static let ok = MockTransport.Reply.response(HTTPResponse(status: 200, body: Data("{}".utf8)))

    func liveActivityRequests(_ h: EngineHarness) -> [String] {
        h.transport.sentRequests.map(\.pathAndMethod).filter { $0.contains("/live-activit") }
    }

    func expectQueued(file: StaticString = #filePath, line: UInt = #line, _ body: () async throws -> Void) async {
        do {
            try await body()
            XCTFail("expected queued", file: file, line: line)
        } catch {
            XCTAssertEqual(error as? PusheeError, .queued(underlying: .notRegistered), file: file, line: line)
        }
    }

    // MARK: Update tokens

    func testEnterSendsTheTokenAndSkipsAnUnchangedOne() async throws {
        let h = EngineHarness()
        try await h.registerDevice()
        h.transport.enqueue(Self.ok)
        try await h.engine.enterLiveActivity(activityId: Self.activityId, activityType: Self.activityType, token: Self.token.uppercased())

        let request = try XCTUnwrap(h.transport.sentRequests.last)
        XCTAssertEqual(request.pathAndMethod, "PUT \(Self.activityPath)")
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-Pushee-Device-Secret"), Fixtures.secret)
        XCTAssertJSONEqual(request.jsonBody, ["activity_type": Self.activityType, "token": Self.token])

        try await h.engine.enterLiveActivity(activityId: Self.activityId, activityType: Self.activityType, token: Self.token)
        XCTAssertEqual(h.transport.sentRequests.count, 2, "the unchanged token is not sent again")

        h.relaunch()
        h.transport.enqueue(Fixtures.registered(200))
        await h.engine.start()
        try await h.engine.enterLiveActivity(activityId: Self.activityId, activityType: Self.activityType, token: Self.token)
        XCTAssertEqual(liveActivityRequests(h).count, 1, "the sent state survives a relaunch")
    }

    func testRotatedTokenIsSentAgain() async throws {
        let h = EngineHarness()
        try await h.registerDevice()
        h.transport.enqueue(Self.ok, Self.ok)
        try await h.engine.enterLiveActivity(activityId: Self.activityId, activityType: Self.activityType, token: Self.token)
        try await h.engine.enterLiveActivity(activityId: Self.activityId, activityType: Self.activityType, token: Self.rotatedToken)
        XCTAssertEqual(liveActivityRequests(h), ["PUT \(Self.activityPath)", "PUT \(Self.activityPath)"])
        XCTAssertEqual(h.transport.sentRequests.last?.jsonBody?["token"] as? String, Self.rotatedToken)
    }

    func testEnterBeforeRegistrationWaitsForTheSubscriberId() async throws {
        let h = EngineHarness()
        await expectQueued {
            try await h.engine.enterLiveActivity(activityId: Self.activityId, activityType: Self.activityType, token: Self.token)
        }
        XCTAssertTrue(h.transport.sentRequests.isEmpty)

        // Survives a relaunch, then goes out after the registration.
        h.relaunch()
        h.transport.enqueue(Fixtures.registered(201), Self.ok)
        await h.engine.setDeviceToken(Fixtures.tokenBytes)
        await h.engine.flush()
        XCTAssertEqual(h.transport.sentRequests.map(\.pathAndMethod), ["POST /api/v1/sdk/devices", "PUT \(Self.activityPath)"])
        let needsDelivery = await h.engine.liveActivitiesNeedDelivery
        XCTAssertFalse(needsDelivery)
    }

    func testExitSendsDelete() async throws {
        let h = EngineHarness()
        try await h.registerDevice()
        h.transport.enqueue(Self.ok, Fixtures.noContent)
        try await h.engine.enterLiveActivity(activityId: Self.activityId, activityType: Self.activityType, token: Self.token)
        try await h.engine.exitLiveActivity(activityId: Self.activityId)
        XCTAssertEqual(liveActivityRequests(h), ["PUT \(Self.activityPath)", "DELETE \(Self.activityPath)"])
        XCTAssertNil(h.transport.sentRequests.last?.httpBody)
        let state = await h.engine.liveActivities
        XCTAssertEqual(state.wanted, [:])
        XCTAssertEqual(state.sent, [:])
        XCTAssertEqual(state.exits, [])
    }

    func testExitOfAnUnknownActivityStillSendsDelete() async throws {
        let h = EngineHarness()
        try await h.registerDevice()
        h.transport.enqueue(Fixtures.noContent)
        try await h.engine.exitLiveActivity(activityId: Self.activityId)
        XCTAssertEqual(liveActivityRequests(h), ["DELETE \(Self.activityPath)"])
    }

    func testEnterThenExitBeforeRegistrationSendsNothing() async throws {
        let h = EngineHarness()
        await expectQueued {
            try await h.engine.enterLiveActivity(activityId: Self.activityId, activityType: Self.activityType, token: Self.token)
        }
        try await h.engine.exitLiveActivity(activityId: Self.activityId)
        h.transport.enqueue(Fixtures.registered(201))
        await h.engine.setDeviceToken(Fixtures.tokenBytes)
        await h.engine.flush()
        XCTAssertEqual(liveActivityRequests(h), [], "a token that never reached the server needs no DELETE")
    }

    func testExitWhileTheTokenIsBeingSentDeletesItAfterwards() async throws {
        let h = EngineHarness()
        try await h.registerDevice()
        h.transport.delay = 0.05
        h.transport.enqueue(Self.ok, Fixtures.noContent)
        let engine = h.engine!
        async let entered: Void = engine.enterLiveActivity(activityId: Self.activityId, activityType: Self.activityType, token: Self.token)
        try await Task.sleep(nanoseconds: 10_000_000)
        try await engine.exitLiveActivity(activityId: Self.activityId)
        try await entered
        XCTAssertEqual(liveActivityRequests(h), ["PUT \(Self.activityPath)", "DELETE \(Self.activityPath)"])
        let state = await engine.liveActivities
        XCTAssertEqual(state, LiveActivityState(sentSubscriber: Fixtures.subscriberId))
    }

    func testTransientFailureIsQueuedAndSentOnFlush() async throws {
        let h = EngineHarness()
        try await h.registerDevice()
        h.transport.enqueue(Fixtures.network, Fixtures.network, Fixtures.network)
        do {
            try await h.engine.enterLiveActivity(activityId: Self.activityId, activityType: Self.activityType, token: Self.token)
            XCTFail("expected queued")
        } catch {
            XCTAssertEqual(error as? PusheeError, .queued(underlying: .network))
        }
        XCTAssertEqual(liveActivityRequests(h).count, 3, "maxImmediateAttempts")
        h.transport.enqueue(Self.ok)
        await h.engine.flush()
        XCTAssertEqual(liveActivityRequests(h).count, 4)
        let needsDelivery = await h.engine.liveActivitiesNeedDelivery
        XCTAssertFalse(needsDelivery)
    }

    func testRejectedTokenIsDroppedNotRetried() async throws {
        let h = EngineHarness()
        try await h.registerDevice()
        h.transport.enqueue(.response(HTTPResponse(status: 422, body: Data(#"{"message":"The token field is invalid.","errors":{"token":["invalid"]}}"#.utf8))))
        do {
            try await h.engine.enterLiveActivity(activityId: Self.activityId, activityType: Self.activityType, token: Self.token)
            XCTFail("expected 422")
        } catch {
            guard case .validation = error as? PusheeError else { return XCTFail("\(error)") }
        }
        await h.engine.flush()
        XCTAssertEqual(liveActivityRequests(h).count, 1, "no loop")
    }

    func test401RegistersAgainOnceThenRetries() async throws {
        let h = EngineHarness()
        try await h.registerDevice()
        h.transport.enqueue(Fixtures.unauthenticated, Fixtures.registered(200), Self.ok)
        try await h.engine.enterLiveActivity(activityId: Self.activityId, activityType: Self.activityType, token: Self.token)
        XCTAssertEqual(h.transport.sentRequests.map(\.pathAndMethod), [
            "POST /api/v1/sdk/devices",
            "PUT \(Self.activityPath)",
            "POST /api/v1/sdk/devices",
            "PUT \(Self.activityPath)",
        ])
    }

    func testNewSubscriberIdGetsTheTokensAgain() async throws {
        let h = EngineHarness()
        try await h.registerDevice()
        h.transport.enqueue(Self.ok, Self.ok)
        try await h.engine.enterLiveActivity(activityId: Self.activityId, activityType: Self.activityType, token: Self.token)
        try await h.engine.setPushToStartToken(Self.token, activityType: Self.activityType)

        let newId = "01jc5x3k9m2v7n4q8r6t0y1new"
        h.relaunch()
        h.transport.enqueue(Fixtures.registered(201, id: newId), Self.ok, Self.ok)
        await h.engine.start()
        XCTAssertEqual(Array(liveActivityRequests(h).suffix(2)), [
            "PUT /api/v1/sdk/devices/\(newId)/live-activities/\(Self.activityId)",
            "PUT /api/v1/sdk/devices/\(newId)/live-activity-types/\(Self.activityType)/push-to-start",
        ])
    }

    // MARK: Push to start

    func testPushToStartSetSkipAndRemove() async throws {
        let h = EngineHarness()
        try await h.registerDevice()
        h.transport.enqueue(Self.ok, Fixtures.noContent)
        try await h.engine.setPushToStartToken(Self.token, activityType: Self.activityType)
        XCTAssertEqual(h.transport.sentRequests.last?.bodyString, #"{"token":"\#(Self.token)"}"#)
        try await h.engine.setPushToStartToken(Self.token, activityType: Self.activityType)
        try await h.engine.removePushToStartToken(activityType: Self.activityType)
        XCTAssertEqual(liveActivityRequests(h), ["PUT \(Self.pushToStartPath)", "DELETE \(Self.pushToStartPath)"])
        let state = await h.engine.liveActivities
        XCTAssertEqual(state.pushToStartWanted, [:])
        XCTAssertEqual(state.pushToStartSent, [:])
        XCTAssertEqual(state.pushToStartRemovals, [])
    }

    func testPushToStartBeforeRegistrationIsQueued() async throws {
        let h = EngineHarness()
        await expectQueued {
            try await h.engine.setPushToStartToken(Self.token, activityType: Self.activityType)
        }
        h.transport.enqueue(Fixtures.registered(201), Self.ok)
        await h.engine.setDeviceToken(Fixtures.tokenBytes)
        await h.engine.flush()
        XCTAssertEqual(liveActivityRequests(h), ["PUT \(Self.pushToStartPath)"])
    }

    // MARK: Validation

    func testInvalidArgumentsAreRejectedLocally() async throws {
        let h = EngineHarness()
        try await h.registerDevice()
        let engine = h.engine!
        let calls: [() async throws -> Void] = [
            { try await engine.enterLiveActivity(activityId: "", activityType: Self.activityType, token: Self.token) },
            { try await engine.enterLiveActivity(activityId: "has space", activityType: Self.activityType, token: Self.token) },
            { try await engine.enterLiveActivity(activityId: "a/b", activityType: Self.activityType, token: Self.token) },
            { try await engine.enterLiveActivity(activityId: String(repeating: "a", count: 129), activityType: Self.activityType, token: Self.token) },
            { try await engine.enterLiveActivity(activityId: Self.activityId, activityType: "1Type", token: Self.token) },
            { try await engine.enterLiveActivity(activityId: Self.activityId, activityType: "Generic<Int>", token: Self.token) },
            { try await engine.enterLiveActivity(activityId: Self.activityId, activityType: Self.activityType, token: "abc") },
            { try await engine.enterLiveActivity(activityId: Self.activityId, activityType: Self.activityType, token: String(repeating: "z", count: 32)) },
            { try await engine.enterLiveActivity(activityId: Self.activityId, activityType: Self.activityType, token: String(repeating: "a", count: 401)) },
            { try await engine.exitLiveActivity(activityId: "") },
            { try await engine.setPushToStartToken(Self.token, activityType: "") },
            { try await engine.setPushToStartToken("nothex", activityType: Self.activityType) },
            { try await engine.removePushToStartToken(activityType: "bad-type") },
        ]
        for (index, call) in calls.enumerated() {
            do {
                try await call()
                XCTFail("call \(index): expected a local error")
            } catch {
                guard case .invalidArgument = error as? PusheeError else { return XCTFail("call \(index): \(error)") }
            }
        }
        XCTAssertEqual(h.transport.sentRequests.count, 1, "only the registration")
    }

    func testValidIdsAndTypesPass() throws {
        try PusheeValidation.validateLiveActivityId("a")
        try PusheeValidation.validateLiveActivityId("Order_1042.v2:eu-west")
        try PusheeValidation.validateLiveActivityId(String(repeating: "a", count: 128))
        try PusheeValidation.validateLiveActivityType("_Private")
        try PusheeValidation.validateLiveActivityType("PusheeLiveActivityAttributes")
        try PusheeValidation.validateLiveActivityType("Module.Type_2")
        XCTAssertEqual(try PusheeValidation.normalizeLiveActivityToken(" ABCDEF0123456789 "), "abcdef0123456789")
    }

    func testLiveActivityTokensAreNotLogged() async throws {
        let h = EngineHarness()
        try await h.registerDevice()
        h.transport.enqueue(.response(HTTPResponse(status: 422, body: Data(#"{"message":"bad \#(Self.token)"}"#.utf8))))
        try? await h.engine.enterLiveActivity(activityId: Self.activityId, activityType: Self.activityType, token: Self.token)
        XCTAssertFalse(h.logs.all.contains(Self.token))
    }
}
