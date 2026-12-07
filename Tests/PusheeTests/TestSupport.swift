import Foundation
import XCTest
@testable import Pushee
@testable import PusheeCore

/// Records every request and answers from a script (or a handler).
final class MockTransport: HTTPTransport, @unchecked Sendable {
    enum Reply {
        case response(HTTPResponse)
        case failure(Error)
    }

    private let lock = NSLock()
    private var script: [Reply] = []
    private(set) var requests: [URLRequest] = []
    var handler: (@Sendable (URLRequest) throws -> HTTPResponse)?
    var delay: TimeInterval = 0
    /// Called when a request is sent, before the reply.
    var onSend: (@Sendable (URLRequest) -> Void)?

    func enqueue(_ replies: Reply...) {
        lock.lock(); script.append(contentsOf: replies); lock.unlock()
    }

    func enqueue(status: Int, json: String = "", headers: [String: String] = [:]) {
        enqueue(.response(HTTPResponse(status: status, headers: headers, body: Data(json.utf8))))
    }

    func enqueueNetworkError(_ code: URLError.Code = .notConnectedToInternet) {
        enqueue(.failure(URLError(code)))
    }

    var sentRequests: [URLRequest] {
        lock.lock(); defer { lock.unlock() }
        return requests
    }

    func send(_ request: URLRequest) async throws -> HTTPResponse {
        onSend?(request)
        if delay > 0 { try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000)) }
        let (reply, handler) = record(request)
        if let reply {
            switch reply {
            case let .response(response): return response
            case let .failure(error): throw error
            }
        }
        if let handler { return try handler(request) }
        XCTFail("Unexpected request \(request.httpMethod ?? "") \(request.url?.path ?? "")")
        return HTTPResponse(status: 599)
    }

    private func record(_ request: URLRequest) -> (Reply?, (@Sendable (URLRequest) throws -> HTTPResponse)?) {
        lock.lock(); defer { lock.unlock() }
        requests.append(request)
        return (script.isEmpty ? nil : script.removeFirst(), handler)
    }
}

extension URLRequest {
    var jsonBody: [String: Any]? {
        guard let httpBody else { return nil }
        return (try? JSONSerialization.jsonObject(with: httpBody)) as? [String: Any]
    }

    var bodyString: String { httpBody.map { String(decoding: $0, as: UTF8.self) } ?? "" }

    var pathAndMethod: String { "\(httpMethod ?? "?") \(url?.path ?? "?")" }
}

final class RecordingSleeper: PusheeSleeper, @unchecked Sendable {
    private let lock = NSLock()
    private var _delays: [TimeInterval] = []
    var delays: [TimeInterval] { lock.lock(); defer { lock.unlock() }; return _delays }

    func sleep(seconds: TimeInterval) async throws { record(seconds) }

    private func record(_ seconds: TimeInterval) {
        lock.lock(); _delays.append(seconds); lock.unlock()
    }
}

final class TestClock: PusheeClock, @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date
    init(_ date: Date = Date(timeIntervalSince1970: 1_800_000_000)) { current = date }
    var now: Date { lock.lock(); defer { lock.unlock() }; return current }
    func advance(_ seconds: TimeInterval) { lock.lock(); current = current.addingTimeInterval(seconds); lock.unlock() }
}

struct FixedRandom: PusheeRandom {
    var value: Double = 0.5
    func next() -> Double { value }
}

final class FakePlatform: PusheePlatform, @unchecked Sendable {
    private let lock = NSLock()
    private var _status: PusheePermissionStatus = .notDetermined
    var grantOnRequest = true
    private(set) var registerCalls = 0

    var status: PusheePermissionStatus {
        get { lock.lock(); defer { lock.unlock() }; return _status }
        set { lock.lock(); _status = newValue; lock.unlock() }
    }

    func authorizationStatus() async -> PusheePermissionStatus { status }

    func requestAuthorization(_ options: PusheeAuthorizationOptions) async throws -> Bool {
        if grantOnRequest { status = .authorized } else { status = .denied }
        return grantOnRequest
    }

    func registerForRemoteNotifications() async { countRegistration() }

    private func countRegistration() {
        lock.lock(); registerCalls += 1; lock.unlock()
    }
}

struct FakeDeviceInfo: DeviceInfoProvider {
    var timezone: String? = "Europe/Berlin"
    var language: String? = "de-DE"
    var country: String? = "DE"
    var appVersion: String? = "2.4.1"
    var osVersion: String? = "17.4.1"
    var deviceModel: String? = "iPhone15,2"
}

final class LogCapture: @unchecked Sendable {
    private let lock = NSLock()
    private var _lines: [(PusheeLogLevel, String)] = []
    var lines: [(PusheeLogLevel, String)] { lock.lock(); defer { lock.unlock() }; return _lines }
    var all: String { lines.map { "[\($0.0)] \($0.1)" }.joined(separator: "\n") }

    var handler: PusheeLogHandler {
        { [weak self] level, message in
            guard let self else { return }
            self.lock.lock(); self._lines.append((level, message)); self.lock.unlock()
        }
    }
}

