// Tests/ChatViewTests/ChatDateTests.swift
//
// Dates in the transcript: DateFormatter's on Apple platforms, and what is written where no host gives any.

import XCTest
@_spi(ChatViewHost) @testable import ChatView

final class ChatDateTests: XCTestCase {

    private func at(_ text: String) -> Date {
        ChatTimestamp.parse(text)!
    }

    func testPlainText() {
        let date = at("2026-07-10T15:04:59Z")
        XCTAssertEqual(ChatPlainDate.text(date, showsDate: true, showsTime: true), "2026-07-10 15:04 UTC")
        XCTAssertEqual(ChatPlainDate.text(date, showsDate: true, showsTime: false), "2026-07-10")
        XCTAssertEqual(ChatPlainDate.text(date, showsDate: false, showsTime: true), "15:04 UTC")
        XCTAssertEqual(ChatPlainDate.text(Date(timeIntervalSince1970: .nan), showsDate: true, showsTime: true), "")
    }

    func testRelativeDayFollowsTheOffset() {
        // 17:00 on July 10 in a zone 8 hours west of GMT, where GMT is already on July 11.
        let now = at("2026-07-11T01:00:00Z")
        let west: (Date) -> Int = { _ in -8 * 3600 }
        XCTAssertEqual(ChatPlainDate.relativeDay(at("2026-07-10T08:00:00Z"), now: now, secondsFromGMT: west), "Today")
        XCTAssertEqual(ChatPlainDate.relativeDay(at("2026-07-10T07:59:59Z"), now: now, secondsFromGMT: west), "Yesterday")
        XCTAssertNil(ChatPlainDate.relativeDay(at("2026-07-09T07:59:59Z"), now: now, secondsFromGMT: west))
        XCTAssertNil(ChatPlainDate.relativeDay(at("2026-07-11T08:00:00Z"), now: now, secondsFromGMT: west), "tomorrow")
        XCTAssertEqual(ChatPlainDate.relativeDay(at("2026-07-10T23:59:59Z"), now: now, secondsFromGMT: { _ in 0 }), "Yesterday")
    }

    func testSameDayFollowsTheOffset() {
        let evening = at("2026-07-10T23:00:00Z"), night = at("2026-07-11T01:00:00Z")
        XCTAssertFalse(ChatPlainDate.isSameDay(evening, night, secondsFromGMT: { _ in 0 }))
        XCTAssertTrue(ChatPlainDate.isSameDay(evening, night, secondsFromGMT: { _ in -8 * 3600 }))
    }

    #if canImport(Darwin)
    func testRelativeDayMatchesCalendarAcrossClockChanges() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "Europe/Warsaw"))
        let zone = calendar.timeZone
        // Every half hour for two days before each "now", around the 23-hour and the 25-hour day.
        for start in ["2026-03-28T21:30:00Z", "2026-10-24T20:30:00Z"].map(at) {
            for nowStep in 0..<120 {
                let now = start.addingTimeInterval(Double(nowStep) * 1800)
                let yesterday = try XCTUnwrap(calendar.date(byAdding: .day, value: -1, to: calendar.startOfDay(for: now)))
                for step in 0..<110 {
                    let date = now.addingTimeInterval(-Double(step) * 1800)
                    let expected = calendar.isDate(date, inSameDayAs: now) ? "Today"
                        : calendar.isDate(date, inSameDayAs: yesterday) ? "Yesterday" : nil
                    XCTAssertEqual(ChatPlainDate.relativeDay(date, now: now, secondsFromGMT: { zone.secondsFromGMT(for: $0) }),
                                   expected, "\(date) as of \(now)")
                    XCTAssertEqual(ChatPlainDate.isSameDay(date, now, secondsFromGMT: { zone.secondsFromGMT(for: $0) }),
                                   calendar.isDate(date, inSameDayAs: now), "\(date) and \(now)")
                }
            }
        }
    }

    func testDaySeparatorsFollowTheUsersCalendar() {
        let noon = Calendar.current.startOfDay(for: at("2026-07-10T12:00:00Z")).addingTimeInterval(12 * 3600)
        let hours: [Double] = [0, 11, 13, 36, 37]
        let inputs = hours.map {
            ChatTranscriptLayout.Input(senderKey: "a", groupable: true, timestamp: noon.addingTimeInterval($0 * 3600))
        }
        XCTAssertEqual(ChatTranscriptLayout.layout(inputs).map(\.startsNewDay), [false, false, true, true, false])
    }

    func testDatesAreDateFormatters() {
        let formatter = DateFormatter()
        for date in ["2026-07-10T15:04:59Z", "1999-12-31T23:59:59Z", "2024-02-29T06:00:00Z"].map(at) {
            formatter.dateStyle = .medium
            formatter.timeStyle = .short
            XCTAssertEqual(ChatDateFormat.dateAndTime(date), formatter.string(from: date))
            formatter.timeStyle = .none
            XCTAssertEqual(ChatDateFormat.daySeparator(date), formatter.string(from: date))
            formatter.dateStyle = .none
            formatter.timeStyle = .short
            XCTAssertEqual(ChatDateFormat.shortTime(date), formatter.string(from: date))
        }
        XCTAssertEqual(ChatDateFormat.daySeparator(Date()), "Today")
    }
    #endif
}
