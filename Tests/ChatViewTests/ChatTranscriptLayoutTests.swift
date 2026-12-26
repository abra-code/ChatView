// Tests/ChatViewTests/ChatTranscriptLayoutTests.swift
//
// Tests for the pure transcript-layout helpers: RFC 3339 parsing, run grouping (same sender
// within a 60 s window, broken by sender change / time gap / a non-groupable event), and
// day-separator placement between calendar days. Deterministic (a fixed UTC calendar).

import XCTest
@_spi(ChatViewHost) @testable import ChatView

final class ChatTimestampTests: XCTestCase {

    func testParsesRFC3339WithAndWithoutFractionalSeconds() {
        XCTAssertNotNil(ChatTimestamp.parse("2026-07-10T12:00:00Z"))
        XCTAssertNotNil(ChatTimestamp.parse("2026-07-10T12:00:00.500Z"))
        XCTAssertNotNil(ChatTimestamp.parse("2026-07-10T12:00:00+02:00"))
    }

    func testRejectsEmptyAndGarbage() {
        XCTAssertNil(ChatTimestamp.parse(nil))
        XCTAssertNil(ChatTimestamp.parse(""))
        XCTAssertNil(ChatTimestamp.parse("not a date"))
    }

    func testParsesToTheRightMoment() {
        let moment = 1_783_695_600.0   // 2026-07-10T15:00:00Z
        XCTAssertEqual(ChatTimestamp.parse("2026-07-10T15:00:00Z")?.timeIntervalSince1970, moment)
        XCTAssertEqual(ChatTimestamp.parse("2026-07-10T17:00:00+02:00")?.timeIntervalSince1970, moment)
        XCTAssertEqual(ChatTimestamp.parse("2026-07-10T09:30:00-0530")?.timeIntervalSince1970, moment)
        XCTAssertEqual(ChatTimestamp.parse("2026-07-10T17:00:00+02")?.timeIntervalSince1970, moment)
        XCTAssertEqual(ChatTimestamp.parse("2026-07-10T15:00:00.5Z")?.timeIntervalSince1970, moment + 0.5)
        XCTAssertEqual(ChatTimestamp.parse("2024-02-29T00:00:00Z")?.timeIntervalSince1970, 1_709_164_800)
    }

    func testFormatsInUTCToTheSecond() {
        XCTAssertEqual(ChatTimestamp.format(Date(timeIntervalSince1970: 1_783_695_600)), "2026-07-10T15:00:00Z")
        XCTAssertEqual(ChatTimestamp.format(Date(timeIntervalSince1970: 1_783_695_600.999)), "2026-07-10T15:00:00Z")
        XCTAssertEqual(ChatTimestamp.format(Date(timeIntervalSince1970: 951_782_399)), "2000-02-28T23:59:59Z")
        XCTAssertEqual(ChatTimestamp.format(Date(timeIntervalSince1970: 951_782_400)), "2000-02-29T00:00:00Z")
        XCTAssertEqual(ChatTimestamp.format(Date(timeIntervalSince1970: .nan)), "")
        XCTAssertEqual(ChatTimestamp.format(Date(timeIntervalSince1970: .infinity)), "")
    }

    func testRefusesWhatIsNotWellFormed() {
        for text in Self.notWellFormed {
            XCTAssertNil(ChatTimestamp.parseWellFormed(text), text)
        }
    }

