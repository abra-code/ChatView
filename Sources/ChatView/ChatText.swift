// Sources/ChatView/ChatText.swift
//
// The wording the transcript shows, as pure functions from the model to text: event captions, dates,
// a tool call's capped detail, and the slash-command matching. No view code and no Apple-only import:
// the views draw these strings, and ChatSearch searches the same ones, so a range it finds is a range
// into what is on screen.

#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif

// MARK: - Event captions

/// The wording of a session boundary, in one place.
///
/// Shared by the agentic transcript's SessionEventRow and the dual transcript's centered caption
/// for the reason every other *Text enum here exists: two views phrasing the same event
/// differently is a bug nobody notices until a screenshot puts them side by side.
///
/// BOTH DETAILS ARE OPTIONAL. Agents advertise a model through session configOptions and not all
/// of them do - mlx-agent advertises none - and a host need not stamp a time. So this composes
/// from what is present rather than filling a sentence template, which would otherwise read as
/// "Resumed with  " on the commonest case of all.
@_spi(ChatViewHost) public enum SessionEventText {
    /// A boundary caption in its two halves: WHAT happened, and WHEN.
    ///
    /// Split because the two answer different questions and one long line answering both wraps
    /// wherever the window happens to end - mid-model-name as often as not. Stacking them puts
    /// the break where the meaning already is.
    public struct Lines {
        /// The verb and its subject: "Resumed with gemma-4-31B", "Switched to Llama 3.1 8B".
        public let headline: String
        /// The formatted stamp, absent when the host did not send one or it would not parse.
        public let timestamp: String?

        /// The two halves as one line, for accessibility and for the single-line P2P caption.
        public var joined: String { [headline, timestamp].compactMap { $0 }.joined(separator: " ") }
    }

    /// The lines a row DRAWS for the event: with its digest when the digest has something to show
    /// (the disclosure the single transcript folds it behind), without otherwise. The one rule for
    /// both transcripts and for the find, so a search range is a range into the drawn headline.
    public static func displayedLines(_ event: SessionEvent) -> Lines {
        if let digest = event.digest, !digest.isEmpty {
            return lines(event, digest: digest)
        }
        return lines(event)
    }

    /// The boundary caption as one line. Composed from `lines` rather than built separately,
    /// so the stacked marker and the spoken one can never drift apart.
    public static func caption(_ event: SessionEvent, digest: SessionDigest? = nil) -> String {
        lines(event, digest: digest).joined
    }

    /// With a digest, the headline also has to carry the SIZE of what was replaced and WHO wrote
    /// the replacement - "64 messages summarized" is the fact a reader needs to judge whether to
    /// go looking, and the summarizing model is how they judge how much to trust it. A 3B
    /// on-device summary and a 32k local-model summary deserve different levels of suspicion.
    public static func lines(_ event: SessionEvent, digest: SessionDigest? = nil) -> Lines {
        var parts: [String] = [verb(event.kind)]
        if let digest {
            if let dropped = digest.droppedTurns {
                parts.append("- \(dropped) earlier \(dropped == 1 ? "message" : "messages") summarized")
            } else {
                parts.append("- earlier messages summarized")
            }
            if let by = digest.summarizer, !by.isEmpty {
                parts.append("by \(by)")
            }
        } else if let model = event.model, !model.isEmpty {
            parts.append(event.kind == .modelChanged ? "to \(model)" : "with \(model)")
        }
        return Lines(headline: parts.joined(separator: " "), timestamp: stamp(event))
    }

    /// An unparseable stamp is dropped rather than printed raw: a marker reading
    /// "Resumed with X not-a-date" is worse than one that simply does not say when.
    private static func stamp(_ event: SessionEvent) -> String? {
        guard let stamp = event.timestamp, let date = ChatTimestamp.parse(stamp) else { return nil }
        return ChatDateFormat.dateAndTime(date)
    }

    private static func verb(_ kind: SessionEvent.Kind) -> String {
        switch kind {
        case .started:      return "Started"
        case .resumed:      return "Resumed"
        case .modelChanged: return "Switched"
        }
    }
}

@_spi(ChatViewHost) public enum MemberEventText {
    public static func caption(_ event: MemberEvent) -> String {
        let subject = event.subjectName ?? "Someone"
        let actor = event.actorName ?? "Someone"
        switch event.kind {
        case .joined:      return "\(subject) joined"
        case .left:        return "\(subject) left"
        case .invited:     return "\(actor) invited \(subject)"
        case .removed:     return "\(actor) removed \(subject)"
        case .roleChanged: return "\(subject) is now \(event.detail ?? "updated")"
        case .renamed:     return "\(actor) changed the name to \(event.detail ?? "a new name")"
        }
    }
}

@_spi(ChatViewHost) public enum CallEventText {
    public static func caption(_ event: CallEvent) -> String {
        let kind = (event.isVideo ?? false) ? "video call" : "call"
        switch event.kind {
        case .missedIncoming: return "Missed \(kind)"
        case .missedOutgoing: return "Unanswered \(kind)"
        case .declined:       return "Declined \(kind)"
        case .completed:
            let title = (event.isVideo ?? false) ? "Video Call" : "Call"
            if let seconds = event.durationSeconds {
                return "\(title) \u{00B7} \(durationText(seconds))"
            }
            return title
        }
    }

    static func durationText(_ seconds: Int) -> String {
        // 32 bits, as the "%d" this replaced printed.
        let minutes = Int32(truncatingIfNeeded: seconds / 60)
        let rest = seconds % 60
        return "\(minutes):" + ((0..<10).contains(rest) ? "0" : "") + "\(rest)"
    }
}

