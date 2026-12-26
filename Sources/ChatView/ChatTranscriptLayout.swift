// Sources/ChatView/ChatTranscriptLayout.swift
//
// Pure, unit-testable layout helpers for the dual-alignment (person-to-person / group)
// transcript: run grouping, day-separator placement, and RFC 3339 timestamp parsing. No
// SwiftUI - the view consumes these results to place bubbles, sender labels, avatars,
// timestamp captions, and day headers. Kept pure and extracted because run-grouping and
// day-separator logic breeds off-by-ones, so it is tested directly.

#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif

/// RFC 3339 timestamps, shared by the store, the view and the scripted transport. The wire form is a String
/// (cross-platform stability); this parses it to a Date for display grouping / formatting, and writes it.
///
/// Written out rather than left to Foundation: ISO8601DateFormatter needs full Foundation, and
/// Date.ISO8601FormatStyle disagrees with it (it takes a minute of 60, for one). For every timestamp
/// `parseWellFormed` accepts, and for `format` within 140,000 years of 1970, the result is exactly
/// ISO8601DateFormatter's. Beyond 2^52 milliseconds (about 142,700 years) a second can differ.
enum ChatTimestamp {
    /// Parses an RFC 3339 / ISO 8601 timestamp (with or without fractional seconds). Returns nil for
    /// a nil / empty / unparseable value.
    static func parse(_ string: String?) -> Date? {
        guard let string, !string.isEmpty else {
            return nil
        }
        if let date = parseWellFormed(string) {
            return date
        }
        #if canImport(Darwin)
        return parseLeniently(string)
        #else
        return nil
        #endif
    }

    /// The wire form of a moment: RFC 3339 in UTC to the second ("2026-08-21T06:55:12Z") - the
    /// form `parse` reads back, and the form a host's own stamps take, so a line the store stamps
    /// and a line the host stamps are told apart by nothing.
    static func format(_ date: Date) -> String {
        let exact = date.timeIntervalSince1970 * 1000
        // Not a number, or millions of years away: nothing to write, and Int64 below must not overflow.
        guard abs(exact) < 1.8e17 else {
            return ""
        }
        // To the nearest millisecond first (a half goes up), then down to the second.
        let whole = exact.rounded(.down)
        let milliseconds = Int64(whole) + (exact - whole >= 0.5 ? 1 : 0)
        let seconds = floorDiv(milliseconds, 1000)
        let secondOfDay = floorMod(seconds, 86_400)
        let (year, month, day) = civilDate(daysSince1970: (seconds - secondOfDay) / 86_400)
        // Years before 1 count back from 1 BC, shown without the era.
        return padded(year > 0 ? year : 1 - year, 4) + "-" + padded(month, 2) + "-" + padded(day, 2)
            + "T" + padded(secondOfDay / 3600, 2) + ":" + padded(secondOfDay / 60 % 60, 2)
            + ":" + padded(secondOfDay % 60, 2) + "Z"
    }

    /// Parses `YYYY-MM-DDThh:mm:ss`, then an optional fraction of 1 to 9 digits (cut to milliseconds), then
    /// `Z`, `+hh:mm`, `+hhmm` or `+hh`. nil for anything else. As with ISO8601DateFormatter, a day up to 31
    /// that the month does not have runs into the next month, and the hour can be 24.
    static func parseWellFormed(_ string: String) -> Date? {
        var reader = DigitReader(string.utf8)
        guard let year = reader.number(digits: 4), reader.take("-"),
              let month = reader.number(digits: 2), (1...12).contains(month), reader.take("-"),
              let day = reader.number(digits: 2), (1...31).contains(day), reader.take("T"),
              let hour = reader.number(digits: 2), hour <= 24, reader.take(":"),
              let minute = reader.number(digits: 2), minute < 60, reader.take(":"),
              let second = reader.number(digits: 2), second < 60 else {
            return nil
        }
        var milliseconds: Int64 = 0
        if reader.take(".") {
            guard let fraction = reader.milliseconds(maximumDigits: 9) else {
                return nil
            }
            milliseconds = fraction
        }
        guard let offset = reader.zoneOffset(), reader.isAtEnd else {
            return nil
        }
        let seconds = daysSince1970(year: year, month: month, day: day) * 86_400
            + hour * 3600 + minute * 60 + second - offset
        // In this order, so a fraction rounds to the very same Double as the formatter's.
        let sinceReferenceDate = Double(seconds * 1000 + milliseconds) / 1000 - Date.timeIntervalBetween1970AndReferenceDate
        return Date(timeIntervalSinceReferenceDate: sinceReferenceDate)
    }

