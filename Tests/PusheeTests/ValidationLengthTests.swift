import XCTest
@testable import PusheeCore

/// The server counts characters as Unicode code points (`mb_strlen`, Laravel `max`), so the local checks
/// must too: counting grapheme clusters let a value with combining marks pass here and fail with a 422.
final class ValidationLengthTests: XCTestCase {
    // "e" + COMBINING ACUTE ACCENT: one grapheme cluster, two code points.
    private let combined = "e\u{301}"

    func testTagValueLengthCountsCodePoints() {
        let atLimit = String(repeating: combined, count: 128) // 256 code points
        XCTAssertNoThrow(try PusheeValidation.validateTagValue(.string(atLimit)))
        let overLimit = String(repeating: combined, count: 129) // 129 graphemes, 258 code points
        XCTAssertThrowsError(try PusheeValidation.validateTagValue(.string(overLimit)))
    }

    func testExternalIdLengthCountsCodePoints() {
        XCTAssertNoThrow(try PusheeValidation.validateExternalId(String(repeating: "a", count: 255)))
        let overLimit = String(repeating: combined, count: 128) // 128 graphemes, 256 code points
        XCTAssertThrowsError(try PusheeValidation.validateExternalId(overLimit))
    }
}