    private static let wellFormed = [
        "2026-07-10T15:00:00Z", "2026-07-10T15:00:00z", "2026-07-10T15:00:00+02:00", "2026-07-10T15:00:00-0530",
        "2026-07-10T15:00:00+02", "2026-07-10T15:00:00-00:00", "2026-07-10T15:00:00+14:00", "2026-07-10T15:00:00-23:59",
        "2026-07-10T15:00:00.5Z", "2026-07-10T15:00:00.123Z", "2026-07-10T15:00:00.12+02:00",
        "2026-07-10T15:00:00.1234567Z", "2026-07-10T15:00:00.999999999Z", "2026-07-10T15:00:00.0009Z",
        // Leap days, and days the month does not have.
        "2024-02-29T12:00:00Z", "2000-02-29T00:00:00Z", "1900-02-29T00:00:00Z", "2026-02-29T00:00:00Z",
        "2026-02-31T00:00:00Z", "2026-04-31T00:00:00Z",
        // The hour 24, and the ends of a year.
        "2026-07-10T24:00:00Z", "2026-07-10T24:59:59Z", "2026-12-31T23:59:59Z", "2026-01-01T00:00:00+01:00",
        // Years at the edges, and the change of calendar in 1582.
        "0000-01-01T00:00:00Z", "0000-02-29T00:00:00Z", "0001-01-01T00:00:00Z", "0999-12-31T00:00:00Z",
        "1500-02-29T00:00:00Z", "1582-10-04T23:59:59Z", "1582-10-05T00:00:00Z", "1582-10-14T00:00:00Z",
        "1582-10-15T00:00:00Z", "1969-12-31T23:59:59.5Z", "9999-12-31T23:59:59Z",
    ]

    private static let notWellFormed = [
        "garbage", "2026-07-10", "2026-07-10T15:00Z", "2026-07-10T15:00:00", "2026-07-10T15:00:00.5",
        "2026-07-10 15:00:00Z", "2026-07-10t15:00:00Z", "20260710T150000Z", "2026-W28-5T15:00:00Z",
        "2026-13-10T15:00:00Z", "2026-00-10T15:00:00Z", "2026-07-00T15:00:00Z", "2026-07-32T15:00:00Z",
        "2026-07-10T25:00:00Z", "2026-07-10T15:60:00Z", "2026-07-10T15:00:60Z", "2026-07-10T15:00:00.Z",
        "2026-07-10T15:00:00,5Z", "2026-07-10T15:00:00.0000000001Z", "+2026-07-10T15:00:00Z",
        // ISO8601DateFormatter takes these.
        "2026-7-1T9:05:00Z", " 2026-07-10T15:00:00Z", "2026-07-10T15:00:00Z ", "2026-07-10T15:00:00 Z",
        "2026-07-10T15:00:00GMT", "2026-07-10T15:00:00+2:00", "2026-07-10T15:00:00+24:00",
        "2026-07-10T15:00:00+02:60", "2026-07-10T15:00:00+02:00:30", "12026-07-10T15:00:00Z",
    ]

    // MARK: - Compared with ISO8601DateFormatter, which this parser and formatter replaced

    #if canImport(Darwin)
    private func formatterDate(_ text: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: text) {
            return date
        }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: text)
    }

    func testWellFormedTimestampsGiveTheFormattersDate() {
        for text in Self.wellFormed {
            let date = ChatTimestamp.parseWellFormed(text)
            XCTAssertNotNil(date, text)
            XCTAssertEqual(date, formatterDate(text), text)
        }
    }

    func testOtherTextIsTakenOrRefusedAsTheFormatterDoes() {
        for text in Self.notWellFormed {
            XCTAssertEqual(ChatTimestamp.parse(text), formatterDate(text), text)
        }
    }

    func testFormatWritesWhatTheFormatterWrites() {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        var moments: [TimeInterval] = [0, -0.5, -0.0001, 0.9994, 0.9995, 0.9999999, 1_783_695_600.999, 1_783_695_600.9996,
                                       -3_174_235_163.0005, -62_135_769_600, -62_135_769_601, -62_198_928_001,
                                       -12_219_292_800, -12_219_292_800.5, -12_219_292_801, 253_402_300_799.5,
                                       253_402_300_799.9999, 1e12, -1e12]
        // Every day of four years around a leap year, and one day in each year from 1 to 3000.
        moments += (0..<1461).map { 946_684_800 + Double($0) * 86_400 + 86_399 }
        moments += (0..<3000).map { -62_135_596_800 + Double($0) * 31_556_952 }
        for moment in moments {
            let date = Date(timeIntervalSince1970: moment)
            XCTAssertEqual(ChatTimestamp.format(date), formatter.string(from: date), "\(moment)")
        }
    }
    #endif
}

final class ChatTranscriptLayoutTests: XCTestCase {

