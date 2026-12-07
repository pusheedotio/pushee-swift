import XCTest
@testable import Pushee
@testable import PusheeCore

extension Fixtures {
    static var customEventsPath: String { "POST /api/v1/sdk/devices/\(subscriberId)/events" }
    static func accepted(_ count: Int) -> MockTransport.Reply {
        .response(HTTPResponse(status: 200, body: Data(#"{"accepted":\#(count)}"#.utf8)))
    }
}

extension URLRequest {
    var customEvents: [[String: Any]] { (jsonBody?["events"] as? [[String: Any]]) ?? [] }
}

/// Local checks of `trackEvent(name:properties:value:)`, mirroring the server's rules.
final class CustomEventValidationTests: XCTestCase {
    func testEventNames() {
        for valid in ["purchase", "level_up", "a", "Checkout.Step:2-b", String(repeating: "x", count: 64), "pushee", "my_pushee_event"] {
            XCTAssertNoThrow(try PusheeValidation.validateEventName(valid), valid)
        }
        for invalid in ["", String(repeating: "x", count: 65), "has space", "émoji", "slash/name", "pushee_open", "PUSHEE_open", "Pushee_Open"] {
            XCTAssertThrowsError(try PusheeValidation.validateEventName(invalid), invalid) { error in
                guard case .invalidArgument = error as? PusheeError else { return XCTFail("expected invalidArgument") }
            }
        }
    }

    func testPropertyCountKeysAndValues() {
        let twenty = Dictionary(uniqueKeysWithValues: (1...20).map { ("k\($0)", PusheeEventProperty.int($0)) })
        XCTAssertNoThrow(try PusheeValidation.validateEventProperties(twenty))
        var twentyOne = twenty
        twentyOne["k21"] = 21
        XCTAssertThrowsError(try PusheeValidation.validateEventProperties(twentyOne))

        XCTAssertNoThrow(try PusheeValidation.validateEventProperties(["s": .string(String(repeating: "a", count: 256)), "n": nil, "b": true, "d": 1.5]))
        XCTAssertThrowsError(try PusheeValidation.validateEventProperties(["s": .string(String(repeating: "a", count: 257))]))
        XCTAssertThrowsError(try PusheeValidation.validateEventProperties(["bad key": "x"]))
        XCTAssertThrowsError(try PusheeValidation.validateEventProperties(["": "x"]))
        XCTAssertThrowsError(try PusheeValidation.validateEventProperties([String(repeating: "k", count: 65): "x"]))
        XCTAssertThrowsError(try PusheeValidation.validateEventProperties(["d": .double(.nan)]))
        XCTAssertThrowsError(try PusheeValidation.validateEventProperties(["d": .double(.infinity)]))
    }

    func testNestedUntypedValuesAreRejected() {
        XCTAssertThrowsError(try PusheeValidation.eventProperties(from: ["nested": ["a": 1]]))
        XCTAssertThrowsError(try PusheeValidation.eventProperties(from: ["list": [1, 2]]))
        XCTAssertThrowsError(try PusheeValidation.eventProperties(from: ["date": Date()]))
    }

    func testUntypedValuesFromJSONKeepTheirTypes() throws {
        let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(#"{"sku":"A-1","price":9.99,"qty":2,"gift":false,"note":null}"#.utf8)) as? [String: Any])
        let properties = try PusheeValidation.eventProperties(from: json)
        XCTAssertEqual(properties, ["sku": "A-1", "price": 9.99, "qty": 2, "gift": false, "note": nil])
        let swift = try PusheeValidation.eventProperties(from: ["flag": true, "count": 3, "ratio": 0.5])
        XCTAssertEqual(swift, ["flag": .bool(true), "count": .int(3), "ratio": .double(0.5)])
    }

    func testValueBounds() {
        for valid in [0, 9.99, -5, 1_000_000_000, -1_000_000_000] as [Double] {
            XCTAssertNoThrow(try PusheeValidation.validateEventValue(valid), "\(valid)")
        }
        for invalid in [1_000_000_000.5, -1_000_000_001, .infinity, -.infinity, .nan] as [Double] {
            XCTAssertThrowsError(try PusheeValidation.validateEventValue(invalid), "\(invalid)")
        }
    }

    func testInvalidEventsAreRejectedAtTrackTimeAndNeverQueued() async throws {
        let h = EngineHarness()
        try await h.registerDevice()
        let tooMany = Dictionary(uniqueKeysWithValues: (1...21).map { ("k\($0)", PusheeEventProperty.int($0)) })
        for (name, properties, value) in [
            ("pushee_open", nil, nil),
            ("bad name", nil, nil),
            ("ok", tooMany, nil),
            ("ok", nil, 2e9),
        ] as [(String, [String: PusheeEventProperty]?, Double?)] {
            do {
                try await h.engine.trackCustomEvent(name: name, properties: properties, value: value)
                XCTFail("expected invalidArgument for \(name)")
            } catch {
                guard case .invalidArgument = error as? PusheeError else { return XCTFail("expected invalidArgument, got \(error)") }
            }
        }
        XCTAssertEqual(h.transport.sentRequests.count, 1, "only the registration")
        let queued = await h.engine.queuedCustomEvents
        XCTAssertTrue(queued.isEmpty)
    }
}

/// The request of `POST /api/v1/sdk/devices/{id}/events`.
final class CustomEventWireTests: XCTestCase {
    func testRequestShapePathAndHeaders() async throws {
        let transport = MockTransport()
        let client = PusheeAPIClient(endpoint: PusheeEndpoint(appKey: Fixtures.appKey), transport: transport)
        transport.enqueue(Fixtures.accepted(2))
        let now = Date()
        let accepted = try await client.sendCustomEvents(subscriberId: Fixtures.subscriberId, deviceSecret: Fixtures.secret, events: [
            PendingCustomEvent(name: "purchase", properties: ["sku": "A-1", "price": 9.99, "gift": false], value: 9.99, notificationId: Fixtures.notificationId, createdAt: now),
            PendingCustomEvent(name: "level_up", properties: nil, value: nil, notificationId: nil, createdAt: now),
        ])
        XCTAssertEqual(accepted, 2)
        let request = try XCTUnwrap(transport.sentRequests.first)
        XCTAssertEqual(request.pathAndMethod, Fixtures.customEventsPath)
        XCTAssertEqual(request.url?.absoluteString, "https://pushee.io/api/v1/sdk/devices/\(Fixtures.subscriberId)/events")
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-Pushee-App-Key"), Fixtures.appKey)
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-Pushee-Device-Secret"), Fixtures.secret)
        XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Accept"), "application/json")
        XCTAssertEqual(
            request.bodyString,
            #"{"events":[{"name":"purchase","notification":"\#(Fixtures.notificationId)","properties":{"gift":false,"price":9.99,"sku":"A-1"},"value":9.99},{"name":"level_up"}]}"#,
            "no timestamp, no local id; empty optional fields omitted"
        )
    }

    func testNullPropertyIsSentAsNull() async throws {
        let transport = MockTransport()
        let client = PusheeAPIClient(endpoint: PusheeEndpoint(appKey: Fixtures.appKey), transport: transport)
        transport.enqueue(Fixtures.accepted(1))
        try await client.sendCustomEvents(subscriberId: Fixtures.subscriberId, deviceSecret: Fixtures.secret, events: [
            PendingCustomEvent(name: "x", properties: ["coupon": nil, "qty": 3], value: nil, notificationId: nil, createdAt: Date()),
        ])
        XCTAssertEqual(transport.sentRequests.first?.bodyString, #"{"events":[{"name":"x","properties":{"coupon":null,"qty":3}}]}"#)
    }

    func testMoreThanFiftyPerRequestIsRefusedLocally() async {
        let transport = MockTransport()
        let client = PusheeAPIClient(endpoint: PusheeEndpoint(appKey: Fixtures.appKey), transport: transport)
        let events = (0..<51).map { PendingCustomEvent(name: "e\($0)", properties: nil, value: nil, notificationId: nil, createdAt: Date()) }
        do {
            try await client.sendCustomEvents(subscriberId: Fixtures.subscriberId, deviceSecret: Fixtures.secret, events: events)
            XCTFail("expected invalidArgument")
        } catch {}
        XCTAssertTrue(transport.sentRequests.isEmpty)
    }
}

/// Queueing, batching, retries and attribution in the engine.
final class CustomEventEngineTests: XCTestCase {
    func testEventIsSentAndRemovedFromTheQueue() async throws {
        let h = EngineHarness()
        try await h.registerDevice()
        h.transport.enqueue(Fixtures.accepted(1))
        try await h.engine.trackCustomEvent(name: "purchase", properties: ["sku": "A-1"], value: 9.99)
        let request = try XCTUnwrap(h.transport.sentRequests.last)
        XCTAssertEqual(request.pathAndMethod, Fixtures.customEventsPath)
        XCTAssertJSONEqual(request.jsonBody, ["events": [["name": "purchase", "properties": ["sku": "A-1"], "value": 9.99]]])
        let queued = await h.engine.queuedCustomEvents
        XCTAssertTrue(queued.isEmpty)
    }

    func testEventsBeforeRegistrationWaitAndAreBatchedByFifty() async throws {
        let h = EngineHarness()
        for index in 0..<120 {
            try await h.engine.trackCustomEvent(name: "e\(index)", properties: nil, value: nil)
        }
        XCTAssertTrue(h.transport.sentRequests.isEmpty, "nothing before registration")
        let queued = await h.engine.queuedCustomEvents
        XCTAssertEqual(queued.count, 120)

        h.transport.enqueue(Fixtures.registered(201), Fixtures.accepted(50), Fixtures.accepted(50), Fixtures.accepted(20))
        await h.engine.setDeviceToken(Fixtures.tokenBytes)
        await h.engine.flush()

        let requests = h.transport.sentRequests
        XCTAssertEqual(requests.map(\.pathAndMethod), ["POST /api/v1/sdk/devices", Fixtures.customEventsPath, Fixtures.customEventsPath, Fixtures.customEventsPath])
        XCTAssertEqual(requests.dropFirst().map(\.customEvents.count), [50, 50, 20])
        let names = requests.dropFirst().flatMap { $0.customEvents.compactMap { $0["name"] as? String } }
        XCTAssertEqual(names, (0..<120).map { "e\($0)" }, "in order, each once")
        let remaining = await h.engine.queuedCustomEvents
        XCTAssertTrue(remaining.isEmpty)
    }

    func test422DropsTheBatchWithoutRetryAndLogsOnce() async throws {
        let h = EngineHarness()
        try await h.registerDevice()
        h.transport.enqueue(status: 422, json: #"{"message":"The events.0.name field format is invalid.","errors":{"events.0.name":["The events.0.name field format is invalid."]}}"#)
        try await h.engine.trackCustomEvent(name: "purchase", properties: nil, value: nil)
        await h.engine.flush()
        XCTAssertEqual(h.transport.sentRequests.count, 2, "registration + one events request, no retry")
        XCTAssertTrue(h.sleeper.delays.isEmpty)
        let queued = await h.engine.queuedCustomEvents
        XCTAssertTrue(queued.isEmpty)
        XCTAssertEqual(h.logs.lines.filter { $0.1.contains("Dropping 1 custom event") }.count, 1)
    }

    func test5xxIsRetriedWithBackoff() async throws {
        let h = EngineHarness()
        try await h.registerDevice()
        h.transport.enqueue(Fixtures.serverError(503), Fixtures.serverError(500), Fixtures.accepted(1))
        try await h.engine.trackCustomEvent(name: "purchase", properties: nil, value: 1)
        XCTAssertEqual(h.transport.sentRequests.dropFirst().map(\.pathAndMethod), Array(repeating: Fixtures.customEventsPath, count: 3))
        XCTAssertEqual(h.sleeper.delays, [0.75, 1.5])
        let queued = await h.engine.queuedCustomEvents
        XCTAssertTrue(queued.isEmpty)
    }

    func testExhaustedRetriesKeepTheEventForTheNextFlush() async throws {
        let h = EngineHarness()
        try await h.registerDevice()
        h.transport.enqueue(Fixtures.network, Fixtures.serverError(), Fixtures.network)
        try await h.engine.trackCustomEvent(name: "purchase", properties: nil, value: nil)
        let queued = await h.engine.queuedCustomEvents
        XCTAssertEqual(queued.map(\.name), ["purchase"])
        h.transport.enqueue(Fixtures.accepted(1))
        await h.engine.flush()
        XCTAssertEqual(h.transport.sentRequests.count, 5)
        let remaining = await h.engine.queuedCustomEvents
        XCTAssertTrue(remaining.isEmpty)
    }

    func test429WaitsForRetryAfter() async throws {
        let h = EngineHarness()
        try await h.registerDevice()
        h.transport.enqueue(Fixtures.rateLimited(retryAfter: "3"), Fixtures.accepted(1))
        try await h.engine.trackCustomEvent(name: "purchase", properties: nil, value: nil)
        XCTAssertEqual(h.transport.sentRequests.count, 3)
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(h.sleeper.delays.first), 3)
    }

    func test401RegistersAgainOnceThenRetries() async throws {
        let h = EngineHarness()
        try await h.registerDevice()
        h.transport.enqueue(Fixtures.unauthenticated, Fixtures.registered(200), Fixtures.accepted(1))
        try await h.engine.trackCustomEvent(name: "purchase", properties: nil, value: nil)
        XCTAssertEqual(h.transport.sentRequests.dropFirst().map(\.pathAndMethod), [Fixtures.customEventsPath, "POST /api/v1/sdk/devices", Fixtures.customEventsPath])
        let queued = await h.engine.queuedCustomEvents
        XCTAssertTrue(queued.isEmpty)
    }

    func test401AgainAfterReRegistrationDropsTheBatch() async throws {
        let h = EngineHarness()
        try await h.registerDevice()
        h.transport.enqueue(Fixtures.unauthenticated, Fixtures.registered(200), Fixtures.unauthenticated)
        try await h.engine.trackCustomEvent(name: "purchase", properties: nil, value: nil)
        await h.engine.flush()
        XCTAssertEqual(h.transport.sentRequests.count, 4, "no loop")
        let queued = await h.engine.queuedCustomEvents
        XCTAssertTrue(queued.isEmpty)
    }

    func testQueuedEventsSurviveARelaunch() async throws {
        let h = EngineHarness()
        try await h.registerDevice()
        h.transport.enqueue(Fixtures.network, Fixtures.network, Fixtures.network)
        try await h.engine.trackCustomEvent(name: "purchase", properties: ["sku": "A-1", "price": 9.99], value: 9.99)

        h.relaunch()
        h.clock.advance(3600)
        h.transport.enqueue(Fixtures.registered(200), Fixtures.accepted(1))
        await h.engine.start()
        let requests = h.transport.sentRequests
        XCTAssertEqual(requests.suffix(2).map(\.pathAndMethod), ["POST /api/v1/sdk/devices", Fixtures.customEventsPath])
        XCTAssertJSONEqual(requests.last?.jsonBody, ["events": [["name": "purchase", "properties": ["sku": "A-1", "price": 9.99], "value": 9.99]]])
        let remaining = await h.engine.queuedCustomEvents
        XCTAssertTrue(remaining.isEmpty)
    }

    func testEventsOlderThanADayAreDropped() async throws {
        let h = EngineHarness()
        try await h.registerDevice()
        h.transport.enqueue(Fixtures.network, Fixtures.network, Fixtures.network)
        try await h.engine.trackCustomEvent(name: "purchase", properties: nil, value: nil)
        h.clock.advance(24 * 3600 + 1)
        await h.engine.flush()
        XCTAssertEqual(h.transport.sentRequests.count, 4, "nothing sent after expiry")
        let queued = await h.engine.queuedCustomEvents
        XCTAssertTrue(queued.isEmpty)
    }

    func testQueueIsBoundedAndKeepsTheNewest() async throws {
        let h = EngineHarness { $0.customEventMaxCount = 3 }
        for index in 0..<5 {
            try await h.engine.trackCustomEvent(name: "e\(index)", properties: nil, value: nil)
        }
        let queued = await h.engine.queuedCustomEvents
        XCTAssertEqual(queued.map(\.name), ["e2", "e3", "e4"])
    }

    // MARK: Attribution

    func testEventWithinADayOfAnOpenCarriesTheNotification() async throws {
        let h = EngineHarness()
        try await h.registerDevice()
        h.transport.enqueue(Fixtures.noContent)
        await h.engine.track(.clicked, notificationId: Fixtures.notificationId, action: nil)

        h.clock.advance(24 * 3600 - 1)
        h.transport.enqueue(Fixtures.accepted(1))
        try await h.engine.trackCustomEvent(name: "purchase", properties: nil, value: 9.99)
        XCTAssertEqual(h.transport.sentRequests.last?.customEvents.first?["notification"] as? String, Fixtures.notificationId)

        h.clock.advance(2)
        h.transport.enqueue(Fixtures.accepted(1))
        try await h.engine.trackCustomEvent(name: "purchase", properties: nil, value: 9.99)
        XCTAssertEqual(h.transport.sentRequests.last?.pathAndMethod, Fixtures.customEventsPath)
        XCTAssertNil(h.transport.sentRequests.last?.customEvents.first?["notification"], "outside the 24 h window")
    }

    func testAttributionUsesTheLatestOpenAndSurvivesARelaunch() async throws {
        let h = EngineHarness()
        try await h.registerDevice()
        h.transport.enqueue(Fixtures.noContent, Fixtures.noContent, Fixtures.noContent)
        await h.engine.track(.clicked, notificationId: "first", action: nil)
        await h.engine.track(.opened, notificationId: "second", action: nil)
        await h.engine.track(.received, notificationId: "received-only", action: nil)

        h.relaunch()
        h.transport.enqueue(Fixtures.registered(200))
        await h.engine.start()
        h.transport.enqueue(Fixtures.accepted(1))
        try await h.engine.trackCustomEvent(name: "level_up", properties: nil, value: nil)
        XCTAssertEqual(h.transport.sentRequests.last?.customEvents.first?["notification"] as? String, "second", "received does not count as an open")
    }

    func testAttributionIsFixedWhenTheEventIsTrackedNotWhenItIsSent() async throws {
        let h = EngineHarness { $0.customEventMaxAge = 48 * 3600 }
        h.engine.recordOpen(notificationId: Fixtures.notificationId)
        h.clock.advance(3600)
        try await h.engine.trackCustomEvent(name: "purchase", properties: nil, value: nil) // not registered yet: queued
        XCTAssertTrue(h.transport.sentRequests.isEmpty)
        h.clock.advance(30 * 3600)
        h.transport.enqueue(Fixtures.registered(201), Fixtures.accepted(1))
        await h.engine.setDeviceToken(Fixtures.tokenBytes)
        await h.engine.flush()
        XCTAssertEqual(h.transport.sentRequests.last?.customEvents.first?["notification"] as? String, Fixtures.notificationId)
    }
}

/// The public facade.
final class CustomEventFacadeTests: XCTestCase {
    var h: EngineHarness!
    var pushee: Pushee!

    override func setUp() async throws {
        h = EngineHarness()
        pushee = Pushee(
            appKey: Fixtures.appKey,
            options: PusheeOptions(appIdentifier: Fixtures.bundleId, apnsEnvironment: .sandbox, retryPolicy: RetryPolicy()),
            dependencies: h.dependencies,
            integrateWithSystem: false,
            automaticBackgroundRetry: false
        )
        await pushee.engine.start()
        h.transport.enqueue(Fixtures.registered(201))
        await pushee.engine.setDeviceToken(Fixtures.tokenBytes)
    }

    override func tearDown() {
        Pushee.resetSharedForTesting()
    }

    func testTrackEventWithLiterals() async throws {
        h.transport.enqueue(Fixtures.accepted(1))
        try await pushee.trackEvent(name: "purchase", properties: ["sku": "A-1", "price": 9.99, "gift": false, "coupon": nil], value: 9.99)
        XCTAssertJSONEqual(h.transport.sentRequests.last?.jsonBody, [
            "events": [["name": "purchase", "properties": ["sku": "A-1", "price": 9.99, "gift": false, "coupon": NSNull()], "value": 9.99]],
        ])
        h.transport.enqueue(Fixtures.accepted(1))
        try await pushee.trackEvent(name: "level_up")
        XCTAssertJSONEqual(h.transport.sentRequests.last?.jsonBody, ["events": [["name": "level_up"]]])
    }

    func testUntypedPropertiesRejectNestedValues() async throws {
        do {
            try await pushee.trackEvent(name: "purchase", untypedProperties: ["cart": ["sku": "A-1"]])
            XCTFail("expected invalidArgument")
        } catch {
            guard case .invalidArgument = error as? PusheeError else { return XCTFail("expected invalidArgument") }
        }
        h.transport.enqueue(Fixtures.accepted(1))
        let untyped: [String: Any] = ["sku": "A-1", "qty": 2]
        try await pushee.trackEvent(name: "purchase", untypedProperties: untyped, value: 5)
        XCTAssertJSONEqual(h.transport.sentRequests.last?.jsonBody, ["events": [["name": "purchase", "properties": ["sku": "A-1", "qty": 2], "value": 5]]])
    }

    func testATapIsAttributedBeforeTheOpenedListenerRuns() async throws {
        h.transport.handler = { _ in HTTPResponse(status: 204) }
        pushee.handleNotificationResponse(userInfo: FacadeTests.payload, actionIdentifier: PusheeActionIdentifier.defaultTap)
        XCTAssertEqual(pushee.engine.attribution.notificationId(now: h.clock.now), Fixtures.notificationId, "recorded synchronously")
    }
}
