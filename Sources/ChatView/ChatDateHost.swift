// Sources/ChatView/ChatDateHost.swift
//
// Dates outside Apple platforms. FoundationEssentials has no localized dates, and no time zone but GMT whatever
// the system's zone is, so the host gives both. On Apple platforms ChatDateFormat uses DateFormatter instead.

#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif

#if !canImport(Darwin)
/// How the host writes dates. Set `ChatDateHost.current` once, before the first chat is shown. ChatView's own
/// views ask on the main actor, but ChatSearch asks on the thread it is called from.
public struct ChatDateHost: Sendable {
    /// The date as the user's language writes it, in the user's time zone: a medium date ("Jul 10, 2026"), a short
    /// time ("3:00 PM"), or both.
    public var text: @Sendable (_ date: Date, _ showsDate: Bool, _ showsTime: Bool) -> String
    /// The user's offset from GMT at that date, in seconds east, daylight saving included. It decides where
    /// a day begins and what is "Today" and "Yesterday", so it must be for the zone `text` writes in.
    public var secondsFromGMT: @Sendable (_ date: Date) -> Int

    public init(text: @escaping @Sendable (_ date: Date, _ showsDate: Bool, _ showsTime: Bool) -> String,
                secondsFromGMT: @escaping @Sendable (_ date: Date) -> Int) {
        self.text = text
        self.secondsFromGMT = secondsFromGMT
    }

    /// nil until the host sets it: dates are then written as "2026-07-10 15:00 UTC".
    public static var current: ChatDateHost? {
        get {
            lock.withLock { stored }
        }
        set {
            lock.withLock { stored = newValue }
        }
    }

    private static let lock = ChatLock()
    nonisolated(unsafe) private static var stored: ChatDateHost?   // guarded by `lock`
}
#endif

/// What needs no host. Built on every platform, so the tests can run it.
enum ChatPlainDate {
    /// "2026-07-10 15:00 UTC", or one half of it. A time names its zone, since it may not be the user's.
    static func text(_ date: Date, showsDate: Bool, showsTime: Bool) -> String {
        let halves = ChatTimestamp.format(date).split(separator: "T")   // "2026-07-10", "15:00:00Z"
        guard halves.count == 2 else {
            return ""
        }
        var parts: [String] = []
        if showsDate {
            parts.append(String(halves[0]))
        }
        if showsTime {
            parts.append(halves[1].prefix(5) + " UTC")
        }
        return parts.joined(separator: " ")
    }

    /// "Today" or "Yesterday" as of `now`, each date in its own offset from GMT; nil for any other day.
    static func relativeDay(_ date: Date, now: Date, secondsFromGMT: (Date) -> Int) -> String? {
        switch day(now, secondsFromGMT) - day(date, secondsFromGMT) {
        case 0:  return "Today"
        case 1:  return "Yesterday"
        default: return nil
        }
    }

    static func isSameDay(_ first: Date, _ second: Date, secondsFromGMT: (Date) -> Int) -> Bool {
        day(first, secondsFromGMT) == day(second, secondsFromGMT)
    }

    /// Days since 1970-01-01 on the user's clock.
    private static func day(_ date: Date, _ secondsFromGMT: (Date) -> Int) -> Double {
        ((date.timeIntervalSince1970 + Double(secondsFromGMT(date))) / 86_400).rounded(.down)
    }
}
