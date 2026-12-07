import XCTest
@testable import Pushee
@testable import PusheeCore

// MARK: Support

enum IAM {
    static func message(
        _ id: String,
        priority: Int = 0,
        triggers: [[String: Any]] = [["type": "session_start"]],
        frequency: [String: Any] = ["type": "every_session", "hours": NSNull(), "max_times": NSNull()],
        layout: String = "modal",
        buttons: [[String: Any]] = [],
        startsAt: Any = NSNull(),
        endsAt: Any = NSNull(),
        shownCount: Int = 0,
        lastShownAt: Any = NSNull()
    ) -> [String: Any] {
        [
            "id": id,
            "priority": priority,
            "triggers": triggers,
            "frequency": frequency,
            "starts_at": startsAt,
            "ends_at": endsAt,
            "content": [
                "layout": layout,
                "title": "Title \(id)",
                "body": "Body",
                "image_url": NSNull(),
                "colors": NSNull(),
                "dark_colors": NSNull(),
                "buttons": buttons,
                "close_button": true,
                "dismiss_after_seconds": NSNull(),
            ] as [String: Any],
            "state": ["shown_count": shownCount, "last_shown_at": lastShownAt] as [String: Any],
        ]
    }

    static func list(_ messages: [[String: Any]]) -> String {
        String(decoding: try! JSONSerialization.data(withJSONObject: ["messages": messages]), as: UTF8.self)
    }

    static func decode(_ json: [String: Any]) -> InAppMessage? { InAppMessageDecoder.message(json) }

    static func button(_ id: String, _ action: [String: Any]) -> [String: Any] {
        ["id": id, "label": id.capitalized, "style": "primary", "action": action]
    }

    static func ok(_ messages: [[String: Any]], etag: String = "\"v1\"") -> MockTransport.Reply {
        .response(HTTPResponse(status: 200, headers: ["ETag": etag], body: Data(list(messages).utf8)))
    }

    static let notModified = MockTransport.Reply.response(HTTPResponse(status: 304))
}

final class FakeInAppPresenter: InAppPresenter, @unchecked Sendable {
    private let lock = NSLock()
    private var _presented: [InAppMessage] = []
    private var _interactions: [InAppInteraction] = []
    private var _dismissals = 0
    var accepts = true

    var presented: [InAppMessage] { lock.lock(); defer { lock.unlock() }; return _presented }
    var lastInteraction: InAppInteraction? { lock.lock(); defer { lock.unlock() }; return _interactions.last }
    var dismissals: Int { lock.lock(); defer { lock.unlock() }; return _dismissals }

    func present(_ message: InAppMessage, interaction: InAppInteraction) async -> Bool {
        guard accepts else { return false }
        record(message, interaction)
        return true
    }

    func dismiss() async { countDismissal() }

    private func record(_ message: InAppMessage, _ interaction: InAppInteraction) {
        lock.lock(); _presented.append(message); _interactions.append(interaction); lock.unlock()
    }

    private func countDismissal() {
        lock.lock(); _dismissals += 1; lock.unlock()
    }
}

/// Moves the test clock forward instead of waiting (session-time timers).
struct ClockAdvancingSleeper: PusheeSleeper {
    let clock: TestClock
    func sleep(seconds: TimeInterval) async throws { clock.advance(seconds) }
}

final class Recorder<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var _items: [T] = []
    var items: [T] { lock.lock(); defer { lock.unlock() }; return _items }
    func append(_ item: T) { lock.lock(); _items.append(item); lock.unlock() }
}

final class InAppHarness {
    let h = EngineHarness()
    let presenter = FakeInAppPresenter()
    let local = InAppLocalState()
    let openedURLs = Recorder<URL>()
    let clicks = Recorder<PusheeInAppClick>()
    let permissionRequests = Recorder<Bool>()
    var engine: InAppEngine!

    init() {
        engine = makeEngine()
    }

    func makeEngine(sleeper: PusheeSleeper? = nil) -> InAppEngine {
        let opened = openedURLs, clicks = clicks, permission = permissionRequests
        return InAppEngine(
            engine: h.engine,
            keyValueStore: h.keyValueStore,
            local: local,
            presenter: presenter,
            environment: InAppEnvironment(
                openURL: { opened.append($0) },
                requestPushPermission: { permission.append(true) },
                clicked: { clicks.append($0) }
            ),
            clock: h.clock,
            sleeper: sleeper ?? RecordingSleeper(),
            logger: PusheeLogger(minimumLevel: .debug, handler: h.logs.handler)
        )
    }

    var requests: [URLRequest] { h.transport.sentRequests }
    var inAppRequests: [URLRequest] { requests.filter { $0.url?.path.contains("/in-app-messages") == true } }
}

// MARK: Decoding

