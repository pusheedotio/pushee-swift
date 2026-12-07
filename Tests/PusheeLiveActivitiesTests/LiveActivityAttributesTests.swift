import XCTest
import PusheeLiveActivities

final class PusheeJSONValueTests: XCTestCase {
    func testRoundTrip() throws {
        let value: PusheeJSONValue = [
            "string": "hello",
            "int": 42,
            "double": 1.5,
            "bool": true,
            "null": nil,
            "array": [1, "two", false, nil],
            "object": ["nested": ["deep": 3]],
        ]
        let data = try JSONEncoder().encode(value)
        let decoded = try JSONDecoder().decode(PusheeJSONValue.self, from: data)
        XCTAssertEqual(decoded, value)
    }

    func testDecodesEveryKind() throws {
        let json = #"{"s":"x","n":3,"f":2.25,"t":true,"f2":false,"z":null,"a":[1,[2]],"o":{"k":"v"}}"#
        let value = try JSONDecoder().decode(PusheeJSONValue.self, from: Data(json.utf8))
        XCTAssertEqual(value["s"], .string("x"))
        XCTAssertEqual(value["n"], .number(3))
        XCTAssertEqual(value["n"]?.intValue, 3)
        XCTAssertEqual(value["f"]?.doubleValue, 2.25)
        XCTAssertNil(value["f"]?.intValue)
        XCTAssertEqual(value["t"], .bool(true))
        XCTAssertEqual(value["f2"]?.boolValue, false)
        XCTAssertEqual(value["z"], .null)
        XCTAssertTrue(value["z"]?.isNull ?? false)
        XCTAssertEqual(value["a"]?[1]?[0], .number(2))
        XCTAssertNil(value["a"]?[5])
        XCTAssertEqual(value["o"]?["k"]?.stringValue, "v")
        XCTAssertNil(value["missing"])
    }

    func testBooleansAndNumbersStayDistinct() throws {
        let decoded = try JSONDecoder().decode([PusheeJSONValue].self, from: Data("[true,1,0,false]".utf8))
        XCTAssertEqual(decoded, [.bool(true), .number(1), .number(0), .bool(false)])
        XCTAssertEqual(String(decoding: try JSONEncoder().encode(decoded), as: UTF8.self), "[true,1,0,false]")
    }

    func testHashable() {
        let set: Set<PusheeJSONValue> = ["a", "a", 1, true]
        XCTAssertEqual(set.count, 3)
    }
}

final class PusheeLiveActivityAttributesTests: XCTestCase {
    struct CustomAttributes: Codable, PusheeActivityAttributes {
        var orderId: String
        var pushee: PusheeLiveActivityAttributeData?
    }

    func testAttributeDataDecodesTheServerField() throws {
        let json = #"{"pushee":{"activity_id":"x"}}"#
        let attributes = try JSONDecoder().decode(PusheeLiveActivityAttributes.self, from: Data(json.utf8))
        XCTAssertEqual(attributes.pushee, PusheeLiveActivityAttributeData(activityId: "x"))
        XCTAssertEqual(attributes.data, [:], "missing data decodes as empty")
    }

    func testAttributeDataEncodesSnakeCase() throws {
        let data = try JSONEncoder().encode(PusheeLiveActivityAttributeData(activityId: "order-1042"))
        XCTAssertEqual(String(decoding: data, as: UTF8.self), #"{"activity_id":"order-1042"}"#)
    }

    func testDefaultAttributesWithData() throws {
        let json = #"{"data":{"title":"Order 1042","items":3},"pushee":{"activity_id":"order-1042"}}"#
        let attributes = try JSONDecoder().decode(PusheeLiveActivityAttributes.self, from: Data(json.utf8))
        XCTAssertEqual(attributes.data["title"], "Order 1042")
        XCTAssertEqual(attributes.data["items"]?.intValue, 3)
        XCTAssertEqual(attributes.pushee?.activityId, "order-1042")

        let roundTrip = try JSONDecoder().decode(PusheeLiveActivityAttributes.self, from: JSONEncoder().encode(attributes))
        XCTAssertEqual(roundTrip, attributes)
    }

    func testAppStartedActivityHasNoPusheeField() throws {
        let attributes = try JSONDecoder().decode(PusheeLiveActivityAttributes.self, from: Data(#"{"data":{}}"#.utf8))
        XCTAssertNil(attributes.pushee)
    }

    func testContentState() throws {
        let state = try JSONDecoder().decode(PusheeLiveActivityAttributes.ContentState.self, from: Data(#"{"data":{"eta":"12:30","progress":0.5}}"#.utf8))
        XCTAssertEqual(state.data["eta"], "12:30")
        XCTAssertEqual(state.data["progress"]?.doubleValue, 0.5)
        let empty = try JSONDecoder().decode(PusheeLiveActivityAttributes.ContentState.self, from: Data("{}".utf8))
        XCTAssertEqual(empty.data, [:])
    }

    func testCustomAttributesTypeReadsThePusheeField() throws {
        let json = #"{"orderId":"1042","pushee":{"activity_id":"order-1042"}}"#
        let attributes = try JSONDecoder().decode(CustomAttributes.self, from: Data(json.utf8))
        let generic: PusheeActivityAttributes = attributes
        XCTAssertEqual(generic.pushee?.activityId, "order-1042")
        XCTAssertNil(try JSONDecoder().decode(CustomAttributes.self, from: Data(#"{"orderId":"1"}"#.utf8)).pushee)
    }

    func testActivityTypeNameMatchesTheSwiftTypeName() {
        XCTAssertEqual(String(describing: PusheeLiveActivityAttributes.self), PusheeLiveActivityAttributes.activityType)
    }
}
