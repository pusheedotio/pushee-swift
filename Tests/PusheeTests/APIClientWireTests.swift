import XCTest
@testable import PusheeCore

/// The exact requests of `docs/sdk-contract.md`: paths, methods, headers, bodies, and the error table.
final class APIClientWireTests: XCTestCase {
    var transport: MockTransport!
    var client: PusheeAPIClient!

    override func setUp() {
        transport = MockTransport()
        client = PusheeAPIClient(endpoint: PusheeEndpoint(appKey: Fixtures.appKey), transport: transport)
    }

    func testRegistrationMatchesTheContractsFirstRegistrationExample() async throws {
        transport.enqueue(Fixtures.registered(201))
        let result = try await client.register(RegistrationRequest(
            deviceSecret: Fixtures.secret,
            platform: "ios",
            appIdentifier: "com.acme.app",
            token: Fixtures.tokenHex,
            deviceId: Fixtures.deviceId,
            sdkVersion: "1.0.0",
            apnsEnvironment: .sandbox,
            notificationsEnabled: true,
            timezone: "Europe/Berlin",
            language: "de-DE",
            country: "DE"
        ))
        XCTAssertEqual(result, RegistrationResult(id: Fixtures.subscriberId, identity: IdentityRequirement(required: false, verified: false), created: true))

        let request = try XCTUnwrap(transport.sentRequests.first)
        XCTAssertEqual(request.url?.absoluteString, "https://pushee.io/api/v1/sdk/devices")
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-Pushee-App-Key"), Fixtures.appKey)
        XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Accept"), "application/json")
        XCTAssertNil(request.value(forHTTPHeaderField: "X-Pushee-Device-Secret"), "registration sends the secret in the body only")
        XCTAssertJSONEqual(request.jsonBody, [
            "device_secret": Fixtures.secret,
            "platform": "ios",
            "app_identifier": "com.acme.app",
            "token": "a1b2c3d4e5f60718293a4b5c6d7e8f90a1b2c3d4e5f60718293a4b5c6d7e8f90",
            "device_id": "3f2b8c1e-9a47-4d6e-b1c5-7e0a2d94f8aa",
            "sdk_version": "1.0.0",
            "apns_environment": "sandbox",
            "notifications_enabled": true,
            "timezone": "Europe/Berlin",
            "language": "de-DE",
            "country": "DE",
        ])
        XCTAssertTrue(request.bodyString.contains(#""notifications_enabled":true"#), "a JSON boolean, not 1")
    }

    func testRegistrationOmitsUnsetOptionalFields() async throws {
        transport.enqueue(Fixtures.registered(200))
        let result = try await client.register(RegistrationRequest(deviceSecret: Fixtures.secret, appIdentifier: "com.acme.app", token: Fixtures.tokenHex, sdkVersion: nil))
        XCTAssertFalse(result.created)
        XCTAssertEqual(Set(try XCTUnwrap(transport.sentRequests.first?.jsonBody).keys), ["device_secret", "platform", "app_identifier", "token"])
    }

    func testRegistrationSendsValidAppVersionOSVersionAndDeviceModel() async throws {
        transport.enqueue(Fixtures.registered(200))
        _ = try await client.register(RegistrationRequest(
            deviceSecret: Fixtures.secret, appIdentifier: "com.acme.app", token: Fixtures.tokenHex,
            appVersion: "1.0.0+42", osVersion: "17.4.1", deviceModel: "Pixel 8 (Pro)"
        ))
        let body = try XCTUnwrap(transport.sentRequests.first?.jsonBody)
        XCTAssertEqual(body["app_version"] as? String, "1.0.0+42")
        XCTAssertEqual(body["os_version"] as? String, "17.4.1")
        XCTAssertEqual(body["device_model"] as? String, "Pixel 8 (Pro)")
    }

    func testRegistrationDropsEmptyOrInvalidAppVersionOSVersionAndDeviceModel() {
        let cases: [(String?, String?, String?)] = [
            (nil, nil, nil),
            ("", "", ""),
            ("  ", " ", "\n"),
            ("1.0 beta", "17/4", "Pixel 8\u{2122}"),
            (String(repeating: "1", count: 33), String(repeating: "1", count: 33), String(repeating: "x", count: 65)),
            ("1.0\n2", "v1;rm", "Pixel\n8"),
        ]
        for (app, os, model) in cases {
            let body = RegistrationRequest(
                deviceSecret: Fixtures.secret, appIdentifier: "com.acme.app", token: Fixtures.tokenHex,
                appVersion: app, osVersion: os, deviceModel: model
            ).jsonObject
            XCTAssertNil(body["app_version"], "\(String(describing: app))")
            XCTAssertNil(body["os_version"], "\(String(describing: os))")
            XCTAssertNil(body["device_model"], "\(String(describing: model))")
        }
        XCTAssertEqual(PusheeValidation.sanitizedVersion(" 17.4 "), "17.4", "surrounding whitespace is trimmed")
        XCTAssertEqual(PusheeValidation.sanitizedDeviceModel(String(repeating: "x", count: 64))?.count, 64)
    }

    func testRegistrationReadsTheIdentityState() async throws {
        transport.enqueue(Fixtures.registered(200, required: true, verified: true))
        let result = try await client.register(RegistrationRequest(deviceSecret: Fixtures.secret, appIdentifier: "com.acme.app", token: Fixtures.tokenHex))
        XCTAssertEqual(result.identity, IdentityRequirement(required: true, verified: true))
    }

    func testIdentityWithHash() async throws {
        transport.enqueue(Fixtures.identity("user-42", verified: true))
        let result = try await client.setIdentity(subscriberId: Fixtures.subscriberId, deviceSecret: Fixtures.secret, externalId: "user-42", identityHash: Fixtures.identityHash)
        XCTAssertEqual(result, IdentityResult(subscriberId: Fixtures.subscriberId, externalId: "user-42", identityVerified: true))
        let request = try XCTUnwrap(transport.sentRequests.first)
        XCTAssertEqual(request.pathAndMethod, "PUT /api/v1/sdk/devices/\(Fixtures.subscriberId)/identity")
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-Pushee-Device-Secret"), Fixtures.secret)
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-Pushee-App-Key"), Fixtures.appKey)
        XCTAssertEqual(request.bodyString, #"{"external_id":"user-42","identity_hash":"\#(Fixtures.identityHash)"}"#)
    }

    func testIdentityWithoutHashOmitsTheHashKey() async throws {
        transport.enqueue(Fixtures.identity("user-42", verified: false))
        _ = try await client.setIdentity(subscriberId: Fixtures.subscriberId, deviceSecret: Fixtures.secret, externalId: "user-42", identityHash: nil)
        XCTAssertEqual(transport.sentRequests.first?.bodyString, #"{"external_id":"user-42"}"#)
    }

    func testLogoutSendsAnExplicitNullExternalId() async throws {
        transport.enqueue(Fixtures.identity(nil, verified: false))
        let result = try await client.setIdentity(subscriberId: Fixtures.subscriberId, deviceSecret: Fixtures.secret, externalId: nil, identityHash: nil)
        XCTAssertNil(result.externalId)
        XCTAssertEqual(transport.sentRequests.first?.bodyString, #"{"external_id":null}"#, "the key must be present (a body without it is a 422)")
    }

    func testTagsBodyAndResponse() async throws {
        transport.enqueue(status: 200, json: #"{"tags":{"level":"7","logged_in":"true","plan":"pro"}}"#)
        let tags = try await client.updateTags(subscriberId: Fixtures.subscriberId, deviceSecret: Fixtures.secret, tags: [
            "plan": .string("pro"), "logged_in": .bool(true), "level": .int(7),
        ])
        XCTAssertEqual(tags, ["level": "7", "logged_in": "true", "plan": "pro"])
        let request = try XCTUnwrap(transport.sentRequests.first)
        XCTAssertEqual(request.pathAndMethod, "PUT /api/v1/sdk/devices/\(Fixtures.subscriberId)/tags")
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-Pushee-Device-Secret"), Fixtures.secret)
        XCTAssertEqual(request.bodyString, #"{"tags":{"level":7,"logged_in":true,"plan":"pro"}}"#)
    }

    func testTagsResponseWithRejectedTags() async throws {
        transport.enqueue(status: 200, json: #"{"tags":{"plan":"pro"},"rejected_tags":["level"]}"#)
        let result = try await client.updateTagsResult(subscriberId: Fixtures.subscriberId, deviceSecret: Fixtures.secret, tags: [
            "plan": .string("pro"), "level": .string("high"),
        ])
        XCTAssertEqual(result, TagUpdateResult(tags: ["plan": "pro"], rejectedTags: ["level"]))

        transport.enqueue(status: 200, json: #"{"tags":{"plan":"pro"},"rejected_tags":"level"}"#)
        let tolerant = try await client.updateTagsResult(subscriberId: Fixtures.subscriberId, deviceSecret: Fixtures.secret, tags: ["plan": .string("pro")])
        XCTAssertEqual(tolerant, TagUpdateResult(tags: ["plan": "pro"], rejectedTags: []), "a malformed rejected_tags is ignored")
    }

    func testTagRemovalSendsNull() async throws {
        transport.enqueue(status: 200, json: #"{"tags":{}}"#)
        let tags = try await client.updateTags(subscriberId: Fixtures.subscriberId, deviceSecret: Fixtures.secret, tags: ["logged_in": nil, "plan": nil])
        XCTAssertEqual(tags, [:])
        XCTAssertEqual(transport.sentRequests.first?.bodyString, #"{"tags":{"logged_in":null,"plan":null}}"#)
    }

    func testEventMatchesTheContractExample() async throws {
        transport.enqueue(Fixtures.noContent)
        try await client.sendEvent(subscriberId: Fixtures.subscriberId, deviceSecret: Fixtures.secret, notificationId: Fixtures.notificationId, type: .clicked, action: "track")
        let request = try XCTUnwrap(transport.sentRequests.first)
        XCTAssertEqual(request.pathAndMethod, "POST /api/v1/sdk/events")
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-Pushee-Device-Secret"), Fixtures.secret)
        XCTAssertJSONEqual(request.jsonBody, [
            "subscriber": Fixtures.subscriberId,
            "notification": Fixtures.notificationId,
            "type": "clicked",
            "action": "track",
        ])
    }

    func testEventWithoutActionOmitsIt() async throws {
        transport.enqueue(Fixtures.noContent)
        try await client.sendEvent(subscriberId: Fixtures.subscriberId, deviceSecret: Fixtures.secret, notificationId: Fixtures.notificationId, type: .received, action: nil)
        XCTAssertEqual(Set(try XCTUnwrap(transport.sentRequests.first?.jsonBody).keys), ["subscriber", "notification", "type"])
    }

    func testPing() async throws {
        transport.enqueue(status: 200, json: #"{"project":"01projectid"}"#)
        let project = try await client.ping()
        XCTAssertEqual(project, "01projectid")
        let request = try XCTUnwrap(transport.sentRequests.first)
        XCTAssertEqual(request.pathAndMethod, "POST /api/v1/sdk/ping")
        XCTAssertNil(request.httpBody)
        XCTAssertNil(request.value(forHTTPHeaderField: "X-Pushee-Device-Secret"))
    }

    func testEventTypesMatchTheContract() {
        XCTAssertEqual(PusheeEventType.allCases.map(\.rawValue), ["received", "opened", "clicked"])
    }

    // MARK: Errors

    func testErrorTable() {
        func map(_ status: Int, _ body: String = "", headers: [String: String] = [:]) -> PusheeError {
            PusheeAPIClient.error(for: HTTPResponse(status: status, headers: headers, body: Data(body.utf8)))
        }
        XCTAssertEqual(map(401, #"{"message":"Unauthenticated."}"#), .unauthenticated)
        XCTAssertEqual(map(402, #"{"message":"Subscriber limit reached for this plan.","code":"subscriber_limit_reached"}"#), .subscriberLimitReached)
        XCTAssertEqual(map(402, #"{"message":"Payment Required"}"#), .http(status: 402))
        XCTAssertEqual(map(404, #"{"message":"Not found."}"#), .notFound)
        XCTAssertEqual(
            map(422, #"{"message":"The token field is required.","errors":{"token":["The token field is required."]}}"#),
            .validation(message: "The token field is required.", fields: ["token": ["The token field is required."]])
        )
        XCTAssertEqual(map(429, #"{"message":"Too Many Attempts."}"#, headers: ["Retry-After": "42"]), .rateLimited(retryAfter: 42))
        XCTAssertEqual(map(429, #"{"message":"Too Many Attempts."}"#, headers: ["retry-after": "7"]), .rateLimited(retryAfter: 7), "header lookup is case-insensitive")
        XCTAssertEqual(map(429), .rateLimited(retryAfter: nil))
        XCTAssertEqual(map(500), .server(status: 500))
        XCTAssertEqual(map(503, "<html>Service Unavailable</html>"), .server(status: 503))
        XCTAssertEqual(map(405, #"{"message":"The POST method is not supported."}"#), .http(status: 405))
        XCTAssertEqual(map(413, "<html><body>413 Request Entity Too Large</body></html>"), .http(status: 413))
        XCTAssertTrue(map(500).isTransient)
        XCTAssertTrue(map(429).isTransient)
        XCTAssertFalse(map(401).isTransient)
        XCTAssertFalse(map(422, "{}").isTransient)
        XCTAssertTrue(map(422, #"{"message":"Identity hash is invalid.","errors":{"identity_hash":["Identity hash is invalid."]}}"#).isIdentityHashRejected)
    }

    func testRetryAfterAsHTTPDate() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        let header = formatter.string(from: now.addingTimeInterval(90))
        XCTAssertEqual(PusheeAPIClient.retryAfter(header, now: now) ?? -1, 90, accuracy: 1)
        XCTAssertNil(PusheeAPIClient.retryAfter("soon"))
    }

    func testNetworkErrorsAreMapped() async {
        transport.enqueueNetworkError(.timedOut)
        do {
            _ = try await client.ping()
            XCTFail("expected an error")
        } catch {
            XCTAssertEqual(error as? PusheeError, .network(code: URLError.timedOut.rawValue))
        }
    }

    func testUnexpectedSuccessBodyIsInvalidResponse() async {
        transport.enqueue(status: 201, json: "<html>")
        do {
            _ = try await client.register(RegistrationRequest(deviceSecret: Fixtures.secret, appIdentifier: "com.acme.app", token: Fixtures.tokenHex))
            XCTFail("expected an error")
        } catch {
            XCTAssertEqual(error as? PusheeError, .invalidResponse)
        }
    }

    func testSubscriberIdIsPercentEncodedInThePath() throws {
        let request = try client.makeRequest(method: "PUT", path: "/api/v1/sdk/devices/\(PusheeAPIClient.pathComponent("a/b"))/tags", body: [:], deviceSecret: nil)
        XCTAssertEqual(request.url?.absoluteString, "https://pushee.io/api/v1/sdk/devices/a%2Fb/tags")
    }

    func testErrorDescriptionsCarryNoValues() {
        let error = PusheeError.validation(message: "The device secret field must be 32 to 128 random characters.", fields: ["device_secret": ["x"]])
        XCTAssertFalse(error.description.contains(Fixtures.secret))
        XCTAssertTrue(error.description.contains("device_secret"))
    }

    // MARK: Live Activities

    func testRegisterLiveActivity() async throws {
        transport.enqueue(status: 200, json: "{}")
        try await client.registerLiveActivity(subscriberId: Fixtures.subscriberId, deviceSecret: Fixtures.secret, activityId: "order:1042", activityType: "DeliveryAttributes", token: "aabbccddeeff00112233445566778899")
        let request = try XCTUnwrap(transport.sentRequests.first)
        XCTAssertEqual(request.url?.absoluteString, "https://pushee.io/api/v1/sdk/devices/\(Fixtures.subscriberId)/live-activities/order:1042")
        XCTAssertEqual(request.httpMethod, "PUT")
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-Pushee-App-Key"), Fixtures.appKey)
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-Pushee-Device-Secret"), Fixtures.secret)
        XCTAssertEqual(request.bodyString, #"{"activity_type":"DeliveryAttributes","token":"aabbccddeeff00112233445566778899"}"#)
    }

    func testRemoveLiveActivity() async throws {
        transport.enqueue(Fixtures.noContent)
        try await client.removeLiveActivity(subscriberId: Fixtures.subscriberId, deviceSecret: Fixtures.secret, activityId: "order-1042")
        let request = try XCTUnwrap(transport.sentRequests.first)
        XCTAssertEqual(request.pathAndMethod, "DELETE /api/v1/sdk/devices/\(Fixtures.subscriberId)/live-activities/order-1042")
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-Pushee-Device-Secret"), Fixtures.secret)
        XCTAssertNil(request.httpBody)
    }

    func testSetPushToStartToken() async throws {
        transport.enqueue(status: 200, json: "{}")
        try await client.setPushToStartToken(subscriberId: Fixtures.subscriberId, deviceSecret: Fixtures.secret, activityType: "DeliveryAttributes", token: "aabbccddeeff00112233445566778899")
        let request = try XCTUnwrap(transport.sentRequests.first)
        XCTAssertEqual(request.pathAndMethod, "PUT /api/v1/sdk/devices/\(Fixtures.subscriberId)/live-activity-types/DeliveryAttributes/push-to-start")
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-Pushee-Device-Secret"), Fixtures.secret)
        XCTAssertEqual(request.bodyString, #"{"token":"aabbccddeeff00112233445566778899"}"#)
    }

    func testRemovePushToStartToken() async throws {
        transport.enqueue(Fixtures.noContent)
        try await client.removePushToStartToken(subscriberId: Fixtures.subscriberId, deviceSecret: Fixtures.secret, activityType: "DeliveryAttributes")
        let request = try XCTUnwrap(transport.sentRequests.first)
        XCTAssertEqual(request.pathAndMethod, "DELETE /api/v1/sdk/devices/\(Fixtures.subscriberId)/live-activity-types/DeliveryAttributes/push-to-start")
        XCTAssertNil(request.httpBody)
    }

    func testLiveActivityErrorsAreMapped() async throws {
        transport.enqueue(Fixtures.unauthenticated)
        do {
            try await client.removeLiveActivity(subscriberId: Fixtures.subscriberId, deviceSecret: Fixtures.secret, activityId: "x")
            XCTFail("expected 401")
        } catch {
            XCTAssertEqual(error as? PusheeError, .unauthenticated)
        }
        transport.enqueue(.response(HTTPResponse(status: 422, body: Data(#"{"message":"The token field is invalid.","errors":{"token":["invalid"]}}"#.utf8))))
        do {
            try await client.setPushToStartToken(subscriberId: Fixtures.subscriberId, deviceSecret: Fixtures.secret, activityType: "T", token: "aabbccddeeff0011")
            XCTFail("expected 422")
        } catch {
            guard case .validation = error as? PusheeError else { return XCTFail("\(error)") }
        }
    }
}

/// The real `URLSessionTransport`, with a `URLProtocol` stub in place of the network.
final class URLSessionTransportTests: XCTestCase {
    final class StubProtocol: URLProtocol {
        nonisolated(unsafe) static var lastRequest: URLRequest?
        nonisolated(unsafe) static var lastBody: Data?

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            StubProtocol.lastRequest = request
            if let stream = request.httpBodyStream {
                stream.open()
                var data = Data()
                var buffer = [UInt8](repeating: 0, count: 4096)
                while stream.hasBytesAvailable {
                    let count = stream.read(&buffer, maxLength: buffer.count)
                    if count <= 0 { break }
                    data.append(buffer, count: count)
                }
                stream.close()
                StubProtocol.lastBody = data
            } else {
                StubProtocol.lastBody = request.httpBody
            }
            let response = HTTPURLResponse(url: request.url!, statusCode: 429, httpVersion: "HTTP/1.1", headerFields: ["Retry-After": "5", "Content-Type": "application/json"])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(#"{"message":"Too Many Attempts."}"#.utf8))
            client?.urlProtocolDidFinishLoading(self)
        }

        override func stopLoading() {}
    }

    func testHeadersAndBodyGoOnTheWireAnd429IsMapped() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubProtocol.self]
        let transport = URLSessionTransport(session: URLSession(configuration: configuration))
        let client = PusheeAPIClient(endpoint: PusheeEndpoint(appKey: Fixtures.appKey), transport: transport)
        do {
            try await client.sendEvent(subscriberId: Fixtures.subscriberId, deviceSecret: Fixtures.secret, notificationId: Fixtures.notificationId, type: .received, action: nil)
            XCTFail("expected 429")
        } catch {
            XCTAssertEqual(error as? PusheeError, .rateLimited(retryAfter: 5))
        }
        let request = try XCTUnwrap(StubProtocol.lastRequest)
        XCTAssertEqual(request.url?.absoluteString, "https://pushee.io/api/v1/sdk/events")
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-Pushee-App-Key"), Fixtures.appKey)
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-Pushee-Device-Secret"), Fixtures.secret)
        XCTAssertEqual(request.value(forHTTPHeaderField: "Accept"), "application/json")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json")
        let body = try XCTUnwrap(StubProtocol.lastBody)
        XCTAssertEqual(String(decoding: body, as: UTF8.self), #"{"notification":"\#(Fixtures.notificationId)","subscriber":"\#(Fixtures.subscriberId)","type":"received"}"#)
    }
}