    #if canImport(Darwin)
    // What `parseWellFormed` refuses still goes to ISO8601DateFormatter on Apple platforms, which also takes
    // text such as "2026-7-1T9:05:00Z", so a transcript that showed a time keeps showing it.
    private static func parseLeniently(_ string: String) -> Date? {
        isoFractional.date(from: string) ?? isoPlain.date(from: string)
    }

    // ISO8601DateFormatter is not Sendable, but once configured its date(from:) parsing is
    // thread-safe (read-only use), so a shared instance is safe to reuse across contexts.
    nonisolated(unsafe) private static let isoFractional: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    nonisolated(unsafe) private static let isoPlain: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter
    }()
    #endif

    // MARK: Calendar arithmetic

    // The Gregorian calendar began on 1582-10-15; dates before it are Julian, as in ISO8601DateFormatter.
    private static let gregorianStart: Int64 = -141_427   // in days since 1970-01-01

    // Both directions count years from March, so a leap day is the last day of its year. The constants are
    // the days from the start of that count (March 1 of year 0) to 1970-01-01, in each calendar.
    private static let gregorianEpoch: Int64 = 719_468
    private static let julianEpoch: Int64 = 719_470

    private static func daysSince1970(year: Int64, month: Int64, day: Int64) -> Int64 {
        let marchYear = month > 2 ? year : year - 1
        let marchMonth = month > 2 ? month - 3 : month + 9
        let julianDays = 365 * marchYear + floorDiv(marchYear, 4) + (153 * marchMonth + 2) / 5 + day - 1
        let gregorian = julianDays - floorDiv(marchYear, 100) + floorDiv(marchYear, 400) - gregorianEpoch
        return gregorian >= gregorianStart ? gregorian : julianDays - julianEpoch
    }

    private static func civilDate(daysSince1970 days: Int64) -> (year: Int64, month: Int64, day: Int64) {
        var year: Int64
        let dayOfYear: Int64   // from March 1
        if days >= gregorianStart {
            let count = days + gregorianEpoch
            let era = floorDiv(count, 146_097)   // 400 years
            let dayOfEra = floorMod(count, 146_097)
            let yearOfEra = (dayOfEra - dayOfEra / 1460 + dayOfEra / 36_524 - dayOfEra / 146_096) / 365
            year = era * 400 + yearOfEra
            dayOfYear = dayOfEra - (365 * yearOfEra + yearOfEra / 4 - yearOfEra / 100)
        } else {
            let count = days + julianEpoch
            let era = floorDiv(count, 1461)   // 4 years
            let dayOfEra = floorMod(count, 1461)
            let yearOfEra = (dayOfEra - dayOfEra / 1460) / 365
            year = era * 4 + yearOfEra
            dayOfYear = dayOfEra - 365 * yearOfEra
        }
        let marchMonth = (5 * dayOfYear + 2) / 153
        let month = marchMonth < 10 ? marchMonth + 3 : marchMonth - 9
        if month <= 2 {
            year += 1
        }
        return (year, month, dayOfYear - (153 * marchMonth + 2) / 5 + 1)
    }

    private static func floorDiv(_ value: Int64, _ divisor: Int64) -> Int64 {
        (value - floorMod(value, divisor)) / divisor
    }

    private static func floorMod(_ value: Int64, _ divisor: Int64) -> Int64 {
        let remainder = value % divisor
        return remainder < 0 ? remainder + divisor : remainder
    }

    private static func padded(_ value: Int64, _ width: Int) -> String {
        let digits = String(value)
        return String(repeating: "0", count: max(0, width - digits.count)) + digits
    }

    /// Reads a timestamp's fields from left to right. ASCII digits only.
    private struct DigitReader {
        private var rest: Substring.UTF8View

        init(_ text: String.UTF8View) {
            rest = text[...]
        }

        var isAtEnd: Bool {
            rest.isEmpty
        }

        mutating func take(_ character: Unicode.Scalar) -> Bool {
            guard let first = rest.first, first == UInt8(ascii: character) else {
                return false
            }
            rest.removeFirst()
            return true
        }

        private mutating func digit() -> Int64? {
            guard let first = rest.first, (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(first) else {
                return nil
            }
            rest.removeFirst()
            return Int64(first - UInt8(ascii: "0"))
        }

        mutating func number(digits: Int) -> Int64? {
            var value: Int64 = 0
            for _ in 0..<digits {
                guard let next = digit() else {
                    return nil
                }
                value = value * 10 + next
            }
            return value
        }

        /// A fraction of a second, cut to milliseconds. nil when it has no digit or more than the maximum.
        mutating func milliseconds(maximumDigits: Int) -> Int64? {
            var value: Int64 = 0
            var count = 0
            while let next = digit() {
                count += 1
                if count <= 3 {
                    value = value * 10 + next
                }
            }
            guard (1...maximumDigits).contains(count) else {
                return nil
            }
            for _ in 0..<max(0, 3 - count) {
                value *= 10
            }
            return value
        }

        /// Seconds east of UTC. nil when there is no zone, or it is not one of the accepted forms.
        mutating func zoneOffset() -> Int64? {
            if take("Z") || take("z") {
                return 0
            }
            let sign: Int64
            if take("+") {
                sign = 1
            } else if take("-") {
                sign = -1
            } else {
                return nil
            }
            guard let hours = number(digits: 2), hours < 24 else {
                return nil
            }
            var minutes: Int64 = 0
            if !isAtEnd {
                _ = take(":")
                guard let value = number(digits: 2), value < 60 else {
                    return nil
                }
                minutes = value
            }
            return sign * (hours * 3600 + minutes * 60)
        }
    }
}

