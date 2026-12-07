import XCTest
@testable import Pushee
@testable import PusheeCore

/// The public `Pushee` API on top of the engine (no UIKit: integrateWithSystem is off on macOS).
final class FacadeTests: XCTestCase {
    var h: EngineHarness!
    var pushee: Pushee!

    /// The contract's iOS payload example.
    static let payload: [AnyHashable: Any] = [
        "aps": ["alert": ["title": "Order shipped", "body": "Your order #1042 is on its way."], "sound": "default", "mutable-content": 1],
        "order_id": "1042",
        "deep_link": "acme://orders/1042",
        "pushee": [
            "image": "https://cdn.example.com/orders/1042.jpg",
            "actions": [["id": "track", "title": "Track"], ["id": "dismiss", "title": "Dismiss"]],
            "id": "01jc5x3k9m2v7n4q8r6t0y1zab",
        ],
    ]

    override func setUp() async throws {
        h = EngineHarness()
        pushee = makePushee()
        // Let the engine's start() run (no token yet, so nothing is sent).
        await pushee.engine.start()
    }

    func makePushee() -> Pushee {
        Pushee(
            appKey: Fixtures.appKey,
            options: PusheeOptions(appIdentifier: Fixtures.bundleId, apnsEnvironment: .sandbox, retryPolicy: RetryPolicy()),
            dependencies: h.dependencies,
            integrateWithSystem: false,
            automaticBackgroundRetry: false
        )
    }

    func testSetBadgeCountResetsTheCountTheExtensionIncrements() async {
        PusheeBadgeCount.add(4, in: h.keyValueStore)
        XCTAssertEqual(pushee.badgeCount, 4)
        await pushee.setBadgeCount(0)
        XCTAssertEqual(pushee.badgeCount, 0)
        XCTAssertEqual(PusheeBadgeCount.add(1, in: h.keyValueStore), 1, "the next increment starts from the reset count")
    }

    func register() async throws {
        h.transport.enqueue(Fixtures.registered(201))
        await pushee.engine.setDeviceToken(Fixtures.tokenBytes)
        let subscriber = await pushee.subscriberId
        XCTAssertEqual(subscriber, Fixtures.subscriberId)
    }