    private var utc: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "UTC")!
        return c
    }

    private func at(_ iso: String) -> Date {
        ChatTimestamp.parse(iso)!
    }

    private func input(_ sender: String, _ iso: String?, groupable: Bool = true) -> ChatTranscriptLayout.Input {
        ChatTranscriptLayout.Input(senderKey: sender, groupable: groupable, timestamp: iso.map(at))
    }

    func testConsecutiveSameSenderWithinWindowIsOneRun() {
        let infos = ChatTranscriptLayout.layout([
            input("a", "2026-07-10T12:00:00Z"),
            input("a", "2026-07-10T12:00:30Z"),
            input("a", "2026-07-10T12:00:45Z"),
        ], calendar: utc)
        XCTAssertEqual(infos.map(\.isFirstInRun), [true, false, false])
        XCTAssertEqual(infos.map(\.isLastInRun), [false, false, true])
    }

    func testTimeGapBeyondWindowBreaksTheRun() {
        let infos = ChatTranscriptLayout.layout([
            input("a", "2026-07-10T12:00:00Z"),
            input("a", "2026-07-10T12:02:00Z"),   // 120s > 60s window
        ], calendar: utc)
        XCTAssertEqual(infos.map(\.isFirstInRun), [true, true])
        XCTAssertEqual(infos.map(\.isLastInRun), [true, true])
    }

    func testDifferentSenderBreaksTheRun() {
        let infos = ChatTranscriptLayout.layout([
            input("a", "2026-07-10T12:00:00Z"),
            input("b", "2026-07-10T12:00:05Z"),
            input("a", "2026-07-10T12:00:10Z"),
        ], calendar: utc)
        XCTAssertEqual(infos.map(\.isFirstInRun), [true, true, true])
        XCTAssertEqual(infos.map(\.isLastInRun), [true, true, true])
    }

    func testNonGroupableEventBreaksRunsOnBothSides() {
        let infos = ChatTranscriptLayout.layout([
            input("a", "2026-07-10T12:00:00Z"),
            input("sys", "2026-07-10T12:00:05Z", groupable: false),   // a member/call/system event
            input("a", "2026-07-10T12:00:10Z"),
        ], calendar: utc)
        // The event is its own run; the two messages do not merge across it.
        XCTAssertEqual(infos.map(\.isFirstInRun), [true, true, true])
        XCTAssertEqual(infos.map(\.isLastInRun), [true, true, true])
    }

    func testMissingTimestampsFallBackToSenderGrouping() {
        let infos = ChatTranscriptLayout.layout([
            input("a", nil),
            input("a", nil),
            input("b", nil),
        ], calendar: utc)
        XCTAssertEqual(infos.map(\.isFirstInRun), [true, false, true])
        XCTAssertEqual(infos.map(\.isLastInRun), [false, true, true])
    }

    func testDaySeparatorMarkedOnlyWhenTheCalendarDayAdvances() {
        let infos = ChatTranscriptLayout.layout([
            input("a", "2026-07-10T23:59:00Z"),
            input("a", "2026-07-11T00:01:00Z"),   // next day -> separator before this one
            input("b", "2026-07-11T09:00:00Z"),   // same day -> no separator
        ], calendar: utc)
        XCTAssertEqual(infos.map(\.startsNewDay), [false, true, false],
                       "a day separator falls between items only when the calendar day changes; never before the first")
    }

    func testItemsWithoutTimestampsGetNoDaySeparators() {
        let infos = ChatTranscriptLayout.layout([
            input("a", nil),
            input("a", nil),
        ], calendar: utc)
        XCTAssertEqual(infos.map(\.startsNewDay), [false, false])
    }

    func testEmptyAndSingleItem() {
        XCTAssertTrue(ChatTranscriptLayout.layout([], calendar: utc).isEmpty)
        let one = ChatTranscriptLayout.layout([input("a", "2026-07-10T12:00:00Z")], calendar: utc)
        XCTAssertEqual(one, [ChatTranscriptLayout.Info(isFirstInRun: true, isLastInRun: true, startsNewDay: false)])
    }
}
