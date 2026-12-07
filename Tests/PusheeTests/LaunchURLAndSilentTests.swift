import XCTest
@testable import Pushee
@testable import PusheeCore

/// Launch URL (`pushee.url`) and silent (background) pushes.
final class LaunchURLAndSilentTests: XCTestCase {
    var h: EngineHarness!
    let opened = OpenedURLs()

    final class OpenedURLs: @unchecked Sendable {
        private let lock = NSLock()
        private var urls: [URL] = []
        func append(_ url: URL) { lock.lock(); urls.append(url); lock.unlock() }
        var value: [URL] { lock.lock(); defer { lock.unlock() }; return urls }
    }

    static let silentPayload: [AnyHashable: Any] = [
        "aps": ["content-available": 1],
        "sync": "orders",
        "pushee": ["id": "n-silent"],
    ]

    static func payload(url: String?) -> [AnyHashable: Any] {
        var pushee: [String: Any] = ["id": Fixtures.notificationId]
        if let url { pushee["url"] = url }
        return ["aps": ["alert": ["title": "t", "body": "b"]], "pushee": pushee]
    }

    override func setUp() {
        h = EngineHarness()
    }

    func makePushee(opensLaunchURL: Bool = true) -> Pushee {
        let opened = self.opened
        return Pushee(
            appKey: Fixtures.appKey,
            options: PusheeOptions(appIdentifier: Fixtures.bundleId, apnsEnvironment: .sandbox, retryPolicy: RetryPolicy(), opensLaunchURL: opensLaunchURL),
            dependencies: h.dependencies,
            integrateWithSystem: false,
            automaticBackgroundRetry: false,
            urlOpener: { url in opened.append(url) }
        )
    }

    func waitForOpen() async throws {
        for _ in 0..<200 where opened.value.isEmpty { try await Task.sleep(nanoseconds: 5_000_000) }
    }

    // MARK: Parsing and the safety filter

    func testParsesLaunchURL() {
        let notification = PusheeNotification(userInfo: Self.payload(url: "https://acme.example/orders/1042"))
        XCTAssertEqual(notification.launchURL?.absoluteString, "https://acme.example/orders/1042")
        XCTAssertFalse(notification.isSilent)
        XCTAssertNil(PusheeNotification(userInfo: Self.payload(url: nil)).launchURL)
        XCTAssertEqual(PusheeNotification(userInfo: Self.payload(url: "acme://orders/1042")).launchURL?.absoluteString, "acme://orders/1042")
    }

    func testLaunchURLIsNotCustomerData() {
        let notification = PusheeNotification(userInfo: Self.payload(url: "https://acme.example"))
        XCTAssertNil(notification.data["url"])
        XCTAssertNil(notification.data["pushee"])
    }

    func testSafetyFilterRefusesUnsafeURLs() {
        for unsafe in ["", "   ", "javascript:alert(1)", "JavaScript:alert(1)", "data:text/html,<b>x</b>", "file:///etc/passwd",
                       "vbscript:msgbox", "about:blank", "/relative/path", "orders/1042", "https://", "http:///nohost", "not a url"] {
            XCTAssertNil(PusheeLaunchURL.safeURL(unsafe), unsafe)
        }
        XCTAssertNil(PusheeLaunchURL.safeURL(nil))
        for safe in ["https://acme.example/a?b=c", "http://acme.example", "acme://orders/1042", "mailto:help@acme.example", "tel:+491234"] {
            XCTAssertNotNil(PusheeLaunchURL.safeURL(safe), safe)
        }
        XCTAssertEqual(PusheeLaunchURL.safeURL("  https://acme.example  ")?.absoluteString, "https://acme.example")
    }

    func testParsesSilentPush() {
        let silent = PusheeNotification(userInfo: Self.silentPayload)
        XCTAssertTrue(silent.isSilent)
        XCTAssertEqual(silent.data, ["sync": "orders"])
        XCTAssertTrue(PusheeNotification(userInfo: ["aps": ["content-available": 1, "badge": 3]]).isSilent)
        XCTAssertFalse(PusheeNotification(userInfo: ["aps": ["content-available": 1, "alert": ["title": "t"]]]).isSilent)
        XCTAssertFalse(PusheeNotification(userInfo: ["aps": ["content-available": 1, "sound": "default"]]).isSilent)
        XCTAssertFalse(PusheeNotification(userInfo: ["aps": ["badge": 3]]).isSilent)
        XCTAssertFalse(PusheeNotification(userInfo: FacadeTests.payload).isSilent)
    }