    func waitForRequests(_ count: Int) async throws {
        for _ in 0..<200 where h.transport.sentRequests.count < count {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertEqual(h.transport.sentRequests.count, count)
    }

    func testSharedInstance() {
        XCTAssertTrue(Pushee.shared === pushee)
    }

    func testLiveActivityFacadeTakesRawTokenBytes() async throws {
        try await register()
        h.transport.enqueue(.response(HTTPResponse(status: 200, body: Data("{}".utf8))), Fixtures.noContent)
        h.transport.enqueue(.response(HTTPResponse(status: 200, body: Data("{}".utf8))), Fixtures.noContent)
        try await pushee.enterLiveActivity(activityId: "order-1042", activityType: "PusheeLiveActivityAttributes", token: Fixtures.tokenBytes)
        XCTAssertEqual(h.transport.sentRequests.last?.jsonBody?["token"] as? String, Fixtures.tokenHex)
        try await pushee.exitLiveActivity(activityId: "order-1042")
        try await pushee.setPushToStartToken(Fixtures.tokenBytes, activityType: "PusheeLiveActivityAttributes")
        XCTAssertEqual(h.transport.sentRequests.last?.jsonBody?["token"] as? String, Fixtures.tokenHex)

        let removed = expectation(description: "removed")
        pushee.removePushToStartToken(activityType: "PusheeLiveActivityAttributes") { result in
            if case .success = result { removed.fulfill() }
        }
        await fulfillment(of: [removed], timeout: 2)
        XCTAssertEqual(h.transport.sentRequests.map(\.pathAndMethod).suffix(4), [
            "PUT /api/v1/sdk/devices/\(Fixtures.subscriberId)/live-activities/order-1042",
            "DELETE /api/v1/sdk/devices/\(Fixtures.subscriberId)/live-activities/order-1042",
            "PUT /api/v1/sdk/devices/\(Fixtures.subscriberId)/live-activity-types/PusheeLiveActivityAttributes/push-to-start",
            "DELETE /api/v1/sdk/devices/\(Fixtures.subscriberId)/live-activity-types/PusheeLiveActivityAttributes/push-to-start",
        ])
    }

    func testTapReportsClickedAndNotifiesListeners() async throws {
        try await register()
        h.transport.enqueue(Fixtures.noContent)
        let opened = expectation(description: "opened")
        pushee.onNotificationOpened { open in
            XCTAssertEqual(open.notification.id, Fixtures.notificationId)
            XCTAssertEqual(open.notification.data["deep_link"], "acme://orders/1042")
            XCTAssertNil(open.actionId)
            opened.fulfill()
        }
        pushee.handleNotificationResponse(userInfo: Self.payload, actionIdentifier: PusheeActionIdentifier.defaultTap)
        await fulfillment(of: [opened], timeout: 2)
        try await waitForRequests(2)
        XCTAssertJSONEqual(h.transport.sentRequests.last?.jsonBody, ["subscriber": Fixtures.subscriberId, "notification": Fixtures.notificationId, "type": "clicked"])
    }

    func testActionButtonReportsClickedWithTheAction() async throws {
        try await register()
        h.transport.enqueue(Fixtures.noContent)
        pushee.handleNotificationResponse(userInfo: Self.payload, actionIdentifier: "track")
        try await waitForRequests(2)
        XCTAssertEqual(h.transport.sentRequests.last?.jsonBody?["action"] as? String, "track")
        XCTAssertEqual(h.transport.sentRequests.last?.jsonBody?["type"] as? String, "clicked")
    }

    func testSystemDismissReportsNothing() async throws {
        try await register()
        pushee.handleNotificationResponse(userInfo: Self.payload, actionIdentifier: PusheeActionIdentifier.dismiss)
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(h.transport.sentRequests.count, 1)
    }

    func testForegroundPushReportsReceivedAndYieldsOnTheStream() async throws {
        try await register()
        h.transport.enqueue(Fixtures.noContent)
        let stream = pushee.receivedNotifications
        let presentation = pushee.handleForegroundNotification(userInfo: Self.payload)
        XCTAssertEqual(presentation, .default)
        var iterator = stream.makeAsyncIterator()
        let received = await iterator.next()
        XCTAssertEqual(received?.title, "Order shipped")
        try await waitForRequests(2)
        XCTAssertEqual(h.transport.sentRequests.last?.jsonBody?["type"] as? String, "received")
    }

    func testNonPusheePushIsPassedOnWithoutEvents() async throws {
        try await register()
        let stream = pushee.receivedNotifications
        pushee.handleForegroundNotification(userInfo: ["aps": ["alert": "hello"]])
        var iterator = stream.makeAsyncIterator()
        let received = await iterator.next()
        XCTAssertEqual(received?.isPusheeNotification, false)
        XCTAssertEqual(received?.body, "hello")
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(h.transport.sentRequests.count, 1)
    }

    func testColdStartTapIsReplayedToTheFirstListener() async throws {
        pushee.handleNotificationResponse(userInfo: Self.payload, actionIdentifier: PusheeActionIdentifier.defaultTap)
        let stream = pushee.openedNotifications
        var iterator = stream.makeAsyncIterator()
        let open = await iterator.next()
        XCTAssertEqual(open?.notification.id, Fixtures.notificationId)
    }

    func testCancelledSubscriptionStopsCallbacks() async throws {
        let called = LockedCounter()
        let subscription = pushee.onNotificationReceived { _ in called.increment() }
        subscription.cancel()
        pushee.handleForegroundNotification(userInfo: ["aps": ["alert": "x"]])
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(called.value, 0)
    }

    func testSubscriberLimitIsReportedToOnError() async throws {
        let reported = expectation(description: "error")
        pushee.onError { error in
            if error == .subscriberLimitReached { reported.fulfill() }
        }
        try await Task.sleep(nanoseconds: 20_000_000) // event handler hookup is async
        h.transport.enqueue(Fixtures.limitReached)
        await pushee.engine.setDeviceToken(Fixtures.tokenBytes)
        await fulfillment(of: [reported], timeout: 2)
    }

    func testClosureVariantOfLogin() async throws {
        try await register()
        h.transport.enqueue(Fixtures.identity("user-42", verified: false))
        let done = expectation(description: "login")
        pushee.login(externalId: "user-42") { result in
            XCTAssertEqual(try? result.get().externalId, "user-42")
            done.fulfill()
        }
        await fulfillment(of: [done], timeout: 2)
    }

    func testRemoveTagsSendsNulls() async throws {
        try await register()
        h.transport.enqueue(status: 200, json: #"{"tags":{}}"#)
        let tags = try await pushee.removeTags(["plan", "logged_in"])
        XCTAssertEqual(tags, [:])
        XCTAssertEqual(h.transport.sentRequests.last?.bodyString, #"{"tags":{"logged_in":null,"plan":null}}"#)
    }

    func testSetTagsWithLiterals() async throws {
        try await register()
        h.transport.enqueue(status: 200, json: #"{"tags":{"level":"7","logged_in":"true","plan":"pro"}}"#)
        _ = try await pushee.setTags(["plan": "pro", "logged_in": true, "level": 7])
        XCTAssertEqual(h.transport.sentRequests.last?.bodyString, #"{"tags":{"level":7,"logged_in":true,"plan":"pro"}}"#)
    }

    func testRequestPermissionRegistersWithNotificationsEnabled() async throws {
        try await register()
        h.transport.enqueue(Fixtures.registered(200))
        let granted = try await pushee.requestPermission()
        XCTAssertTrue(granted)
        XCTAssertEqual(h.platform.registerCalls, 1)
        XCTAssertEqual(h.transport.sentRequests.last?.jsonBody?["notifications_enabled"] as? Bool, true)
    }

    func testStaticTokenEntryPointBuffersUntilPusheeExists() async throws {
        // Simulate: the token arrives through PusheeAppDelegate before any Pushee instance.
        Pushee.resetSharedForTesting()
        Pushee.didRegisterForRemoteNotifications(deviceToken: Fixtures.tokenBytes)
        h.transport.enqueue(Fixtures.registered(201))
        let second = makePushee()
        for _ in 0..<200 where h.transport.sentRequests.isEmpty { try await Task.sleep(nanoseconds: 5_000_000) }
        XCTAssertEqual(h.transport.sentRequests.first?.jsonBody?["token"] as? String, Fixtures.tokenHex)
        _ = second
    }
}

final class PayloadTests: XCTestCase {
    func testParsesTheContractsIOSPayload() {
        let notification = PusheeNotification(userInfo: FacadeTests.payload)
        XCTAssertEqual(notification.id, "01jc5x3k9m2v7n4q8r6t0y1zab")
        XCTAssertEqual(notification.title, "Order shipped")
        XCTAssertEqual(notification.body, "Your order #1042 is on its way.")
        XCTAssertEqual(notification.imageURL?.absoluteString, "https://cdn.example.com/orders/1042.jpg")
        XCTAssertEqual(notification.actions, [PusheeAction(id: "track", title: "Track"), PusheeAction(id: "dismiss", title: "Dismiss")])
        XCTAssertEqual(notification.data, ["order_id": "1042", "deep_link": "acme://orders/1042"])
    }

    func testOnlyHTTPSImagesAndAtMostThreeActions() {
        let notification = PusheeNotification(userInfo: [
            "aps": ["alert": ["title": "t"]],
            "pushee": [
                "id": "n1",
                "image": "http://insecure.example.com/a.jpg",
                "actions": (1...5).map { ["id": "a\($0)", "title": "A\($0)"] },
            ],
        ])
        XCTAssertNil(notification.imageURL)
        XCTAssertEqual(notification.actions.count, 3)
        XCTAssertNil(notification.body)
    }

    func testTokenHex() {
        XCTAssertEqual(PushToken.hex(Fixtures.tokenBytes), Fixtures.tokenHex)
        XCTAssertEqual(PushToken.hex(Data([0x00, 0x0f, 0xff])), "000fff")
    }

    func testAPNsEnvironmentFromProvisioningProfile() {
        func profile(_ value: String?) -> Data {
            let entitlement = value.map { "<key>aps-environment</key><string>\($0)</string>" } ?? ""
            let plist = """
            <?xml version="1.0" encoding="UTF-8"?>
            <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
            <plist version="1.0"><dict><key>Entitlements</key><dict>\(entitlement)<key>get-task-allow</key><true/></dict></dict></plist>
            """
            // Binary CMS wrapper bytes around the plist, as in a real embedded.mobileprovision.
            return Data([0x30, 0x82, 0x1f, 0x00, 0x06, 0x09]) + Data(plist.utf8) + Data([0xa0, 0x82, 0x0b, 0x00])
        }
        XCTAssertEqual(APNsEnvironmentDetector.environment(fromProvisioningProfile: profile("development")), .sandbox)
        XCTAssertEqual(APNsEnvironmentDetector.environment(fromProvisioningProfile: profile("production")), .production)
        XCTAssertNil(APNsEnvironmentDetector.environment(fromProvisioningProfile: profile(nil)))
        XCTAssertNil(APNsEnvironmentDetector.environment(fromProvisioningProfile: Data("garbage".utf8)))
    }
}
