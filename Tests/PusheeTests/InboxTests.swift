import XCTest
@testable import Pushee
@testable import PusheeCore

extension Fixtures {
    static let messageId = "01jd0000000000000000000001"
    static var inboxPath: String { "/api/v1/sdk/devices/\(subscriberId)/inbox" }

    /// The contract's message object, plus an unknown field the SDK must ignore.
    static func inboxMessageJSON(id: String = messageId, read: Bool = false, title: String = "Your order shipped") -> String {
        #"""
        {"id":"\#(id)","notification":"\#(notificationId)","title":"\#(title)","body":"Arrives Tuesday",
         "image_url":"https://cdn.example.com/a.jpg","data":{"deep_link":"acme://orders/1","n":2,"nested":{"a":[1,true,null]}},
         "read":\#(read),"read_at":\#(read ? "\"2026-12-06T10:00:00+00:00\"" : "null"),
         "created_at":"2026-12-06T09:30:00+00:00","future_field":{"x":1}}
        """#
    }

    static func inboxPage(_ messages: [String], next: String?, unread: Int) -> MockTransport.Reply {
        let cursor = next.map { "\"\($0)\"" } ?? "null"
        let json = #"{"data":[\#(messages.joined(separator: ","))],"next_cursor":\#(cursor),"unread_count":\#(unread)}"#
        return .response(HTTPResponse(status: 200, body: Data(json.utf8)))
    }

    static func inboxMessage(id: String = messageId, read: Bool) -> MockTransport.Reply {
        .response(HTTPResponse(status: 200, body: Data(inboxMessageJSON(id: id, read: read).utf8)))
    }

    static let inboxNotFound = MockTransport.Reply.response(HTTPResponse(status: 404, body: Data(#"{"message":"Not found."}"#.utf8)))
}

/// The wire format of the inbox routes (`PusheeAPIClient`) and the message model.
final class InboxWireTests: XCTestCase {
    func testMessageDecodesTheContractObject() throws {
        let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(Fixtures.inboxMessageJSON(read: true).utf8)) as? [String: Any])
        let message = try XCTUnwrap(PusheeInboxMessage(json: json))
        XCTAssertEqual(message.id, Fixtures.messageId)
        XCTAssertEqual(message.notificationId, Fixtures.notificationId)
        XCTAssertEqual(message.title, "Your order shipped")
        XCTAssertEqual(message.body, "Arrives Tuesday")
        XCTAssertEqual(message.imageURL?.absoluteString, "https://cdn.example.com/a.jpg")
        XCTAssertEqual(message.deepLink, "acme://orders/1")
        XCTAssertEqual(message.data?["n"], .int(2))
        XCTAssertEqual(message.data?["nested"], .object(["a": .array([.int(1), .bool(true), .null])]))
        XCTAssertTrue(message.isRead)
        XCTAssertEqual(message.readAt, Date(timeIntervalSince1970: 1_796_551_200))
        XCTAssertEqual(message.createdAt, Date(timeIntervalSince1970: 1_796_549_400))
    }

    func testNullableFieldsAndNonHttpsImage() throws {
        let json: [String: Any] = [
            "id": "m1", "notification": "n1", "title": "T", "body": NSNull(), "image_url": "http://insecure.example.com/a.jpg",
            "data": NSNull(), "read": false, "read_at": NSNull(), "created_at": "2026-12-06T09:30:00.123Z",
        ]
        let message = try XCTUnwrap(PusheeInboxMessage(json: json))
        XCTAssertNil(message.body)
        XCTAssertNil(message.imageURL)
        XCTAssertNil(message.data)
        XCTAssertNil(message.readAt)
        XCTAssertFalse(message.isRead)
        XCTAssertNil(PusheeInboxMessage(json: ["id": "m1", "title": "T", "read": false, "created_at": "2026-12-06T09:30:00Z"]), "notification is required")
    }

    func testJSONValueRoundTripsThroughCodable() throws {
        let value = PusheeInboxValue.object(["a": .array([.int(1), .double(1.5), .string("x"), .bool(false), .null])])
        let decoded = try JSONDecoder().decode(PusheeInboxValue.self, from: JSONEncoder().encode(value))
        XCTAssertEqual(decoded, value)
    }

    func testListRequestAndPage() async throws {
        let transport = MockTransport()
        let api = PusheeAPIClient(endpoint: PusheeEndpoint(appKey: Fixtures.appKey), transport: transport)
        transport.enqueue(Fixtures.inboxPage([Fixtures.inboxMessageJSON(), #"{"id":"broken"}"#], next: "c+/=2", unread: 3))
        let page = try await api.inboxList(subscriberId: Fixtures.subscriberId, deviceSecret: Fixtures.secret, limit: 20, cursor: "c+/=1", unreadOnly: true)
        XCTAssertEqual(page.messages.map(\.id), [Fixtures.messageId], "malformed entries are skipped")
        XCTAssertEqual(page.nextCursor, "c+/=2")
        XCTAssertEqual(page.unreadCount, 3)

        let request = try XCTUnwrap(transport.sentRequests.first)
        XCTAssertEqual(request.httpMethod, "GET")
        XCTAssertEqual(request.url?.path, Fixtures.inboxPath)
        let items = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems ?? []
        XCTAssertEqual(items, [URLQueryItem(name: "limit", value: "20"), URLQueryItem(name: "cursor", value: "c+/=1"), URLQueryItem(name: "unread", value: "1")])
        XCTAssertTrue(request.url!.absoluteString.contains("cursor=c%2B"), "a + in the cursor is percent-encoded")
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-Pushee-App-Key"), Fixtures.appKey)
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-Pushee-Device-Secret"), Fixtures.secret)
        XCTAssertNil(request.httpBody)
    }

    func testListWithoutOptionsSendsNoQueryAndRejectsBadLimits() async throws {
        let transport = MockTransport()
        let api = PusheeAPIClient(endpoint: PusheeEndpoint(appKey: Fixtures.appKey), transport: transport)
        transport.enqueue(Fixtures.inboxPage([], next: nil, unread: 0))
        let page = try await api.inboxList(subscriberId: Fixtures.subscriberId, deviceSecret: Fixtures.secret, limit: nil, cursor: nil, unreadOnly: false)
        XCTAssertNil(page.nextCursor)
        XCTAssertNil(transport.sentRequests.first?.url?.query)
        for limit in [0, 51] {
            do {
                _ = try await api.inboxList(subscriberId: Fixtures.subscriberId, deviceSecret: Fixtures.secret, limit: limit, cursor: nil, unreadOnly: false)
                XCTFail("limit \(limit) should be rejected")
            } catch let error as PusheeError {
                guard case .invalidArgument = error else { return XCTFail("\(error)") }
            }
        }
        XCTAssertEqual(transport.sentRequests.count, 1)
    }

    func testMutationRoutes() async throws {
        let transport = MockTransport()
        let api = PusheeAPIClient(endpoint: PusheeEndpoint(appKey: Fixtures.appKey), transport: transport)
        transport.enqueue(.response(HTTPResponse(status: 200, body: Data(#"{"unread_count":4}"#.utf8))))
        transport.enqueue(Fixtures.inboxMessage(read: true))
        transport.enqueue(Fixtures.inboxMessage(read: false))
        transport.enqueue(.response(HTTPResponse(status: 200, body: Data(#"{"unread_count":0}"#.utf8))))
        transport.enqueue(.response(HTTPResponse(status: 204)))
        transport.enqueue(Fixtures.inboxNotFound)
        transport.enqueue(Fixtures.inboxNotFound)

        let s = Fixtures.subscriberId, secret = Fixtures.secret, id = Fixtures.messageId
        let unreadCount = try await api.inboxUnreadCount(subscriberId: s, deviceSecret: secret)
        XCTAssertEqual(unreadCount, 4)
        let read = try await api.inboxSetRead(subscriberId: s, deviceSecret: secret, messageId: id, read: true)
        XCTAssertTrue(read.isRead)
        let unread = try await api.inboxSetRead(subscriberId: s, deviceSecret: secret, messageId: id, read: false)
        XCTAssertFalse(unread.isRead)
        let afterAll = try await api.inboxMarkAllRead(subscriberId: s, deviceSecret: secret)
        XCTAssertEqual(afterAll, 0)
        try await api.inboxDelete(subscriberId: s, deviceSecret: secret, messageId: id)
        try await api.inboxDelete(subscriberId: s, deviceSecret: secret, messageId: id) // 404 = already gone
        do {
            _ = try await api.inboxSetRead(subscriberId: s, deviceSecret: secret, messageId: "other", read: true)
            XCTFail("404 on read must throw")
        } catch let error as PusheeError {
            XCTAssertEqual(error, .notFound)
        }

        XCTAssertEqual(transport.sentRequests.map(\.pathAndMethod), [
            "GET \(Fixtures.inboxPath)/unread-count",
            "POST \(Fixtures.inboxPath)/\(id)/read",
            "POST \(Fixtures.inboxPath)/\(id)/unread",
            "POST \(Fixtures.inboxPath)/read-all",
            "DELETE \(Fixtures.inboxPath)/\(id)",
            "DELETE \(Fixtures.inboxPath)/\(id)",
            "POST \(Fixtures.inboxPath)/other/read",
        ])
        XCTAssertTrue(transport.sentRequests.allSatisfy { $0.value(forHTTPHeaderField: "X-Pushee-Device-Secret") == secret })
    }

    func testValidationErrorIsMapped() async throws {
        let transport = MockTransport()
        let api = PusheeAPIClient(endpoint: PusheeEndpoint(appKey: Fixtures.appKey), transport: transport)
        transport.enqueue(status: 422, json: #"{"message":"The cursor is invalid.","errors":{"cursor":["The cursor is invalid."]}}"#)
        do {
            _ = try await api.inboxList(subscriberId: Fixtures.subscriberId, deviceSecret: Fixtures.secret, limit: nil, cursor: "bad", unreadOnly: false)
            XCTFail("expected 422")
        } catch let PusheeError.validation(_, fields) {
            XCTAssertEqual(fields.keys.sorted(), ["cursor"])
        }
    }
}

/// `PusheeInbox`: retries, 401 recovery, observable state.
@MainActor
final class InboxStoreTests: XCTestCase {
    func makeInbox() async throws -> (EngineHarness, PusheeInbox) {
        let h = EngineHarness()
        try await h.registerDevice()
        return (h, PusheeInbox(engine: h.engine))
    }

    func testNotRegisteredThrowsWithoutARequest() async throws {
        let h = EngineHarness()
        let inbox = PusheeInbox(engine: h.engine)
        do {
            _ = try await inbox.fetchUnreadCount()
            XCTFail("expected notRegistered")
        } catch let error as PusheeError {
            XCTAssertEqual(error, .notRegistered)
        }
        XCTAssertTrue(h.transport.sentRequests.isEmpty)
    }

    func testTransientErrorsAreRetriedWithBackoffThenThrownNotQueued() async throws {
        let (h, inbox) = try await makeInbox()
        h.transport.enqueue(Fixtures.serverError(503), Fixtures.network, .response(HTTPResponse(status: 200, body: Data(#"{"unread_count":2}"#.utf8))))
        let count = try await inbox.fetchUnreadCount()
        XCTAssertEqual(count, 2)
        XCTAssertEqual(inbox.unreadCount, 2)
        XCTAssertEqual(h.sleeper.delays.count, 2)

        h.transport.enqueue(Fixtures.serverError(), Fixtures.serverError(), Fixtures.serverError())
        do {
            _ = try await inbox.fetchUnreadCount()
            XCTFail("expected a server error")
        } catch let error as PusheeError {
            XCTAssertEqual(error, .server(status: 500))
        }
        XCTAssertEqual(inbox.unreadCount, 2, "unchanged after a failure")
    }

    func testClientErrorsAreNotRetried() async throws {
        let (h, inbox) = try await makeInbox()
        h.transport.enqueue(Fixtures.inboxNotFound)
        do {
            _ = try await inbox.markRead("unknown")
            XCTFail("expected notFound")
        } catch let error as PusheeError {
            XCTAssertEqual(error, .notFound)
        }
        XCTAssertEqual(h.transport.sentRequests.count, 2) // registration + one attempt
    }

    func test401ReRegistersOnceAndRetries() async throws {
        let (h, inbox) = try await makeInbox()
        h.transport.enqueue(Fixtures.unauthenticated, Fixtures.registered(200), .response(HTTPResponse(status: 200, body: Data(#"{"unread_count":1}"#.utf8))))
        let count = try await inbox.fetchUnreadCount()
        XCTAssertEqual(count, 1)
        XCTAssertEqual(h.transport.sentRequests.dropFirst().map(\.pathAndMethod), [
            "GET \(Fixtures.inboxPath)/unread-count",
            "POST /api/v1/sdk/devices",
            "GET \(Fixtures.inboxPath)/unread-count",
        ])
        // Secrets never reach the log.
        XCTAssertFalse(h.logs.all.contains(Fixtures.secret))
        XCTAssertFalse(h.logs.all.contains(Fixtures.tokenHex))
    }

    func testRefreshAndLoadMoreFollowTheCursor() async throws {
        let (h, inbox) = try await makeInbox()
        inbox.pageSize = 2
        h.transport.enqueue(Fixtures.inboxPage([Fixtures.inboxMessageJSON(id: "m1"), Fixtures.inboxMessageJSON(id: "m2", read: true)], next: "page2", unread: 2))
        await inbox.refresh()
        XCTAssertTrue(inbox.hasLoaded)
        XCTAssertTrue(inbox.hasMore)
        XCTAssertEqual(inbox.messages.map(\.id), ["m1", "m2"])
        XCTAssertEqual(inbox.unreadCount, 2)

        h.transport.enqueue(Fixtures.inboxPage([Fixtures.inboxMessageJSON(id: "m2"), Fixtures.inboxMessageJSON(id: "m3")], next: nil, unread: 2))
        await inbox.loadMore()
        XCTAssertEqual(inbox.messages.map(\.id), ["m1", "m2", "m3"], "duplicates across pages are dropped")
        XCTAssertFalse(inbox.hasMore)
        let requests = h.transport.sentRequests
        XCTAssertEqual(requests[requests.count - 1].url?.query, "limit=2&cursor=page2")

        await inbox.loadMore() // no more pages: no request
        XCTAssertEqual(h.transport.sentRequests.count, requests.count)
    }

    func testRefreshErrorGoesToLastError() async throws {
        let (h, inbox) = try await makeInbox()
        h.transport.enqueue(.response(HTTPResponse(status: 403)))
        await inbox.refresh()
        XCTAssertEqual(inbox.lastError, .http(status: 403))
        XCTAssertFalse(inbox.hasLoaded)
        XCTAssertFalse(inbox.isLoading)
    }

    func testMarkReadUpdatesStateAndRevertsOnFailure() async throws {
        let (h, inbox) = try await makeInbox()
        h.transport.enqueue(Fixtures.inboxPage([Fixtures.inboxMessageJSON(id: Fixtures.messageId)], next: nil, unread: 1))
        await inbox.refresh()

        h.transport.enqueue(.response(HTTPResponse(status: 403)))
        do { _ = try await inbox.markRead(Fixtures.messageId); XCTFail("expected 403") } catch {}
        XCTAssertFalse(inbox.messages[0].isRead)
        XCTAssertEqual(inbox.unreadCount, 1)

        h.transport.enqueue(Fixtures.inboxMessage(read: true))
        let updated = try await inbox.markRead(Fixtures.messageId)
        XCTAssertTrue(updated.isRead)
        XCTAssertTrue(inbox.messages[0].isRead)
        XCTAssertEqual(inbox.unreadCount, 0)

        h.transport.enqueue(Fixtures.inboxMessage(read: false))
        try await inbox.markUnread(Fixtures.messageId)
        XCTAssertFalse(inbox.messages[0].isRead)
        XCTAssertEqual(inbox.unreadCount, 1)
    }

    func testMarkAllReadAndDelete() async throws {
        let (h, inbox) = try await makeInbox()
        h.transport.enqueue(Fixtures.inboxPage([Fixtures.inboxMessageJSON(id: "m1"), Fixtures.inboxMessageJSON(id: "m2")], next: nil, unread: 2))
        await inbox.refresh()

        h.transport.enqueue(Fixtures.serverError(), Fixtures.serverError(), Fixtures.serverError())
        do { try await inbox.markAllRead(); XCTFail("expected 500") } catch {}
        XCTAssertEqual(inbox.unreadCount, 2, "reverted")
        XCTAssertEqual(inbox.messages.filter(\.isRead).count, 0)

        h.transport.enqueue(status: 200, json: #"{"unread_count":0}"#)
        try await inbox.markAllRead()
        XCTAssertEqual(inbox.unreadCount, 0)
        XCTAssertTrue(inbox.messages.allSatisfy(\.isRead))

        h.transport.enqueue(.response(HTTPResponse(status: 403)))
        do { try await inbox.delete("m1"); XCTFail("expected 403") } catch {}
        XCTAssertEqual(inbox.messages.map(\.id), ["m1", "m2"], "reinserted at its place")

        h.transport.enqueue(Fixtures.inboxNotFound)
        try await inbox.delete("m1") // 404 = already deleted = success
        XCTAssertEqual(inbox.messages.map(\.id), ["m2"])
        XCTAssertEqual(h.transport.sentRequests.last?.pathAndMethod, "DELETE \(Fixtures.inboxPath)/m1")
    }

    func testDeletingAnUnreadMessageLowersTheCount() async throws {
        let (h, inbox) = try await makeInbox()
        h.transport.enqueue(Fixtures.inboxPage([Fixtures.inboxMessageJSON(id: "m1")], next: nil, unread: 1))
        await inbox.refresh()
        h.transport.enqueue(.response(HTTPResponse(status: 204)))
        try await inbox.delete("m1")
        XCTAssertEqual(inbox.unreadCount, 0)
        XCTAssertTrue(inbox.messages.isEmpty)
    }
}

/// `pushee.inbox` on the facade: unread count refreshes on a foreground push.
@MainActor
final class InboxFacadeTests: XCTestCase {
    func testForegroundPushRefreshesTheUnreadCount() async throws {
        let h = EngineHarness()
        let pushee = Pushee(
            appKey: Fixtures.appKey,
            options: PusheeOptions(appIdentifier: Fixtures.bundleId, apnsEnvironment: .sandbox, retryPolicy: RetryPolicy()),
            dependencies: h.dependencies,
            integrateWithSystem: false,
            automaticBackgroundRetry: false
        )
        await pushee.engine.start()
        h.transport.enqueue(Fixtures.registered(201))
        await pushee.engine.setDeviceToken(Fixtures.tokenBytes)

        let counter = Counter()
        h.transport.handler = { request in
            if request.url?.path.hasSuffix("/inbox/unread-count") == true {
                let n = counter.increment()
                return HTTPResponse(status: 200, body: Data(#"{"unread_count":\#(n)}"#.utf8))
            }
            return HTTPResponse(status: 204)
        }
        let inbox = pushee.inbox
        XCTAssertTrue(pushee.inbox === inbox, "one inbox per instance")
        for _ in 0..<200 where inbox.unreadCount != 1 { try await Task.sleep(nanoseconds: 5_000_000) }
        XCTAssertEqual(inbox.unreadCount, 1, "fetched when the inbox is first used")

        pushee.handleForegroundNotification(userInfo: FacadeTests.payload)
        for _ in 0..<200 where inbox.unreadCount != 2 { try await Task.sleep(nanoseconds: 5_000_000) }
        XCTAssertEqual(inbox.unreadCount, 2, "refreshed after a push arrived")
        Pushee.resetSharedForTesting()
    }
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func increment() -> Int { lock.lock(); defer { lock.unlock() }; value += 1; return value }
}