    // MARK: Opening on tap

    func testBodyTapOpensTheLaunchURLAndExposesIt() async throws {
        let pushee = makePushee()
        let delivered = expectation(description: "opened listener")
        pushee.onNotificationOpened { open in
            XCTAssertEqual(open.launchURL?.absoluteString, "https://acme.example/orders/1042")
            XCTAssertEqual(open.notification.launchURL, open.launchURL)
            delivered.fulfill()
        }
        pushee.handleNotificationResponse(userInfo: Self.payload(url: "https://acme.example/orders/1042"), actionIdentifier: PusheeActionIdentifier.defaultTap)
        await fulfillment(of: [delivered], timeout: 2)
        try await waitForOpen()
        XCTAssertEqual(opened.value.map(\.absoluteString), ["https://acme.example/orders/1042"])
    }

    func testBodyTapStillReportsClicked() async throws {
        let pushee = makePushee()
        await pushee.engine.start()
        h.transport.enqueue(Fixtures.registered(201))
        await pushee.engine.setDeviceToken(Fixtures.tokenBytes)
        h.transport.enqueue(Fixtures.noContent)
        pushee.handleNotificationResponse(userInfo: Self.payload(url: "acme://orders/1042"), actionIdentifier: PusheeActionIdentifier.defaultTap)
        for _ in 0..<200 where h.transport.sentRequests.count < 2 { try await Task.sleep(nanoseconds: 5_000_000) }
        XCTAssertEqual(h.transport.sentRequests.last?.jsonBody?["type"] as? String, "clicked")
        try await waitForOpen()
        XCTAssertEqual(opened.value.map(\.absoluteString), ["acme://orders/1042"])
    }

    func testActionButtonDoesNotOpenTheLaunchURL() async throws {
        let pushee = makePushee()
        pushee.handleNotificationResponse(userInfo: Self.payload(url: "https://acme.example"), actionIdentifier: "track")
        pushee.handleNotificationResponse(userInfo: Self.payload(url: "https://acme.example"), actionIdentifier: PusheeActionIdentifier.dismiss)
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(opened.value, [])
    }

    func testOptOutKeepsTheURLButDoesNotOpenIt() async throws {
        let pushee = makePushee(opensLaunchURL: false)
        let stream = pushee.openedNotifications
        pushee.handleNotificationResponse(userInfo: Self.payload(url: "https://acme.example"), actionIdentifier: PusheeActionIdentifier.defaultTap)
        var iterator = stream.makeAsyncIterator()
        let open = await iterator.next()
        XCTAssertEqual(open?.launchURL?.absoluteString, "https://acme.example")
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(opened.value, [])
        XCTAssertTrue(PusheeOptions().opensLaunchURL, "on by default")
    }

    func testUnsafeLaunchURLIsNotOpened() async throws {
        let pushee = makePushee()
        pushee.handleNotificationResponse(userInfo: Self.payload(url: "javascript:alert(1)"), actionIdentifier: PusheeActionIdentifier.defaultTap)
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(opened.value, [])
    }

    // MARK: Silent pushes

    func testSilentPushReachesTheReceivedListenersWithoutEvents() async throws {
        let pushee = makePushee()
        await pushee.engine.start()
        h.transport.enqueue(Fixtures.registered(201))
        await pushee.engine.setDeviceToken(Fixtures.tokenBytes)
        let received = expectation(description: "received")
        pushee.onNotificationReceived { notification in
            XCTAssertTrue(notification.isSilent)
            XCTAssertEqual(notification.data["sync"], "orders")
            received.fulfill()
        }
        XCTAssertTrue(pushee.handleBackgroundNotification(userInfo: Self.silentPayload))
        await fulfillment(of: [received], timeout: 2)
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(h.transport.sentRequests.count, 1, "only the registration: no received event, as before")
    }

    func testBackgroundCallForAVisiblePushIsIgnored() async throws {
        let pushee = makePushee()
        let called = LockedCounter()
        pushee.onNotificationReceived { _ in called.increment() }
        XCTAssertFalse(pushee.handleBackgroundNotification(userInfo: FacadeTests.payload))
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(called.value, 0, "visible pushes reach the listeners through the notification-center delegate")
    }
}
