// Tests/ChatViewTests/ChatStringsTests.swift
//
// The core's own string operations against the Foundation calls they replaced. Compared scalar by scalar: `==`
// on String takes "e" + U+0301 and U+00E9 as equal.

import XCTest
@_spi(ChatViewHost) @testable import ChatView

final class ChatStringsTests: XCTestCase {

    private func scalars(_ text: String) -> [UInt32] {
        text.unicodeScalars.map(\.value)
    }

    func testTrimming() {
        XCTAssertEqual(" \t\r\n hello world \u{2028}\u{85}".trimmingWhitespaceAndNewlines(), "hello world")
        XCTAssertEqual("\u{200B}hello\u{200B}".trimmingWhitespaceAndNewlines(), "hello")
        XCTAssertEqual("".trimmingWhitespaceAndNewlines(), "")
        XCTAssertEqual(" \r\n ".trimmingWhitespaceAndNewlines(), "")
    }

    func testReplacingAScalar() {
        XCTAssertEqual("a\nb\r\nc".replacingScalar("\n", with: " "), "a b\r c")
        XCTAssertEqual("a/b//".replacingScalar("/", with: "-"), "a-b--")
        XCTAssertEqual(scalars("a\n\u{301}b".replacingScalar("\n", with: " ")), scalars("a\n\u{301}b"))
    }

    func testCallDuration() {
        XCTAssertEqual(CallEventText.durationText(0), "0:00")
        XCTAssertEqual(CallEventText.durationText(65), "1:05")
        XCTAssertEqual(CallEventText.durationText(3600), "60:00")
    }

    func testCallCaptions() {
        let completed = CallEvent(id: "c", kind: .completed, durationSeconds: 75, isVideo: true)
        XCTAssertEqual(CallEventText.caption(completed), "Video Call \u{00B7} 1:15")
        XCTAssertEqual(CallEventText.caption(CallEvent(id: "c", kind: .completed)), "Call")
        XCTAssertEqual(CallEventText.caption(CallEvent(id: "c", kind: .declined, isVideo: true)), "Declined video call")
    }

    #if canImport(Darwin)
    func testStringsMatchFoundation() {
        // Every scalar of the Basic Multilingual Plane, and the emoji and tags past it, beside what is searched for.
        let values = Array(UInt32(0)...0xFFFF) + Array(UInt32(0x1F000)...0x1FFFF) + Array(UInt32(0xE0000)...0xE01FF)
        for scalar in values.compactMap(Unicode.Scalar.init) {
            let text = " \(scalar)a\n\(scalar)/\(scalar)\n\u{301}\r\n\(scalar) "
            let name = "U+" + String(scalar.value, radix: 16)
            XCTAssertEqual(scalars(text.trimmingWhitespaceAndNewlines()),
                           scalars(text.trimmingCharacters(in: .whitespacesAndNewlines)), name)
            XCTAssertEqual(scalars(text.replacingScalar("\n", with: " ")),
                           scalars(text.replacingOccurrences(of: "\n", with: " ")), name)
            XCTAssertEqual(scalars(text.replacingScalar("/", with: "-")),
                           scalars(text.replacingOccurrences(of: "/", with: "-")), name)
        }
    }

    func testCallDurationMatchesTheFormatString() {
        for seconds in [0, 5, 59, 60, 61, 600, 86_400, -1, -5, -65, 60 << 31, .max, .min] {
            XCTAssertEqual(CallEventText.durationText(seconds), String(format: "%d:%02d", seconds / 60, seconds % 60))
        }
    }
    #endif
}
