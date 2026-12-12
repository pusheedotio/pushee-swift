import Foundation
import XCTest
@testable import PusheeCore

/// Replays the shared SDK contract fixtures (Contract/contract-rules.json, a copy of
/// sdks/contract/fixtures in the Pushee repository, kept in sync by `node sdks/contract/sync.mjs`).
/// The server's tests replay the same cases against the real API, so these expectations are the API's.
final class ContractFixturesTests: XCTestCase {
    private static func fixture(_ name: String) throws -> [String: Any] {
        let url = try XCTUnwrap(Bundle.module.url(forResource: name, withExtension: "json", subdirectory: "Contract"), "\(name).json is missing")
        return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
    }

    private static func cases(_ section: String) throws -> [[String: Any]] {
        let rules = try fixture("contract-rules")
        return try XCTUnwrap((rules[section] as? [String: Any])?["cases"] as? [[String: Any]], section)
    }

    private static func isBool(_ value: Any) -> Bool {
        guard let number = value as? NSNumber else { return false }
        return CFGetTypeID(number) == CFBooleanGetTypeID()
    }

    // MARK: Retry rules

    /// The contract's outcome for a response, from the SDK's own classification (`PusheeAPIClient.error(for:)`).
    private func outcome(status: Int?, retryAfter: String?, body: Any?) throws -> (String, TimeInterval?) {
        guard let status else { return (PusheeError.network(code: URLError.timedOut.rawValue).isTransient ? "retry" : "fail", nil) }
        if (200..<300).contains(status) { return ("success", nil) }
        var headers: [String: String] = [:]
        if let retryAfter { headers["Retry-After"] = retryAfter }
        let data = try body.map { try JSONSerialization.data(withJSONObject: $0) } ?? Data()
        let error = PusheeAPIClient.error(for: HTTPResponse(status: status, headers: headers, body: data))
        switch error {
        case let .rateLimited(seconds): return ("retry", seconds)
        case _ where error.isTransient: return ("retry", nil)
        case .unauthenticated: return ("unauthenticated", nil)
        case .subscriberLimitReached: return ("plan_limit", nil)
        default: return ("fail", nil)
        }
    }

    func testRetryCases() throws {
        let examples = try XCTUnwrap(try Self.fixture("contract-examples")["examples"] as? [String: Any])
        for c in try Self.cases("retry") {
            let name = c["name"] as? String ?? "?"
            let body = (c["body_example"] as? String).flatMap { examples[$0] }
            let (kind, seconds) = try outcome(status: c["status"] as? Int, retryAfter: c["retry_after"] as? String, body: body)
            XCTAssertEqual(kind, c["outcome"] as? String, name)
            if c["status"] as? Int == 429 {
                XCTAssertEqual(seconds, (c["retry_after_seconds"] as? NSNumber)?.doubleValue, name)
            }
        }
    }

    // MARK: Tags

    /// The checks `Pushee.setTags` runs before sending (PusheeEngine.updateTags): count, keys, values.
    /// Values the typed API cannot express (nested objects, lists) are invalid by construction.
    private func validateTags(_ tags: [String: Any]) throws {
        guard !tags.isEmpty else { throw PusheeError.invalidArgument("no tags given") }
        guard tags.count <= PusheeValidation.maxTagsPerRequest else { throw PusheeError.invalidArgument("too many tags") }
        for (key, raw) in tags {
            try PusheeValidation.validateTagKey(key)
            let value: TagValue?
            switch raw {
            case is NSNull: value = nil
            case let string as String: value = .string(string)
            case let number as NSNumber where Self.isBool(number): value = .bool(number.boolValue)
            case let number as NSNumber: value = CFNumberIsFloatType(number) ? .double(number.doubleValue) : .int(number.intValue)
            default: throw PusheeError.invalidArgument("not a tag value")
            }
            if let value { try PusheeValidation.validateTagValue(value) }
        }
    }

    func testTagCases() throws {
        for c in try Self.cases("tags") {
            let name = c["name"] as? String ?? "?"
            let tags = try XCTUnwrap(c["tags"] as? [String: Any], name)
            if c["valid"] as? Bool == true {
                XCTAssertNoThrow(try validateTags(tags), name)
            } else {
                XCTAssertThrowsError(try validateTags(tags), name)
            }
        }
    }

    // MARK: Custom events

    /// The checks `Pushee.trackEvent(name:untypedProperties:value:)` runs before queueing.
    private func validateEvent(_ event: [String: Any]) throws {
        try PusheeValidation.validateEventName(event["name"] as? String ?? "")
        if let properties = event["properties"] as? [String: Any] {
            _ = try PusheeValidation.eventProperties(from: properties)
        }
        if let value = event["value"] as? NSNumber {
            try PusheeValidation.validateEventValue(value.doubleValue)
        }
    }

    func testCustomEventCases() throws {
        for c in try Self.cases("events") {
            let name = c["name"] as? String ?? "?"
            let event = try XCTUnwrap(c["event"] as? [String: Any], name)
            if c["valid"] as? Bool == true {
                XCTAssertNoThrow(try validateEvent(event), name)
            } else {
                XCTAssertThrowsError(try validateEvent(event), name)
            }
        }
    }

    // MARK: Payloads

    func testPayloadCases() throws {
        // Only the APNs payload applies to this SDK; the Android and Web cases are for the other SDKs.
        for c in try Self.cases("payloads") {
            let name = c["name"] as? String ?? "?"
            let userInfo = try XCTUnwrap(c["ios"] as? [String: Any], name)
            let expect = try XCTUnwrap(c["expect"] as? [String: Any], name)
            let parsed = PusheeNotification(userInfo: userInfo)

            XCTAssertEqual(parsed.id, expect["notification_id"] as? String, name)
            XCTAssertEqual(parsed.title, expect["title"] as? String, name)
            XCTAssertEqual(parsed.body, expect["body"] as? String, name)
            XCTAssertEqual(parsed.imageURL?.absoluteString, expect["image"] as? String, name)
            let actions = (expect["actions"] as? [[String: String]] ?? []).map { PusheeAction(id: $0["id"] ?? "", title: $0["title"] ?? "") }
            XCTAssertEqual(parsed.actions, actions, name)
            XCTAssertEqual(parsed.launchURL?.absoluteString, expect["launch_url"] as? String, name)
            XCTAssertEqual(parsed.isSilent, expect["silent"] as? Bool, name)
            for (key, value) in expect["data"] as? [String: String] ?? [:] {
                XCTAssertEqual(parsed.data[key], value, "\(name): data.\(key)")
            }
        }
    }

    // MARK: Launch URLs

    func testLaunchURLCases() throws {
        for c in try Self.cases("launch_urls") {
            let url = try XCTUnwrap(c["url"] as? String)
            let safe = try XCTUnwrap(c["safe"] as? Bool)
            XCTAssertEqual(PusheeLaunchURL.safeURL(url) != nil, safe, url)
        }
    }
}