enum Fixtures {
    static let appKey = "pk_test_0123456789abcdef"
    static let bundleId = "com.acme.app"
    static let deviceId = "3f2b8c1e-9a47-4d6e-b1c5-7e0a2d94f8aa"
    /// 32 bytes 0x01...0x20.
    static let randomBytes: [UInt8] = Array(1...32)
    static var secret: String { DeviceSecret.base64URL(randomBytes) }
    static let tokenBytes = Data([0xA1, 0xB2, 0xC3, 0xD4, 0xE5, 0xF6, 0x07, 0x18, 0x29, 0x3A, 0x4B, 0x5C, 0x6D, 0x7E, 0x8F, 0x90,
                                  0xA1, 0xB2, 0xC3, 0xD4, 0xE5, 0xF6, 0x07, 0x18, 0x29, 0x3A, 0x4B, 0x5C, 0x6D, 0x7E, 0x8F, 0x90])
    static let tokenHex = "a1b2c3d4e5f60718293a4b5c6d7e8f90a1b2c3d4e5f60718293a4b5c6d7e8f90"
    static let rotatedTokenHex = "0f9e8d7c6b5a49382716f5e4d3c2b1a00f9e8d7c6b5a49382716f5e4d3c2b1a0"
    static let subscriberId = "01jc5x3k9m2v7n4q8r6t0y1sub"
    static let notificationId = "01jc5x3k9m2v7n4q8r6t0y1zab"
    static let identityHash = "86a7fc2883ace458e6fe1fb45d4672e7a35adc38383b0e1b0870cd6a42d1ddd8"

    static func registered(_ status: Int = 201, required: Bool = false, verified: Bool = false, id: String = subscriberId) -> MockTransport.Reply {
        .response(HTTPResponse(status: status, body: Data(#"{"id":"\#(id)","identity":{"required":\#(required),"verified":\#(verified)}}"#.utf8)))
    }

    static func identity(_ externalId: String?, verified: Bool) -> MockTransport.Reply {
        let ext = externalId.map { "\"\($0)\"" } ?? "null"
        return .response(HTTPResponse(status: 200, body: Data(#"{"id":"\#(subscriberId)","external_id":\#(ext),"identity_verified":\#(verified)}"#.utf8)))
    }

    static let noContent = MockTransport.Reply.response(HTTPResponse(status: 204))
    static let unauthenticated = MockTransport.Reply.response(HTTPResponse(status: 401, body: Data(#"{"message":"Unauthenticated."}"#.utf8)))
    static let limitReached = MockTransport.Reply.response(HTTPResponse(status: 402, body: Data(#"{"message":"Subscriber limit reached for this plan.","code":"subscriber_limit_reached"}"#.utf8)))
    static func serverError(_ status: Int = 500) -> MockTransport.Reply { .response(HTTPResponse(status: status, body: Data(#"{"message":"Server Error"}"#.utf8))) }
    static func rateLimited(retryAfter: String) -> MockTransport.Reply {
        .response(HTTPResponse(status: 429, headers: ["Retry-After": retryAfter], body: Data(#"{"message":"Too Many Attempts."}"#.utf8)))
    }
    static let network = MockTransport.Reply.failure(URLError(.notConnectedToInternet))
}

/// One engine plus its fakes. `relaunch()` builds a new engine on the same storage (an app restart).
final class EngineHarness: @unchecked Sendable {
    let transport = MockTransport()
    let secureStore = InMemorySecureStore()
    let keyValueStore = InMemoryKeyValueStore()
    let platform = FakePlatform()
    let sleeper = RecordingSleeper()
    let clock = TestClock()
    let logs = LogCapture()
    var engine: PusheeEngine!
    var configuration: EngineConfiguration

    init(apnsEnvironment: APNsEnvironment = .sandbox, configure: (inout EngineConfiguration) -> Void = { _ in }) {
        configuration = EngineConfiguration(
            endpoint: PusheeEndpoint(appKey: Fixtures.appKey),
            appIdentifier: Fixtures.bundleId,
            apnsEnvironment: apnsEnvironment
        )
        configuration.automaticBackgroundRetry = false
        configure(&configuration)
        engine = makeEngine()
    }

    var dependencies: EngineDependencies {
        EngineDependencies(
            transport: transport,
            secureStore: secureStore,
            keyValueStore: keyValueStore,
            platform: platform,
            deviceInfo: FakeDeviceInfo(),
            sleeper: sleeper,
            clock: clock,
            random: FixedRandom(),
            logger: PusheeLogger(minimumLevel: .debug, handler: logs.handler),
            randomBytes: { _ in Fixtures.randomBytes },
            makeDeviceId: { Fixtures.deviceId }
        )
    }

    func makeEngine() -> PusheeEngine {
        PusheeEngine(configuration: configuration, dependencies: dependencies)
    }

    func relaunch() {
        engine = makeEngine()
    }

    /// Registers the device (one 201) and forgets the request.
    func registerDevice(required: Bool = false, verified: Bool = false) async throws {
        transport.enqueue(Fixtures.registered(201, required: required, verified: verified))
        await engine.setDeviceToken(Fixtures.tokenBytes)
        let id = await engine.subscriberId
        XCTAssertEqual(id, Fixtures.subscriberId)
    }
}

func XCTAssertJSONEqual(_ actual: [String: Any]?, _ expected: [String: Any], file: StaticString = #filePath, line: UInt = #line) {
    guard let actual else { return XCTFail("No JSON body", file: file, line: line) }
    XCTAssertEqual(actual as NSDictionary, expected as NSDictionary, file: file, line: line)
}