// MARK: - Date formatting

/// Dates in the user's language: DateFormatter on Apple platforms, the host's ChatDateHost elsewhere.
@_spi(ChatViewHost) public enum ChatDateFormat {
    /// "Today" / "Yesterday" / a medium date for the day separator.
    public static func daySeparator(_ date: Date) -> String {
        relativeDay(date) ?? mediumDate(date)
    }

    #if canImport(Darwin)
    public static func shortTime(_ date: Date) -> String {
        timeFormatter.string(from: date)
    }

    /// A medium date and a short time, for a session event.
    public static func dateAndTime(_ date: Date) -> String {
        dateAndTimeFormatter.string(from: date)
    }

    private static func mediumDate(_ date: Date) -> String {
        dayFormatter.string(from: date)
    }

    private static func relativeDay(_ date: Date) -> String? {
        let calendar = Calendar.current
        if calendar.isDateInToday(date) {
            return "Today"
        }
        if calendar.isDateInYesterday(date) {
            return "Yesterday"
        }
        return nil
    }

    /// Whether two dates are on one day for the user. A closure, so a whole transcript asks for the calendar once.
    public static func sameDayTest() -> (Date, Date) -> Bool {
        let calendar = Calendar.current
        return { calendar.isDate($0, inSameDayAs: $1) }
    }

    private static let timeFormatter = formatter(date: .none, time: .short)
    private static let dayFormatter = formatter(date: .medium, time: .none)
    private static let dateAndTimeFormatter = formatter(date: .medium, time: .short)

    private static func formatter(date: DateFormatter.Style, time: DateFormatter.Style) -> DateFormatter {
        let formatter = DateFormatter()
        formatter.dateStyle = date
        formatter.timeStyle = time
        return formatter
    }
    #else
    public static func shortTime(_ date: Date) -> String {
        text(date, showsDate: false, showsTime: true)
    }

    /// A medium date and a short time, for a session event.
    public static func dateAndTime(_ date: Date) -> String {
        text(date, showsDate: true, showsTime: true)
    }

    private static func mediumDate(_ date: Date) -> String {
        text(date, showsDate: true, showsTime: false)
    }

    private static func text(_ date: Date, showsDate: Bool, showsTime: Bool) -> String {
        guard let host = ChatDateHost.current else {
            return ChatPlainDate.text(date, showsDate: showsDate, showsTime: showsTime)
        }
        return host.text(date, showsDate, showsTime)
    }

    private static func relativeDay(_ date: Date) -> String? {
        ChatPlainDate.relativeDay(date, now: Date(), secondsFromGMT: ChatDateHost.current?.secondsFromGMT ?? { _ in 0 })
    }

    /// Whether two dates are on one day for the user. A closure, so a whole transcript asks for the host once.
    public static func sameDayTest() -> (Date, Date) -> Bool {
        let secondsFromGMT = ChatDateHost.current?.secondsFromGMT ?? { _ in 0 }
        return { ChatPlainDate.isSameDay($0, $1, secondsFromGMT: secondsFromGMT) }
    }
    #endif
}

// MARK: - Tool-call detail

/// Caps bulk tool detail for rendering: a tool call's content is often a whole file or
/// a long command output, and the card is a preview of the call, not a file viewer -
/// uncapped text would also make the transcript's attributed-string layout crawl.
/// Internal (not private) so tests can pin the behavior.
@_spi(ChatViewHost) public enum ToolDetailText {
    public static let cap = 4000

    /// The Markdown body a card shows. Empty when it only repeats the raw output: agents often send a
    /// command's output as both, and rendering it as Markdown turns a script's "#" comments into
    /// headings and folds its lines together. The monospaced Output block already shows it.
    public static func body(of call: ToolCallModel) -> String {
        call.contentText == call.rawOutput ? "" : call.contentText
    }

    public static func capped(_ text: String, limit: Int = cap) -> String {
        // UTF-16 length: `count` walks every grapheme of a megabyte read, twice, before the cap applies.
        let length = text.utf16.count
        guard length > limit else {
            return text
        }
        return text.prefix(limit) + "\n\u{2026} (truncated, \(length - limit) more characters)"
    }
}

// MARK: - Slash-command matching

/// The composer's slash-command menu model: active while the draft is a lone, partial
/// first token beginning with "/" (no whitespace typed yet) and an advertised command
/// name has that prefix. "/" alone lists everything. Internal (not private) so tests
/// can pin the matching.
@_spi(ChatViewHost) public enum SlashCommandMenu {
    public static func matches(draft: String, commands: [SlashCommand]) -> [SlashCommand] {
        guard !commands.isEmpty, draft.hasPrefix("/") else {
            return []
        }
        let token = draft.dropFirst()
        guard !token.contains(where: \.isWhitespace) else {
            return []
        }
        let prefix = token.lowercased()
        return commands.filter { $0.name.lowercased().hasPrefix(prefix) }
    }

    /// A menu, not a browser: only the top few matches show (typing narrows them).
    public static let visibleLimit = 5

    /// What the menu says when there are more matches than it shows.
    public static func more(_ count: Int) -> String? {
        count > visibleLimit ? "\(count - visibleLimit) more\u{2026} keep typing to narrow" : nil
    }

    /// The draft that choosing a command makes: it is sent as ordinary text, and its arguments follow.
    public static func draft(_ command: SlashCommand) -> String {
        "/\(command.name) "
    }
}