final class InAppDecodingTests: XCTestCase {
    func testDecodesTheContractExample() throws {
        let body = #"""
        {"messages":[{"id":"01iam","priority":10,"triggers":[{"type":"session_start"},{"type":"trigger","key":"level","op":"gt","value":4}],
        "frequency":{"type":"interval","hours":24,"max_times":3},"starts_at":null,"ends_at":"2030-01-01T00:00:00.000000Z",
        "content":{"layout":"modal","title":"Jetzt Pro","body":"Unbegrenzte Projekte.","image_url":"https://cdn.example.com/pro.png",
        "colors":{"background":"#FFFFFF","text":"#111827","button_background":"#4F46E5","button_text":"#FFFFFF","overlay":"#00000080"},
        "dark_colors":null,"buttons":[{"id":"upgrade","label":"Upgrade","style":"primary","action":{"type":"deep_link","url":"myapp://upgrade"}},
        {"id":"later","label":"Später","style":"secondary","action":{"type":"dismiss"}}],"close_button":true,"dismiss_after_seconds":null},
        "state":{"shown_count":2,"last_shown_at":"2026-01-01T10:00:00Z"}}]}
        """#
        let messages = try XCTUnwrap(InAppMessageDecoder.decodeList(Data(body.utf8)))
        let message = try XCTUnwrap(messages.first)
        XCTAssertEqual(message.id, "01iam")
        XCTAssertEqual(message.priority, 10)
        XCTAssertEqual(message.triggers, [.sessionStart, .trigger(key: "level", op: .gt, value: .int(4))])
        XCTAssertEqual(message.frequency, InAppFrequency(kind: .interval, hours: 24, maxTimes: 3))
        XCTAssertNil(message.startsAt)
        XCTAssertEqual(message.endsAt, Date(timeIntervalSince1970: 1_893_456_000))
        XCTAssertEqual(message.serverShownCount, 2)
        XCTAssertEqual(message.serverLastShownAt, InAppMessageDecoder.parseDate("2026-01-01T10:00:00Z"))
        XCTAssertEqual(message.content.layout, .modal)
        XCTAssertEqual(message.content.imageURL?.absoluteString, "https://cdn.example.com/pro.png")
        XCTAssertEqual(message.content.colors.overlay.alpha, 128.0 / 255, accuracy: 0.001)
        XCTAssertNil(message.content.darkColors)
        XCTAssertEqual(message.content.buttons.map(\.id), ["upgrade", "later"])
        XCTAssertEqual(message.content.buttons[0].action, .deepLink(URL(string: "myapp://upgrade")!))
        XCTAssertEqual(message.content.buttons[1].style, .secondary)
        XCTAssertTrue(message.content.closeButton)
    }

    func testUnknownKindsSkipOnlyThatMessage() throws {
        let messages: [[String: Any]] = [
            IAM.message("layout", layout: "carousel"),
            IAM.message("trigger", triggers: [["type": "location"]]),
            IAM.message("frequency", frequency: ["type": "weekly"]),
            IAM.message("action", buttons: [IAM.button("x", ["type": "share"])]),
            IAM.message("op", triggers: [["type": "trigger", "key": "a", "op": "contains", "value": "b"]]),
            IAM.message("badurl", buttons: [IAM.button("x", ["type": "open_url", "url": "javascript:alert(1)"])]),
            IAM.message("baddeeplink", buttons: [IAM.button("x", ["type": "deep_link", "url": "file:///etc/passwd"])]),
            IAM.message("baddate", startsAt: "yesterday"),
            IAM.message("good", buttons: [IAM.button("go", ["type": "open_url", "url": "https://example.com"])]),
        ]
        let decoded = try XCTUnwrap(InAppMessageDecoder.decodeList(Data(IAM.list(messages).utf8)))
        XCTAssertEqual(decoded.map(\.id), ["good"])
        XCTAssertNil(InAppMessageDecoder.decodeList(Data("[]".utf8)))
    }

    func testContentRules() throws {
        var json = IAM.message("m")
        var content = json["content"] as! [String: Any]
        content["image_url"] = "http://insecure.example.com/a.png"
        content["dark_colors"] = ["background": "#000000", "text": "not-a-color"]
        content["dismiss_after_seconds"] = 5
        json["content"] = content
        let message = try XCTUnwrap(IAM.decode(json))
        XCTAssertNil(message.content.imageURL, "only https images")
        XCTAssertEqual(message.content.darkColors?.background, InAppColor(hex: "#000000"))
        XCTAssertEqual(message.content.darkColors?.text, InAppColors.default.text, "invalid colors fall back to the defaults")
        XCTAssertEqual(message.content.dismissAfterSeconds, 5)

        content["title"] = NSNull(); content["body"] = NSNull(); content["image_url"] = NSNull()
        json["content"] = content
        XCTAssertNil(IAM.decode(json), "a message needs a title, body or image")
    }

    func testTriggerAndActionValues() throws {
        let json = IAM.message("m", triggers: [
            ["type": "trigger", "key": "vip", "op": "eq", "value": true],
            ["type": "trigger", "key": "score", "op": "lt", "value": 2.5],
            ["type": "trigger", "key": "name", "op": "exists"],
            ["type": "event", "name": "checkout_done"],
            ["type": "session_time", "seconds": 30],
        ], buttons: [
            IAM.button("tag", ["type": "set_tag", "key": "plan", "value": "pro"]),
            IAM.button("event", ["type": "track_event", "name": "upsell"]),
            IAM.button("push", ["type": "request_push_permission"]),
        ])
        let message = try XCTUnwrap(IAM.decode(json))
        XCTAssertEqual(message.triggers, [
            .trigger(key: "vip", op: .eq, value: .bool(true)),
            .trigger(key: "score", op: .lt, value: .double(2.5)),
            .trigger(key: "name", op: .exists, value: nil),
            .event(name: "checkout_done"),
            .sessionTime(seconds: 30),
        ])
        XCTAssertEqual(message.content.buttons.map(\.action), [.setTag(key: "plan", value: "pro"), .trackEvent(name: "upsell"), .requestPushPermission])
    }

    func testHexColors() {
        XCTAssertEqual(InAppColor(hex: "#FF000080")?.red, 1)
        XCTAssertEqual(InAppColor(hex: "#ff0000")?.alpha, 1)
        XCTAssertNil(InAppColor(hex: "FF0000"))
        XCTAssertNil(InAppColor(hex: "#FFF"))
        XCTAssertNil(InAppColor(hex: "#GGGGGG"))
    }
}

// MARK: Evaluator

final class InAppEvaluatorTests: XCTestCase {
    let now = Date(timeIntervalSince1970: 1_800_000_000)

    func context(moment: InAppMoment = .none, triggers: [String: TagValue] = [:], states: [String: InAppMessageState] = [:], session: Int = 1, sessionAge: TimeInterval? = 0) -> InAppEvaluationContext {
        InAppEvaluationContext(now: now, moment: moment, sessionStartedAt: sessionAge.map { now.addingTimeInterval(-$0) }, session: session, triggers: triggers, states: states)
    }

    func testEqualityComparesNormalizedStrings() {
        XCTAssertTrue(InAppEvaluator.compare(.int(7), .eq, .string("7")))
        XCTAssertTrue(InAppEvaluator.compare(.double(7.0), .eq, .string("7")))
        XCTAssertTrue(InAppEvaluator.compare(.string("7.5"), .eq, .double(7.5)))
        XCTAssertTrue(InAppEvaluator.compare(.bool(true), .eq, .string("true")))
        XCTAssertFalse(InAppEvaluator.compare(.string("7.0"), .eq, .int(7)), "strings are not normalized")
        XCTAssertFalse(InAppEvaluator.compare(nil, .eq, .string("x")))
    }

    func testNeqHoldsForUnsetKeys() {
        XCTAssertTrue(InAppEvaluator.compare(nil, .neq, .string("x")))
        XCTAssertTrue(InAppEvaluator.compare(.string("y"), .neq, .string("x")))
        XCTAssertFalse(InAppEvaluator.compare(.int(1), .neq, .string("1")))
    }

    func testOrderingIsNumericOnly() {
        XCTAssertTrue(InAppEvaluator.compare(.int(5), .gt, .int(4)))
        XCTAssertTrue(InAppEvaluator.compare(.string("10"), .gt, .string("9")), "numeric strings compare as numbers")
        XCTAssertTrue(InAppEvaluator.compare(.string("-1.5"), .lt, .int(0)))
        XCTAssertFalse(InAppEvaluator.compare(.string("abc"), .gt, .int(0)))
        XCTAssertFalse(InAppEvaluator.compare(.string("1e3"), .gt, .int(0)))
        XCTAssertFalse(InAppEvaluator.compare(.bool(true), .gt, .int(0)))
        XCTAssertFalse(InAppEvaluator.compare(nil, .lt, .int(0)))
        XCTAssertFalse(InAppEvaluator.compare(.int(4), .gt, .int(4)))
    }

    func testExists() {
        XCTAssertTrue(InAppEvaluator.compare(.string(""), .exists, nil))
        XCTAssertFalse(InAppEvaluator.compare(nil, .exists, nil))
    }

    func testMomentsHoldOnlyDuringTheirEvaluation() throws {
        let start = try XCTUnwrap(IAM.decode(IAM.message("a")))
        let event = try XCTUnwrap(IAM.decode(IAM.message("b", triggers: [["type": "event", "name": "bought"]])))
        XCTAssertTrue(InAppEvaluator.isEligible(start, context: context(moment: .sessionStart)))
        XCTAssertFalse(InAppEvaluator.isEligible(start, context: context()))
        XCTAssertTrue(InAppEvaluator.isEligible(event, context: context(moment: .event("bought"))))
        XCTAssertFalse(InAppEvaluator.isEligible(event, context: context(moment: .event("Bought"))), "case sensitive")
        XCTAssertFalse(InAppEvaluator.isEligible(event, context: context(moment: .sessionStart)))
    }

    func testStatesAndSessionTime() throws {
        let message = try XCTUnwrap(IAM.decode(IAM.message("a", triggers: [
            ["type": "trigger", "key": "level", "op": "gt", "value": 4],
            ["type": "session_time", "seconds": 30],
        ])))
        XCTAssertTrue(InAppEvaluator.isEligible(message, context: context(triggers: ["level": 5], sessionAge: 30)))
        XCTAssertFalse(InAppEvaluator.isEligible(message, context: context(triggers: ["level": 5], sessionAge: 29)))
        XCTAssertFalse(InAppEvaluator.isEligible(message, context: context(triggers: ["level": 4], sessionAge: 60)))
        XCTAssertFalse(InAppEvaluator.isEligible(message, context: context(triggers: ["level": 5], sessionAge: nil)), "no session yet")
    }

    func testScheduleWindowIsRechecked() throws {
        let future = try XCTUnwrap(IAM.decode(IAM.message("a", startsAt: "2030-01-01T00:00:00Z")))
        let ended = try XCTUnwrap(IAM.decode(IAM.message("b", endsAt: "2020-01-01T00:00:00Z")))
        let open = try XCTUnwrap(IAM.decode(IAM.message("c", startsAt: "2020-01-01T00:00:00Z", endsAt: "2030-01-01T00:00:00Z")))
        XCTAssertFalse(InAppEvaluator.isEligible(future, context: context(moment: .sessionStart)))
        XCTAssertFalse(InAppEvaluator.isEligible(ended, context: context(moment: .sessionStart)))
        XCTAssertTrue(InAppEvaluator.isEligible(open, context: context(moment: .sessionStart)))
    }

    func testFrequencyOnce() throws {
        let local = try XCTUnwrap(IAM.decode(IAM.message("a", frequency: ["type": "once"])))
        XCTAssertTrue(InAppEvaluator.frequencyAllows(local, state: nil, session: 1, now: now))
        XCTAssertFalse(InAppEvaluator.frequencyAllows(local, state: InAppMessageState(shownCount: 1, lastShownAt: now, lastSession: 1), session: 2, now: now))
        let server = try XCTUnwrap(IAM.decode(IAM.message("a", frequency: ["type": "once"], shownCount: 1)))
        XCTAssertFalse(InAppEvaluator.frequencyAllows(server, state: nil, session: 1, now: now), "the server's count counts too")
    }

    func testFrequencyEverySessionWithMaxTimes() throws {
        let message = try XCTUnwrap(IAM.decode(IAM.message("a", frequency: ["type": "every_session", "max_times": 3])))
        let shownThisSession = InAppMessageState(shownCount: 1, lastShownAt: now, lastSession: 4)
        XCTAssertFalse(InAppEvaluator.frequencyAllows(message, state: shownThisSession, session: 4, now: now))
        XCTAssertTrue(InAppEvaluator.frequencyAllows(message, state: shownThisSession, session: 5, now: now))
        XCTAssertFalse(InAppEvaluator.frequencyAllows(message, state: InAppMessageState(shownCount: 3, lastShownAt: now, lastSession: 1), session: 5, now: now))
        let server = try XCTUnwrap(IAM.decode(IAM.message("a", frequency: ["type": "every_session", "max_times": 3], shownCount: 3)))
        XCTAssertFalse(InAppEvaluator.frequencyAllows(server, state: InAppMessageState(shownCount: 1), session: 5, now: now), "max(local, server)")
    }

    func testFrequencyIntervalUsesTheLaterLastShown() throws {
        let hourAgo = now.addingTimeInterval(-3600)
        let message = try XCTUnwrap(IAM.decode(IAM.message("a", frequency: ["type": "interval", "hours": 24], lastShownAt: ISO8601DateFormatter().string(from: hourAgo))))
        XCTAssertFalse(InAppEvaluator.frequencyAllows(message, state: nil, session: 1, now: now), "server shown an hour ago")
        XCTAssertTrue(InAppEvaluator.frequencyAllows(message, state: nil, session: 1, now: now.addingTimeInterval(23 * 3600)))
        let local = InAppMessageState(shownCount: 1, lastShownAt: now.addingTimeInterval(20 * 3600), lastSession: 1)
        XCTAssertFalse(InAppEvaluator.frequencyAllows(message, state: local, session: 1, now: now.addingTimeInterval(23 * 3600)), "local is later")
        XCTAssertNil(IAM.decode(IAM.message("b", frequency: ["type": "interval", "hours": NSNull()])), "interval needs hours")
    }

    func testHighestPriorityThenSmallestId() throws {
        let messages = try [
            IAM.message("c", priority: 5), IAM.message("b", priority: 10), IAM.message("a", priority: 10), IAM.message("z", priority: 100, triggers: [["type": "event", "name": "x"]]),
        ].map { try XCTUnwrap(IAM.decode($0)) }
        XCTAssertEqual(InAppEvaluator.select(from: messages, context: context(moment: .sessionStart))?.id, "a")
        XCTAssertNil(InAppEvaluator.select(from: messages, context: context()))
    }

    func testShortestDecimal() {
        XCTAssertEqual(InAppEvaluator.decimal(7.0), "7")
        XCTAssertEqual(InAppEvaluator.decimal(7.5), "7.5")
        XCTAssertEqual(InAppEvaluator.decimal(-0.25), "-0.25")
    }
}

// MARK: Storage

final class InAppStorageTests: XCTestCase {
    func testImpressionsSessionCounterAndCache() {
        let storage = InAppStorage(store: InMemoryKeyValueStore())
        XCTAssertEqual(storage.session, 0)
        storage.session = 3
        XCTAssertEqual(storage.session, 3)
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        storage.recordImpression(of: "a", at: now, session: 3)
        storage.recordImpression(of: "a", at: now.addingTimeInterval(10), session: 3)
        XCTAssertEqual(storage.states["a"], InAppMessageState(shownCount: 2, lastShownAt: now.addingTimeInterval(10), lastSession: 3))
        storage.cache = InAppCache(subscriberId: "s", etag: "\"e\"", body: Data("{}".utf8))
        XCTAssertEqual(storage.cache?.etag, "\"e\"")
        storage.cache = nil
        XCTAssertNil(storage.cache)
    }

    func testStatesAreCapped() {
        let storage = InAppStorage(store: InMemoryKeyValueStore())
        var states: [String: InAppMessageState] = [:]
        for index in 0..<(InAppStorage.maxStates + 10) {
            states["m\(index)"] = InAppMessageState(shownCount: 1, lastShownAt: Date(timeIntervalSince1970: TimeInterval(index)), lastSession: 1)
        }
        storage.states = states
        XCTAssertEqual(storage.states.count, InAppStorage.maxStates)
        XCTAssertNil(storage.states["m0"], "the oldest are dropped")
        XCTAssertNotNil(storage.states["m\(InAppStorage.maxStates + 9)"])
    }
}

// MARK: Wire

final class InAppWireTests: XCTestCase {
    let transport = MockTransport()
    var client: PusheeAPIClient { PusheeAPIClient(endpoint: PusheeEndpoint(appKey: Fixtures.appKey), transport: transport) }

    func testFetchSendsLanguageAndIfNoneMatch() async throws {
        transport.enqueue(status: 200, json: #"{"messages":[]}"#, headers: ["ETag": "\"abc\""])
        let result = try await client.fetchInAppMessages(subscriberId: Fixtures.subscriberId, deviceSecret: Fixtures.secret, language: "de-AT", etag: "\"old\"")
        XCTAssertEqual(result, .modified(body: Data(#"{"messages":[]}"#.utf8), etag: "\"abc\""))
        let request = try XCTUnwrap(transport.sentRequests.first)
        XCTAssertEqual(request.httpMethod, "GET")
        XCTAssertEqual(request.url?.absoluteString, "https://pushee.io/api/v1/sdk/devices/\(Fixtures.subscriberId)/in-app-messages?language=de-AT")
        XCTAssertEqual(request.value(forHTTPHeaderField: "If-None-Match"), "\"old\"")
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-Pushee-Device-Secret"), Fixtures.secret)
        XCTAssertNil(request.httpBody)
    }

    func testFetchWithoutCacheOmitsTheHeaderAnd304IsNotModified() async throws {
        transport.enqueue(status: 304)
        let result = try await client.fetchInAppMessages(subscriberId: Fixtures.subscriberId, deviceSecret: Fixtures.secret, language: nil, etag: nil)
        XCTAssertEqual(result, .notModified)
        XCTAssertNil(transport.sentRequests.first?.value(forHTTPHeaderField: "If-None-Match"))
        XCTAssertNil(transport.sentRequests.first?.url?.query)
    }

    func testFetchErrors() async throws {
        transport.enqueue(Fixtures.unauthenticated)
        do {
            _ = try await client.fetchInAppMessages(subscriberId: "s", deviceSecret: "x", language: nil, etag: nil)
            XCTFail("expected 401")
        } catch let error as PusheeError {
            XCTAssertEqual(error, .unauthenticated)
        }
        transport.enqueue(status: 200, json: "not json")
        do {
            _ = try await client.fetchInAppMessages(subscriberId: "s", deviceSecret: "x", language: nil, etag: nil)
            XCTFail("expected invalid response")
        } catch let error as PusheeError {
            XCTAssertEqual(error, .invalidResponse)
        }
    }

    func testEventBodies() async throws {
        transport.enqueue(Fixtures.noContent, Fixtures.noContent)
        try await client.sendInAppMessageEvent(subscriberId: Fixtures.subscriberId, deviceSecret: Fixtures.secret, messageId: "01iam", type: .click, buttonId: "upgrade")
        try await client.sendInAppMessageEvent(subscriberId: Fixtures.subscriberId, deviceSecret: Fixtures.secret, messageId: "01iam", type: .impression, buttonId: "ignored")
        let requests = transport.sentRequests
        XCTAssertEqual(requests[0].pathAndMethod, "POST /api/v1/sdk/devices/\(Fixtures.subscriberId)/in-app-messages/01iam/events")
        XCTAssertJSONEqual(requests[0].jsonBody, ["type": "click", "button_id": "upgrade"])
        XCTAssertJSONEqual(requests[1].jsonBody, ["type": "impression"])
    }
}

// MARK: Engine

final class InAppEngineTests: XCTestCase {
    func testSessionStartFetchesCachesAndShowsWithAnImpression() async throws {
        let t = InAppHarness()
        try await t.h.registerDevice()
        t.h.transport.enqueue(IAM.ok([IAM.message("low", priority: 1), IAM.message("high", priority: 9)]), Fixtures.noContent)

        await t.engine.startSession()
        await t.engine.eventsSent()

        XCTAssertEqual(t.presenter.presented.map(\.id), ["high"])
        let requests = t.inAppRequests
        XCTAssertEqual(requests.count, 2)
        XCTAssertEqual(requests[0].httpMethod, "GET")
        XCTAssertEqual(requests[0].url?.query, "language=de-DE")
        XCTAssertNil(requests[0].value(forHTTPHeaderField: "If-None-Match"))
        XCTAssertEqual(requests[1].pathAndMethod, "POST /api/v1/sdk/devices/\(Fixtures.subscriberId)/in-app-messages/high/events")
        XCTAssertJSONEqual(requests[1].jsonBody, ["type": "impression"])

        let storage = InAppStorage(store: t.h.keyValueStore)
        XCTAssertEqual(storage.cache?.etag, "\"v1\"")
        XCTAssertEqual(storage.cache?.subscriberId, Fixtures.subscriberId)
        XCTAssertEqual(storage.states["high"]?.shownCount, 1)
        XCTAssertEqual(storage.session, 1)
    }

    func testOneMessageAtATimeAndPause() async throws {
        let t = InAppHarness()
        try await t.h.registerDevice()
        t.h.transport.handler = { _ in HTTPResponse(status: 204) }
        t.h.transport.enqueue(IAM.ok([
            IAM.message("a", triggers: [["type": "event", "name": "e"]]),
            IAM.message("b", triggers: [["type": "event", "name": "e"]]),
        ]))
        await t.engine.startSession()
        XCTAssertTrue(t.presenter.presented.isEmpty)

        t.local.isPaused = true
        await t.engine.triggerEvent("e")
        XCTAssertTrue(t.presenter.presented.isEmpty, "paused: skipped")

        t.local.isPaused = false
        await t.engine.triggerEvent("e")
        await t.engine.triggerEvent("e")
        XCTAssertEqual(t.presenter.presented.map(\.id), ["a"], "nothing while a message is on screen")

        await t.engine.dismissed(messageId: "a")
        await t.engine.triggerEvent("e")
        XCTAssertEqual(t.presenter.presented.map(\.id), ["a", "b"], "every_session: a was shown in this session")
    }

    func testTriggerChangesEvaluate() async throws {
        let t = InAppHarness()
        try await t.h.registerDevice()
        t.h.transport.handler = { _ in HTTPResponse(status: 204) }
        t.h.transport.enqueue(IAM.ok([IAM.message("lvl", triggers: [["type": "trigger", "key": "level", "op": "gt", "value": 4]])]))
        await t.engine.startSession()
        XCTAssertTrue(t.presenter.presented.isEmpty)
        t.local.update { $0["level"] = 5 }
        await t.engine.triggersChanged()
        XCTAssertEqual(t.presenter.presented.map(\.id), ["lvl"])
    }

    func testFetchAtMostOnceAMinuteThenIfNoneMatchAnd304KeepsTheCache() async throws {
        let t = InAppHarness()
        try await t.h.registerDevice()
        t.h.transport.enqueue(IAM.ok([IAM.message("a", triggers: [["type": "event", "name": "e"]])], etag: "\"v1\""))
        await t.engine.startSession()
        await t.engine.startSession()
        XCTAssertEqual(t.inAppRequests.count, 1, "second session start within 60 s uses the cache")

        t.h.clock.advance(61)
        t.h.transport.enqueue(IAM.notModified)
        await t.engine.startSession()
        XCTAssertEqual(t.inAppRequests.count, 2)
        XCTAssertEqual(t.inAppRequests.last?.value(forHTTPHeaderField: "If-None-Match"), "\"v1\"")
        let ids = await t.engine.messages.map(\.id)
        XCTAssertEqual(ids, ["a"])
        XCTAssertEqual(InAppStorage(store: t.h.keyValueStore).cache?.etag, "\"v1\"")
    }

    func testOfflineUsesTheCacheThatSurvivedARestart() async throws {
        let t = InAppHarness()
        try await t.h.registerDevice()
        t.h.transport.handler = { _ in HTTPResponse(status: 204) }
        t.h.transport.enqueue(IAM.ok([IAM.message("a")]))
        await t.engine.startSession()
        await t.engine.eventsSent()
        XCTAssertEqual(t.presenter.presented.count, 1)
        await t.engine.dismissed(messageId: "a")
        await t.engine.eventsSent()

        // Restart, offline.
        t.h.relaunch()
        t.engine = t.makeEngine()
        t.h.transport.handler = { _ in throw URLError(.notConnectedToInternet) }
        await t.engine.startSession()
        XCTAssertEqual(t.presenter.presented.map(\.id), ["a", "a"], "shown from the cache in the new session")
        let session = await t.engine.session
        XCTAssertEqual(session, 2)
    }

    func testServerErrorKeepsTheCache() async throws {
        let t = InAppHarness()
        try await t.h.registerDevice()
        t.h.transport.enqueue(IAM.ok([IAM.message("a", triggers: [["type": "event", "name": "e"]])]))
        await t.engine.startSession()
        t.h.clock.advance(120)
        t.h.transport.enqueue(Fixtures.serverError(), Fixtures.serverError(), Fixtures.serverError())
        await t.engine.startSession()
        let ids = await t.engine.messages.map(\.id)
        XCTAssertEqual(ids, ["a"])
        XCTAssertEqual(t.h.sleeper.delays.count, 2, "5xx retried with backoff")
    }

    func test401ReRegistersOnceAndRetries() async throws {
        let t = InAppHarness()
        try await t.h.registerDevice()
        t.h.transport.enqueue(Fixtures.unauthenticated, Fixtures.registered(200), IAM.ok([]))
        await t.engine.startSession()
        let paths = t.h.transport.sentRequests.map(\.pathAndMethod)
        XCTAssertEqual(paths.suffix(3), [
            "GET /api/v1/sdk/devices/\(Fixtures.subscriberId)/in-app-messages",
            "POST /api/v1/sdk/devices",
            "GET /api/v1/sdk/devices/\(Fixtures.subscriberId)/in-app-messages",
        ])
        XCTAssertNotNil(InAppStorage(store: t.h.keyValueStore).cache)
    }

    func testCacheOfAnotherSubscriberIsNotUsed() async throws {
        let t = InAppHarness()
        InAppStorage(store: t.h.keyValueStore).cache = InAppCache(subscriberId: "someone-else", etag: "\"x\"", body: Data(IAM.list([IAM.message("old")]).utf8))
        t.engine = t.makeEngine()
        try await t.h.registerDevice()
        t.h.transport.enqueue(IAM.ok([]))
        await t.engine.startSession()
        XCTAssertNil(t.inAppRequests.first?.value(forHTTPHeaderField: "If-None-Match"))
        XCTAssertTrue(t.presenter.presented.isEmpty)
    }

    func testFetchWaitsForTheFirstRegistration() async throws {
        let t = InAppHarness()
        await t.engine.startSession()
        XCTAssertTrue(t.h.transport.sentRequests.isEmpty)

        try await t.h.registerDevice()
        t.h.transport.enqueue(IAM.ok([IAM.message("welcome")]), Fixtures.noContent)
        await t.engine.deviceRegistered()
        await t.engine.eventsSent()
        XCTAssertEqual(t.presenter.presented.map(\.id), ["welcome"], "the session start is evaluated after the late fetch")

        await t.engine.deviceRegistered()
        XCTAssertEqual(t.inAppRequests.count, 2, "only once")
    }

    func testButtonClickReportsCallsTheListenerAndPerformsTheAction() async throws {
        let t = InAppHarness()
        try await t.h.registerDevice()
        t.h.transport.handler = { request in
            if request.url?.path.hasSuffix("/tags") == true { return HTTPResponse(status: 200, body: Data(#"{"tags":{"plan":"pro"}}"#.utf8)) }
            return HTTPResponse(status: 204)
        }
        t.h.transport.enqueue(IAM.ok([IAM.message("m", buttons: [
            IAM.button("tag", ["type": "set_tag", "key": "plan", "value": "pro"]),
            IAM.button("site", ["type": "open_url", "url": "https://example.com/pro"]),
        ])]))
        await t.engine.startSession()
        let message = try XCTUnwrap(t.presenter.presented.first)

        await t.engine.buttonTapped(message.content.buttons[0], messageId: "m")
        await t.engine.eventsSent()

        XCTAssertEqual(t.clicks.items, [PusheeInAppClick(messageId: "m", buttonId: "tag", action: .setTag(key: "plan", value: "pro"))])
        XCTAssertEqual(t.presenter.dismissals, 1)
        let paths = t.h.transport.sentRequests.map(\.pathAndMethod)
        XCTAssertTrue(paths.contains("PUT /api/v1/sdk/devices/\(Fixtures.subscriberId)/tags"))
        let events = t.inAppRequests.filter { $0.httpMethod == "POST" }.map { $0.jsonBody ?? [:] }
        XCTAssertEqual(events.count, 2)
        XCTAssertJSONEqual(events[1], ["type": "click", "button_id": "tag"])
        XCTAssertFalse(events.contains { $0["type"] as? String == "dismiss" }, "a click is not also a dismiss")

        await t.engine.buttonTapped(message.content.buttons[1], messageId: "m")
        XCTAssertTrue(t.openedURLs.items.isEmpty, "a closed message's buttons do nothing")
    }

    func testOpenURLPermissionAndTrackEventActions() async throws {
        let t = InAppHarness()
        try await t.h.registerDevice()
        t.h.transport.handler = { _ in HTTPResponse(status: 204) }
        t.h.transport.enqueue(IAM.ok([
            IAM.message("a", priority: 2, frequency: ["type": "interval", "hours": 1], buttons: [
                IAM.button("site", ["type": "open_url", "url": "https://example.com"]),
                IAM.button("push", ["type": "request_push_permission"]),
                IAM.button("next", ["type": "track_event", "name": "show_b"]),
            ]),
            IAM.message("b", triggers: [["type": "event", "name": "show_b"]]),
        ]))
        await t.engine.startSession()
        let a = try XCTUnwrap(t.presenter.presented.last)

        await t.engine.buttonTapped(a.content.buttons[0], messageId: "a")
        XCTAssertEqual(t.openedURLs.items, [URL(string: "https://example.com")!])

        t.h.clock.advance(3600)
        await t.engine.startSession()
        await t.engine.buttonTapped(a.content.buttons[1], messageId: "a")
        XCTAssertEqual(t.permissionRequests.items.count, 1)

        t.h.clock.advance(3600)
        await t.engine.startSession()
        await t.engine.buttonTapped(a.content.buttons[2], messageId: "a")
        XCTAssertEqual(t.presenter.presented.map(\.id), ["a", "a", "a", "b"], "track_event is a local event trigger")
    }

    func testDismissThroughTheInteractionReportsDismiss() async throws {
        let t = InAppHarness()
        try await t.h.registerDevice()
        t.h.transport.handler = { _ in HTTPResponse(status: 204) }
        t.h.transport.enqueue(IAM.ok([IAM.message("m")]))
        await t.engine.startSession()
        t.presenter.lastInteraction?.dismissed()
        for _ in 0..<200 where await t.engine.displayedMessageId != nil {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        await t.engine.eventsSent()
        let types = t.inAppRequests.filter { $0.httpMethod == "POST" }.compactMap { $0.jsonBody?["type"] as? String }
        XCTAssertEqual(types, ["impression", "dismiss"])
    }

    func testPresenterThatCannotShowCountsNothing() async throws {
        let t = InAppHarness()
        try await t.h.registerDevice()
        t.presenter.accepts = false
        t.h.transport.enqueue(IAM.ok([IAM.message("m")]))
        await t.engine.startSession()
        XCTAssertEqual(t.inAppRequests.count, 1, "no impression")
        XCTAssertNil(InAppStorage(store: t.h.keyValueStore).states["m"])
        let displayed = await t.engine.displayedMessageId
        XCTAssertNil(displayed)
    }

    func testEventsAreDroppedAfterRetries() async throws {
        let t = InAppHarness()
        try await t.h.registerDevice()
        t.h.transport.enqueue(IAM.ok([IAM.message("m")]), Fixtures.serverError(), Fixtures.serverError(), Fixtures.serverError())
        await t.engine.startSession()
        await t.engine.eventsSent()
        XCTAssertEqual(t.inAppRequests.count, 4)
        XCTAssertTrue(t.h.logs.all.contains("Dropping an in-app impression event"))
        XCTAssertTrue(t.h.keyValueStore.data(forKey: EventQueueStore.storageKey) == nil, "not put in the push event queue")
    }

    func testSessionLifecycle() async throws {
        let t = InAppHarness()
        try await t.h.registerDevice()
        t.h.transport.handler = { request in
            request.httpMethod == "GET" ? HTTPResponse(status: 200, body: Data(IAM.list([]).utf8)) : HTTPResponse(status: 204)
        }
        await t.engine.appDidBecomeActive()
        await t.engine.appDidBecomeActive()
        var session = await t.engine.session
        XCTAssertEqual(session, 1, "only the first activation of the process starts a session")

        await t.engine.appDidEnterBackground()
        t.h.clock.advance(29 * 60)
        await t.engine.appWillEnterForeground()
        session = await t.engine.session
        XCTAssertEqual(session, 1, "less than 30 minutes away")

        await t.engine.appDidEnterBackground()
        t.h.clock.advance(30 * 60)
        await t.engine.appWillEnterForeground()
        session = await t.engine.session
        XCTAssertEqual(session, 2)
        XCTAssertEqual(t.inAppRequests.count, 2)
    }

    func testSessionTimeTimerEvaluates() async throws {
        let t = InAppHarness()
        t.engine = t.makeEngine(sleeper: ClockAdvancingSleeper(clock: t.h.clock))
        try await t.h.registerDevice()
        t.h.transport.handler = { _ in HTTPResponse(status: 204) }
        t.h.transport.enqueue(IAM.ok([IAM.message("later", triggers: [["type": "session_time", "seconds": 45]])]))
        await t.engine.startSession()
        XCTAssertTrue(t.presenter.presented.isEmpty)
        for timer in await t.engine.timerTasks { await timer.value }
        XCTAssertEqual(t.presenter.presented.map(\.id), ["later"])
    }
}

// MARK: Facade

final class InAppFacadeTests: XCTestCase {
    func testPublicAPIValidatesAndKeepsTheTriggerState() async throws {
        let h = EngineHarness()
        let pushee = Pushee(
            appKey: Fixtures.appKey,
            options: PusheeOptions(appIdentifier: Fixtures.bundleId, apnsEnvironment: .sandbox),
            dependencies: h.dependencies,
            integrateWithSystem: false,
            automaticBackgroundRetry: false
        )
        let iam = pushee.inAppMessages
        iam.addTrigger("level", 7)
        iam.addTrigger("bad key!", "x")
        iam.addTrigger("long", .string(String(repeating: "a", count: 257)))
        iam.addTriggers(["vip": true, "plan": "pro"])
        iam.removeTrigger("plan")
        XCTAssertEqual(iam.triggers, ["level": 7, "vip": true])
        iam.clearTriggers()
        XCTAssertTrue(iam.triggers.isEmpty)

        iam.pause()
        XCTAssertTrue(iam.isPaused)
        iam.resume()
        XCTAssertFalse(iam.isPaused)
        iam.triggerEvent("checkout_done")
        iam.triggerEvent("no spaces")
        XCTAssertTrue(h.logs.all.contains("bad key!"))
        XCTAssertTrue(h.logs.all.contains("no spaces"))
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertTrue(h.transport.sentRequests.isEmpty, "no session started: nothing is fetched")
    }

    func testClickListenerRunsBeforeTheAction() async throws {
        let h = EngineHarness()
        let presenter = FakeInAppPresenter()
        let pushee = Pushee(
            appKey: Fixtures.appKey,
            options: PusheeOptions(appIdentifier: Fixtures.bundleId, apnsEnvironment: .sandbox),
            dependencies: h.dependencies,
            integrateWithSystem: false,
            automaticBackgroundRetry: false,
            inAppPresenter: presenter
        )
        await pushee.engine.start()
        h.transport.enqueue(Fixtures.registered(201))
        await pushee.engine.setDeviceToken(Fixtures.tokenBytes)

        let order = Recorder<String>()
        h.transport.handler = { request in
            if request.url?.path.hasSuffix("/tags") == true {
                order.append("tags")
                return HTTPResponse(status: 200, body: Data(#"{"tags":{"plan":"pro"}}"#.utf8))
            }
            return HTTPResponse(status: 204)
        }
        h.transport.enqueue(IAM.ok([IAM.message("m", buttons: [IAM.button("tag", ["type": "set_tag", "key": "plan", "value": "pro"])])]))
        let subscription = pushee.inAppMessages.onClick { click in
            XCTAssertTrue(Thread.isMainThread)
            order.append("listener:\(click.buttonId)")
        }
        await pushee.inAppEngine.startSession()
        let message = try XCTUnwrap(presenter.presented.first)
        await pushee.inAppEngine.buttonTapped(message.content.buttons[0], messageId: "m")
        XCTAssertEqual(order.items, ["listener:tag", "tags"])
        subscription.cancel()
    }
}
