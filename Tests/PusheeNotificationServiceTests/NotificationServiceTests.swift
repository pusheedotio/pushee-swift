import UserNotifications
import XCTest
@testable import PusheeCore
@testable import PusheeNotificationService

final class StubTransport: HTTPTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var _requests: [URLRequest] = []
    let respond: @Sendable (URLRequest) throws -> HTTPResponse

    init(_ respond: @escaping @Sendable (URLRequest) throws -> HTTPResponse) {
        self.respond = respond
    }

    var requests: [URLRequest] { lock.lock(); defer { lock.unlock() }; return _requests }

    func send(_ request: URLRequest) async throws -> HTTPResponse {
        record(request)
        return try respond(request)
    }

    private func record(_ request: URLRequest) {
        lock.lock(); _requests.append(request); lock.unlock()
    }
}

final class FakeRegistrar: PusheeCategoryRegistrar, @unchecked Sendable {
    private let lock = NSLock()
    private var current: Set<UNNotificationCategory>
    private(set) var setCalls = 0

    init(_ categories: Set<UNNotificationCategory> = []) { current = categories }

    var registered: Set<UNNotificationCategory> { lock.lock(); defer { lock.unlock() }; return current }

    func categories() async -> Set<UNNotificationCategory> { registered }

    func setCategories(_ categories: Set<UNNotificationCategory>) {
        lock.lock(); current = categories; setCalls += 1; lock.unlock()
    }
}