@_spi(ChatViewHost) public enum ChatTranscriptLayout {

    /// One transcript item reduced to just what layout needs.
    struct Input: Equatable {
        /// A stable per-author key. Two consecutive `groupable` items with the same key (within the
        /// time window) form a run. Non-groupable items are given any key; `groupable` gates grouping.
        let senderKey: String
        /// Whether this item participates in run grouping (messages and files do; member / call /
        /// system events are centered captions that break a run and never group).
        let groupable: Bool
        /// The item's timestamp, when it carries one.
        let timestamp: Date?

        init(senderKey: String, groupable: Bool, timestamp: Date?) {
            self.senderKey = senderKey
            self.groupable = groupable
            self.timestamp = timestamp
        }
    }

    /// Per-item placement derived from the sequence.
    public struct Info: Equatable {
        /// First item of its run (its sender label renders above it).
        public var isFirstInRun: Bool
        /// Last item of its run (its timestamp / delivery caption and avatar render at it).
        public var isLastInRun: Bool
        /// A day-separator caption renders immediately before this item (the calendar day advanced).
        public var startsNewDay: Bool
    }

    /// Default run window: consecutive same-sender items within this many seconds group.
    static let defaultRunWindow: TimeInterval = 60

    /// Computes run positions and day-separator flags for a transcript. `window` is the run
    /// grouping window. Day boundaries are the user's, or `calendar`'s in the tests.
    static func layout(_ inputs: [Input],
                       window: TimeInterval = defaultRunWindow,
                       calendar: Calendar? = nil) -> [Info] {
        let isSameDay = calendar.map { calendar in { calendar.isDate($0, inSameDayAs: $1) } } ?? ChatDateFormat.sameDayTest()
        var infos = inputs.map { _ in Info(isFirstInRun: true, isLastInRun: true, startsNewDay: false) }
        guard inputs.count > 1 else {
            return finishDaySeparators(inputs, &infos, isSameDay: isSameDay)
        }
        for index in 1..<inputs.count {
            let previous = inputs[index - 1]
            let current = inputs[index]
            let sameRun = previous.groupable && current.groupable
                && previous.senderKey == current.senderKey
                && withinWindow(previous.timestamp, current.timestamp, window)
            infos[index].isFirstInRun = !sameRun
            infos[index - 1].isLastInRun = !sameRun
        }
        return finishDaySeparators(inputs, &infos, isSameDay: isSameDay)
    }

    /// Marks each item whose timestamp falls on a later calendar day than the previous TIMESTAMPED
    /// item; the first timestamped item gets no leading separator (separators go BETWEEN items).
    private static func finishDaySeparators(_ inputs: [Input], _ infos: inout [Info],
                                            isSameDay: (Date, Date) -> Bool) -> [Info] {
        var lastTimestamp: Date?
        for index in inputs.indices {
            guard let timestamp = inputs[index].timestamp else {
                continue
            }
            if let last = lastTimestamp, !isSameDay(timestamp, last) {
                infos[index].startsNewDay = true
            }
            lastTimestamp = timestamp
        }
        return infos
    }

    /// Two items are within the run window when both timestamps are present and close enough. When a
    /// timestamp is missing (a transport that omits them), fall back to sender-only grouping.
    private static func withinWindow(_ a: Date?, _ b: Date?, _ window: TimeInterval) -> Bool {
        guard let a, let b else {
            return true
        }
        return abs(a.timeIntervalSince(b)) <= window
    }
}