final class NotificationServiceTests: XCTestCase {
    static let appKey = "pk_test_0123456789abcdef"
    /// A valid device secret from fixed bytes (base64url of 0x01...0x20).
    static let secret = DeviceSecret.base64URL(Array(1...32))
    static let subscriberId = "01jc5x3k9m2v7n4q8r6t0y1sub"
    static let notificationId = "01jc5x3k9m2v7n4q8r6t0y1zab"
    static let pngBytes = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0, 0, 0, 0])

    /// The contract's iOS payload example.
    static let payload: [AnyHashable: Any] = [
        "aps": ["alert": ["title": "Order shipped", "body": "Your order #1042 is on its way."], "sound": "default", "mutable-content": 1],
        "order_id": "1042",
        "deep_link": "acme://orders/1042",
        "pushee": [
            "image": "https://cdn.example.com/orders/1042.jpg",
            "actions": [["id": "track", "title": "Track"], ["id": "dismiss", "title": "Dismiss"]],
            "id": notificationId,
        ],
    ]

    var secureStore: InMemorySecureStore!
    var keyValueStore: InMemoryKeyValueStore!

    override func setUp() {
        secureStore = InMemorySecureStore()
        keyValueStore = InMemoryKeyValueStore()
    }

    /// What the app leaves behind after registering: credentials and subscriber id in the shared Keychain,
    /// app key in the App Group.
    func seedRegisteredApp() throws {
        let keychain = PusheeKeychain(store: secureStore)
        try secureStore.write(try JSONEncoder().encode(DeviceCredentials(secret: Self.secret, deviceId: "3f2b8c1e-9a47-4d6e-b1c5-7e0a2d94f8aa")), for: PusheeKeychain.Key.credentials)
        try keychain.setString(Self.subscriberId, for: PusheeKeychain.Key.subscriberId)
        PusheeSharedConfiguration(appKey: Self.appKey, keychainAccessGroup: nil).save(to: keyValueStore)
    }

    func content(_ userInfo: [AnyHashable: Any]) -> UNNotificationContent {
        let content = UNMutableNotificationContent()
        content.title = "Order shipped"
        content.body = "Your order #1042 is on its way."
        content.userInfo = userInfo
        return content
    }

    func makeHandler(api: StubTransport, images: StubTransport? = nil, registrar: FakeRegistrar = FakeRegistrar(), attachments: AttachmentRecorder = AttachmentRecorder(), logs: LogLines = LogLines()) -> PusheeNotificationServiceHandler {
        PusheeNotificationServiceHandler(
            configuration: PusheeServiceConfiguration(),
            transport: api,
            imageTransport: images ?? api,
            secureStore: secureStore,
            keyValueStore: keyValueStore,
            registrar: registrar,
            attachmentFactory: attachments.factory,
            logger: PusheeLogger(minimumLevel: .debug, handler: logs.handler)
        )
    }

    // MARK: Categories

    func testCategoryIdentifierIsStableAndDependsOnTheButtons() {
        let actions = [PusheeAction(id: "track", title: "Track"), PusheeAction(id: "dismiss", title: "Dismiss")]
        let id = PusheeCategories.identifier(for: actions)
        XCTAssertTrue(id.hasPrefix("pushee."))
        XCTAssertEqual(id.count, "pushee.".count + 16)
        XCTAssertEqual(id, PusheeCategories.identifier(for: actions))
        XCTAssertNotEqual(id, PusheeCategories.identifier(for: [PusheeAction(id: "track", title: "Verfolgen"), PusheeAction(id: "dismiss", title: "Dismiss")]))
        XCTAssertNotEqual(id, PusheeCategories.identifier(for: actions.reversed()))
        XCTAssertNotEqual(PusheeCategories.identifier(for: [PusheeAction(id: "a", title: "bc")]), PusheeCategories.identifier(for: [PusheeAction(id: "ab", title: "c")]))
    }

    func testCategoryMapsActionsToButtons() {
        let category = PusheeCategories.category(for: [PusheeAction(id: "track", title: "Track"), PusheeAction(id: "dismiss", title: "Dismiss")], openApp: true)
        XCTAssertEqual(category.actions.map(\.identifier), ["track", "dismiss"])
        XCTAssertEqual(category.actions.map(\.title), ["Track", "Dismiss"])
        XCTAssertTrue(category.actions.allSatisfy { $0.options.contains(.foreground) })
        let background = PusheeCategories.category(for: [PusheeAction(id: "track", title: "Track")], openApp: false)
        XCTAssertFalse(background.actions[0].options.contains(.foreground))
    }

    func testMergeKeepsTheAppsCategoriesAndCapsPushees() {
        let appCategory = UNNotificationCategory(identifier: "app.reply", actions: [], intentIdentifiers: [])
        var categories: Set<UNNotificationCategory> = [appCategory]
        var order: [String] = []
        for index in 0..<5 {
            let category = PusheeCategories.category(for: [PusheeAction(id: "a\(index)", title: "A")], openApp: true)
            (categories, order) = PusheeCategories.merged(existing: categories, adding: category, order: order, limit: 3)
        }
        XCTAssertTrue(categories.contains(appCategory))
        let pushee = categories.filter { $0.identifier.hasPrefix("pushee.") }.map(\.identifier)
        let newest = (2..<5).map { PusheeCategories.identifier(for: [PusheeAction(id: "a\($0)", title: "A")]) }
        XCTAssertEqual(Set(pushee), Set(newest))
        XCTAssertEqual(order, newest)
    }

    // MARK: Image download

    func testImageDownloadWritesAFileWithAnImageExtension() async throws {
        let transport = StubTransport { _ in HTTPResponse(status: 200, headers: ["Content-Type": "image/png"], body: Self.pngBytes) }
        let file = try await PusheeImageDownloader(transport: transport).download(URL(string: "https://cdn.example.com/x")!)
        defer { try? FileManager.default.removeItem(at: file) }
        XCTAssertEqual(file.pathExtension, "png")
        XCTAssertEqual(try Data(contentsOf: file), Self.pngBytes)
        XCTAssertEqual(transport.requests.first?.httpMethod, "GET")
        XCTAssertNil(transport.requests.first?.value(forHTTPHeaderField: "X-Pushee-App-Key"), "no Pushee credentials go to the image host")
        XCTAssertNil(transport.requests.first?.value(forHTTPHeaderField: "X-Pushee-Device-Secret"))
    }

    func testImageExtensionFallbacks() {
        let url = URL(string: "https://cdn.example.com/orders/1042.jpg")!
        XCTAssertEqual(PusheeImageDownloader.fileExtension(contentType: "image/jpeg; charset=binary", url: url, data: Data()), "jpg")
        XCTAssertEqual(PusheeImageDownloader.fileExtension(contentType: "application/octet-stream", url: url, data: Data()), "jpg")
        XCTAssertEqual(PusheeImageDownloader.fileExtension(contentType: nil, url: URL(string: "https://cdn.example.com/x")!, data: Data([0x47, 0x49, 0x46, 0x38, 0x39])), "gif")
        XCTAssertNil(PusheeImageDownloader.fileExtension(contentType: "text/html", url: URL(string: "https://cdn.example.com/x")!, data: Data("<html>".utf8)))
    }

    func testImageDownloadRejectsHTTPErrorsAndOversizedFiles() async {
        let downloader = { (status: Int, size: Int) in
            PusheeImageDownloader(transport: StubTransport { _ in HTTPResponse(status: status, headers: ["Content-Type": "image/png"], body: Data(count: size)) }, maxBytes: 100)
        }
        let url = URL(string: "https://cdn.example.com/a.png")!
        for (status, size, expected) in [(404, 10, PusheeImageDownloader.DownloadError.status(404)), (200, 101, .tooLarge), (200, 0, .tooLarge)] {
            do {
                _ = try await downloader(status, size).download(url)
                XCTFail("expected \(expected)")
            } catch {
                XCTAssertEqual(error as? PusheeImageDownloader.DownloadError, expected)
            }
        }
        do {
            _ = try await downloader(200, 10).download(URL(string: "http://cdn.example.com/a.png")!)
            XCTFail("expected notHTTPS")
        } catch {
            XCTAssertEqual(error as? PusheeImageDownloader.DownloadError, .notHTTPS)
        }
    }

    // MARK: process()

    func testProcessSetsTheCategoryAttachesTheImageAndReportsReceived() async throws {
        try seedRegisteredApp()
        let api = StubTransport { _ in HTTPResponse(status: 204) }
        let images = StubTransport { _ in HTTPResponse(status: 200, headers: ["Content-Type": "image/jpeg"], body: Data([0xFF, 0xD8, 0xFF, 0xE0])) }
        let registrar = FakeRegistrar()
        let attachments = AttachmentRecorder()
        let handler = makeHandler(api: api, images: images, registrar: registrar, attachments: attachments)

        let partials = PartialRecorder()
        let result = await handler.process(content(Self.payload)) { partials.record($0.categoryIdentifier) }

        let expectedCategory = PusheeCategories.identifier(for: [PusheeAction(id: "track", title: "Track"), PusheeAction(id: "dismiss", title: "Dismiss")])
        XCTAssertEqual(result.categoryIdentifier, expectedCategory)
        XCTAssertEqual(partials.values, [expectedCategory], "best attempt has the buttons before the image download")
        XCTAssertEqual(registrar.registered.map(\.identifier), [expectedCategory])
        XCTAssertEqual(images.requests.first?.url?.absoluteString, "https://cdn.example.com/orders/1042.jpg")
        XCTAssertEqual(attachments.urls.first?.pathExtension, "jpg")
        XCTAssertEqual(result.title, "Order shipped")

        let event = try XCTUnwrap(api.requests.first)
        XCTAssertEqual(event.url?.absoluteString, "https://pushee.io/api/v1/sdk/events")
        XCTAssertEqual(event.httpMethod, "POST")
        XCTAssertEqual(event.value(forHTTPHeaderField: "X-Pushee-App-Key"), Self.appKey)
        XCTAssertEqual(event.value(forHTTPHeaderField: "X-Pushee-Device-Secret"), Self.secret)
        XCTAssertEqual(event.timeoutInterval, 5, "short timeout inside the extension")
        let body = try XCTUnwrap(event.httpBody.flatMap { try JSONSerialization.jsonObject(with: $0) as? [String: Any] })
        XCTAssertEqual(body as NSDictionary, ["subscriber": Self.subscriberId, "notification": Self.notificationId, "type": "received"] as NSDictionary)
        XCTAssertTrue(EventQueueStore(store: keyValueStore).load(now: Date()).isEmpty)
    }

    // MARK: Badge option

    func testBadgeIncrementIsAddedToTheSharedCountNeverBelowZero() async throws {
        try seedRegisteredApp()
        let handler = makeHandler(api: StubTransport { _ in HTTPResponse(status: 204) })
        func push(_ pushee: [String: Any], aps: [String: Any] = ["alert": ["title": "Hi"], "mutable-content": 1]) -> [AnyHashable: Any] {
            ["aps": aps, "pushee": ["id": Self.notificationId].merging(pushee) { $1 }]
        }

        var result = await handler.process(content(push(["badge_increment": 2])))
        XCTAssertEqual(result.badge, 2)
        result = await handler.process(content(push(["badge_increment": 3])))
        XCTAssertEqual(result.badge, 5)
        XCTAssertEqual(PusheeBadgeCount.current(in: keyValueStore), 5, "kept in the App Group store for the next push")
        result = await handler.process(content(push(["badge_increment": -9])))
        XCTAssertEqual(result.badge, 0, "never below 0")

        // `set` arrives as aps.badge: recorded as the count the next increment starts from.
        result = await handler.process(content(push([:], aps: ["alert": ["title": "Hi"], "badge": 7])))
        XCTAssertEqual(PusheeBadgeCount.current(in: keyValueStore), 7)
        result = await handler.process(content(push(["badge_increment": 1])))
        XCTAssertEqual(result.badge, 8)

        // No badge option: the badge is left alone.
        result = await handler.process(content(Self.payload))
        XCTAssertNil(result.badge)
        XCTAssertEqual(PusheeBadgeCount.current(in: keyValueStore), 8)
    }

    func testCategoryIsNotRegisteredAgainWhenItExists() async throws {
        try seedRegisteredApp()
        let existing = PusheeCategories.category(for: [PusheeAction(id: "track", title: "Track"), PusheeAction(id: "dismiss", title: "Dismiss")], openApp: true)
        let registrar = FakeRegistrar([existing])
        let handler = makeHandler(api: StubTransport { request in
            request.url?.path == "/api/v1/sdk/events" ? HTTPResponse(status: 204) : HTTPResponse(status: 404)
        }, registrar: registrar)
        _ = await handler.process(content(Self.payload))
        XCTAssertEqual(registrar.setCalls, 0)
    }

    func testFailedImageStillShowsThePushWithButtons() async throws {
        try seedRegisteredApp()
        let api = StubTransport { _ in HTTPResponse(status: 204) }
        let images = StubTransport { _ in throw URLError(.timedOut) }
        let attachments = AttachmentRecorder()
        let result = await makeHandler(api: api, images: images, attachments: attachments).process(content(Self.payload))
        XCTAssertTrue(result.attachments.isEmpty)
        XCTAssertTrue(attachments.urls.isEmpty)
        XCTAssertFalse(result.categoryIdentifier.isEmpty)
        XCTAssertEqual(api.requests.count, 1)
    }

    func testOfflineReceivedIsQueuedForTheApp() async throws {
        try seedRegisteredApp()
        let api = StubTransport { _ in throw URLError(.notConnectedToInternet) }
        let ok = await makeHandler(api: api).reportReceived(notificationId: Self.notificationId)
        XCTAssertFalse(ok)
        let queued = EventQueueStore(store: keyValueStore).load(now: Date())
        XCTAssertEqual(queued.map(\.notificationId), [Self.notificationId])
        XCTAssertEqual(queued.map(\.type), [.received])
        XCTAssertEqual(api.requests.count, 1, "one attempt only inside the extension")
    }

    func testUnauthenticatedAndServerErrorsAreQueuedValidationIsDropped() async throws {
        try seedRegisteredApp()
        for (status, queued) in [(401, true), (503, true), (429, true), (422, false)] {
            keyValueStore.set(nil, forKey: EventQueueStore.storageKey)
            let api = StubTransport { _ in HTTPResponse(status: status, body: Data(#"{"message":"x"}"#.utf8)) }
            _ = await makeHandler(api: api).reportReceived(notificationId: Self.notificationId)
            XCTAssertEqual(EventQueueStore(store: keyValueStore).load(now: Date()).count, queued ? 1 : 0, "status \(status)")
        }
    }

    func testNoPrivacyConsentSendsAndQueuesNothing() async throws {
        try seedRegisteredApp()
        try PusheeKeychain(store: secureStore).setString("true", for: PusheeKeychain.Key.sendingBlocked)
        let api = StubTransport { _ in HTTPResponse(status: 204) }
        let ok = await makeHandler(api: api).reportReceived(notificationId: Self.notificationId)
        XCTAssertFalse(ok)
        XCTAssertTrue(api.requests.isEmpty)
        XCTAssertTrue(EventQueueStore(store: keyValueStore).load(now: Date()).isEmpty)
    }

    func testNotRegisteredYetQueuesWithoutARequest() async {
        PusheeSharedConfiguration(appKey: Self.appKey, keychainAccessGroup: nil).save(to: keyValueStore)
        let api = StubTransport { _ in HTTPResponse(status: 204) }
        _ = await makeHandler(api: api).reportReceived(notificationId: Self.notificationId)
        XCTAssertTrue(api.requests.isEmpty)
        XCTAssertEqual(EventQueueStore(store: keyValueStore).load(now: Date()).count, 1)
    }

    func testNonPusheePushIsUntouched() async throws {
        try seedRegisteredApp()
        let api = StubTransport { _ in HTTPResponse(status: 204) }
        let original = content(["aps": ["alert": "hi", "mutable-content": 1], "other": "x"])
        let result = await makeHandler(api: api).process(original)
        XCTAssertTrue(result === original || result.categoryIdentifier.isEmpty)
        XCTAssertTrue(api.requests.isEmpty)
    }

    func testPlainPushReportsReceivedWithoutCategoryOrImage() async throws {
        try seedRegisteredApp()
        let api = StubTransport { _ in HTTPResponse(status: 204) }
        let registrar = FakeRegistrar()
        let result = await makeHandler(api: api, registrar: registrar).process(content(["aps": ["alert": ["title": "t"]], "pushee": ["id": Self.notificationId]]))
        XCTAssertEqual(result.categoryIdentifier, "")
        XCTAssertEqual(registrar.setCalls, 0)
        XCTAssertEqual(api.requests.count, 1)
    }

    func testExplicitConfigurationWinsOverTheAppGroup() {
        let shared = PusheeSharedConfiguration(appKey: "pk_shared", keychainAccessGroup: nil)
        let explicit = PusheeServiceConfiguration(appKey: "pk_explicit")
        XCTAssertEqual(explicit.endpoint(shared: shared)?.appKey, "pk_explicit")
        XCTAssertEqual(PusheeServiceConfiguration().endpoint(shared: shared)?.appKey, "pk_shared")
        XCTAssertNil(PusheeServiceConfiguration().endpoint(shared: nil))
    }

    func testExtensionLogsContainNoSecrets() async throws {
        try seedRegisteredApp()
        let logs = LogLines()
        let api = StubTransport { _ in throw URLError(.timedOut) }
        _ = await makeHandler(api: api, logs: logs).process(content(Self.payload))
        XCTAssertFalse(logs.all.isEmpty)
        XCTAssertFalse(logs.all.contains(Self.secret))
        XCTAssertFalse(logs.all.contains(Self.appKey))
    }

    func testRealAttachmentFromADownloadedFile() async throws {
        let transport = StubTransport { _ in HTTPResponse(status: 200, headers: ["Content-Type": "image/png"], body: Self.pngBytes) }
        let file = try await PusheeImageDownloader(transport: transport).download(URL(string: "https://cdn.example.com/a.png")!)
        do {
            let attachment = try UNNotificationAttachment(identifier: "pushee-image", url: file, options: nil)
            XCTAssertEqual(attachment.identifier, "pushee-image")
        } catch {
            throw XCTSkip("UNNotificationAttachment is not available to a non-app test process: \(error)")
        }
    }
}

final class AttachmentRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var _urls: [URL] = []
    var urls: [URL] { lock.lock(); defer { lock.unlock() }; return _urls }

    var factory: PusheeNotificationServiceHandler.AttachmentFactory {
        { [self] url in
            self.lock.lock(); self._urls.append(url); self.lock.unlock()
            try? FileManager.default.removeItem(at: url)
            // A real attachment needs the system attachment store; tests only check the hand-off.
            throw NSError(domain: "test", code: 1)
        }
    }
}

final class PartialRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var _values: [String] = []
    var values: [String] { lock.lock(); defer { lock.unlock() }; return _values }
    func record(_ value: String) { lock.lock(); _values.append(value); lock.unlock() }
}

final class LogLines: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []
    var all: String { lock.lock(); defer { lock.unlock() }; return lines.joined(separator: "\n") }
    var handler: PusheeLogHandler {
        { [self] _, message in self.lock.lock(); self.lines.append(message); self.lock.unlock() }
    }
}
