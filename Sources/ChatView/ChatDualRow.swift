// Sources/ChatView/ChatDualRow.swift
//
// What each row of a chat between people is about: who has sent it, on whose side it is, and what stands around it. For
// the views of all platforms, over the run and day placement of ChatTranscriptLayout. No view code.

#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif

/// One transcript item reduced to what a dual row renders: the resolved sender identity, the
/// parsed timestamp, self-authorship, and the run/day placement from ChatTranscriptLayout.
@_spi(ChatViewHost) public struct DualRowContext: Identifiable, Equatable {
    public let id: String
    public let item: ChatItem
    public let info: ChatTranscriptLayout.Info
    public let isSelf: Bool
    public let senderName: String?
    public let avatarURL: String?
    public let timestamp: Date?

    /// The row of each item, in their order.
    public static func rows(_ items: [ChatItem], _ senders: ChatSenders) -> [DualRowContext] {
        let sent = items.map(Sent.init)
        let inputs = zip(items, sent).map { item, sent in
            // system / error / member / call / thought / toolCall: never grouped; unique key.
            ChatTranscriptLayout.Input(senderKey: sent.map { senders.key(role: $0.role, senderID: $0.senderID) } ?? item.id,
                                       groupable: sent != nil,
                                       timestamp: sent.map { ChatTimestamp.parse($0.timestamp) } ?? eventTimestamp(item))
        }
        return zip(zip(items, sent), zip(inputs, ChatTranscriptLayout.layout(inputs))).map { from, placed in
            let ((item, sent), (input, info)) = (from, placed)
            return DualRowContext(
                id: item.id, item: item, info: info,
                isSelf: sent.map { senders.isSelf(role: $0.role, senderID: $0.senderID) } ?? false,
                senderName: sent.flatMap { senders.name(role: $0.role, senderID: $0.senderID, explicit: $0.senderName) },
                avatarURL: sent.flatMap { senders.avatar(senderID: $0.senderID, explicit: $0.avatarURL) },
                timestamp: input.timestamp)
        }
    }

    /// What people send each other: a message, a picture or a file.
    private struct Sent {
        let role: ChatRole
        let senderID, senderName, avatarURL, timestamp: String?

        init?(_ item: ChatItem) {
            switch item {
            case .message(let message):
                (role, senderID, senderName) = (message.role, message.senderID, message.senderName)
                (avatarURL, timestamp) = (message.avatarURL, message.timestamp)
            case .image(let image):
                (role, senderID, senderName) = (image.role, image.senderID, image.senderName)
                (avatarURL, timestamp) = (nil, image.timestamp)
            case .file(let file):
                (role, senderID, senderName) = (file.role, file.senderID, file.senderName)
                (avatarURL, timestamp) = (nil, file.timestamp)
            default:
                return nil
            }
        }
    }

    private static func eventTimestamp(_ item: ChatItem) -> Date? {
        switch item {
        case .memberEvent(let event): return ChatTimestamp.parse(event.timestamp)
        case .callEvent(let event):   return ChatTimestamp.parse(event.timestamp)
        default:                      return nil
        }
    }
}

extension ChatItem {
    @_spi(ChatViewHost) public var reactions: [Reaction] {
        switch self {
        case .message(let message): message.reactions ?? []
        case .image(let image): image.reactions ?? []
        case .file(let file): file.reactions ?? []
        default: []
        }
    }
}

/// Who the senders are: what an item says of itself comes first, then the roster, then the role's label.
@_spi(ChatViewHost) public struct ChatSenders {
    /// Show a sender-name label above the first message of a run when role labels are on, or when the
    /// conversation has more than one non-self participant (a group).
    public let showsNames: Bool
    private let roster: [String: Participant]
    private let labels: (ChatRole) -> String

    public init(_ participants: [Participant], _ configuration: ChatConfiguration) {
        roster = Dictionary(participants.map { ($0.id, $0) }) { first, _ in first }
        labels = { configuration.style(for: $0).label }
        showsNames = configuration.showRoleLabels || participants.count { $0.isSelf != true } > 1
    }

    /// Self is role `.local`, or a sender marked isSelf in the roster (the user on another device).
    public func isSelf(role: ChatRole, senderID: String?) -> Bool {
        role == .local || senderID.flatMap { roster[$0] }?.isSelf == true
    }

    fileprivate func key(role: ChatRole, senderID: String?) -> String {
        isSelf(role: role, senderID: senderID) ? "self" : senderID ?? role.rawValue
    }

    public func name(role: ChatRole, senderID: String?, explicit: String?) -> String? {
        if let explicit, !explicit.isEmpty {
            return explicit
        }
        if let participant = senderID.flatMap({ roster[$0] }) {
            return participant.name
        }
        let label = labels(role)
        return label.isEmpty ? nil : label
    }

    fileprivate func avatar(senderID: String?, explicit: String?) -> String? {
        if let explicit, !explicit.isEmpty {
            return explicit
        }
        return senderID.flatMap { roster[$0] }?.avatarURL
    }
}

/// What the next message answers, for the banner over the composer: the message's text, or the caption or the name of a picture
/// or a file.
@_spi(ChatViewHost) public struct ChatReplyTarget: Equatable, Identifiable {
    public let id: String
    public let excerpt: String
    public let sender: String?

    /// None for an item that cannot be answered.
    public init?(_ item: ChatItem, _ senders: ChatSenders) {
        id = item.id
        switch item {
        case .message(let message) where message.deleted != true:
            excerpt = Self.excerpt(message.text)
            sender = senders.name(role: message.role, senderID: message.senderID, explicit: message.senderName)
        case .file(let file):
            excerpt = ChatItemExcerpt.file(file, excerpt: Self.excerpt)
            sender = senders.name(role: file.role, senderID: file.senderID, explicit: file.senderName)
        case .image(let picture):
            excerpt = ChatItemExcerpt.image(picture, excerpt: Self.excerpt)
            sender = senders.name(role: picture.role, senderID: picture.senderID, explicit: picture.senderName)
        default:
            return nil
        }
    }

    public var title: String { sender.map { "Replying to \($0)" } ?? "Replying" }

    private static func excerpt(_ text: String) -> String {
        let oneLine = text.replacingScalar("\n", with: " ").trimmingWhitespaceAndNewlines()
        return oneLine.count > 120 ? String(oneLine.prefix(120)) + "\u{2026}" : oneLine
    }
}

/// The words and signs around a bubble.
@_spi(ChatViewHost) public enum ChatDualText {
    /// The reactions that the menu of a message offers, in this order: thumbs up, heart, tears of joy, open mouth, crying,
    /// folded hands.
    public static let quickReactions = ["\u{1F44D}", "\u{2764}\u{FE0F}", "\u{1F602}", "\u{1F62E}", "\u{1F622}", "\u{1F64F}"]

    /// Under the last message of a run: the time, and that it was edited.
    public static func time(_ timestamp: Date?, isEdited: Bool, showsTime: Bool) -> String? {
        guard showsTime, let timestamp else {
            // An edited message with no timestamp still shows the edited badge.
            return isEdited ? "(edited)" : nil
        }
        return ChatDateFormat.shortTime(timestamp) + (isEdited ? " \u{00B7} (edited)" : "")
    }

    /// `action` is what the user does on the platform: "tap" or "click".
    public static func delivery(_ status: MessageStatus, action: String = "tap") -> String {
        switch status {
        case .sending:   "Sending\u{2026}"
        case .sent:      "Sent"
        case .delivered: "Delivered"
        case .read:      "Read"
        case .failed:    "Failed \u{2013} \(action) to retry"
        }
    }

    public static let deleted = "Message deleted"

    public static func transferFailed(action: String = "tap") -> String {
        "Transfer failed \u{2013} \(action) to retry"
    }

    /// Under the name of a file: its size, or the length of a voice message, and how far the transfer is.
    public static func fileDetail(_ file: ChatFile) -> String {
        var parts: [String] = []
        if file.kind == .voice {
            if let seconds = file.durationSeconds {
                parts.append(CallEventText.durationText(seconds))
            }
        } else if let size = file.sizeBytes, size >= 0 {
            parts.append(fileSize(size))
        }
        switch file.transferStatus {
        case .pending:      parts.append("Waiting\u{2026}")
        case .transferring: parts.append("\(Int(transferred(file) * 100))%")
        case .cancelled:    parts.append("Canceled")
        case .completed, .failed: break
        }
        return parts.joined(separator: " \u{00B7} ")
    }

    /// The part of a file that is there, 0...1. A transport can say any number.
    public static func transferred(_ file: ChatFile) -> Double {
        guard let progress = file.progress, progress > 0 else {
            return 0
        }
        return min(progress, 1)
    }

    /// "999 bytes", "12 KB", "1.3 MB", "2.25 GB".
    public static func fileSize(_ bytes: Int) -> String {
        #if canImport(Darwin)
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        return formatter.string(fromByteCount: Int64(bytes))
        #else
        return portableFileSize(bytes)
        #endif
    }

    /// As ByteCountFormatter writes it, which FoundationEssentials does not have.
    static func portableFileSize(_ bytes: Int) -> String {
        if bytes == 0 {
            return "Zero KB"
        }
        guard bytes >= 1000 else {
            return bytes == 1 ? "1 byte" : "\(bytes) bytes"
        }
        let units = ["KB", "MB", "GB", "TB", "PB", "EB"]
        var unit = 1000.0
        for (index, name) in units.enumerated() {
            let scale = [1.0, 10, 100][min(index, 2)]
            let parts = (Double(bytes) / (unit / scale)).rounded()
            if parts < 1000 * scale || index == units.count - 1 {
                var text = "\(parts / scale)"
                if text.hasSuffix(".0") {
                    text.removeLast(2)
                }
                return "\(text) \(name)"
            }
            unit *= 1000
        }
        return "\(bytes) bytes"
    }

    public static func typing(_ names: [String?]) -> String? {
        let known = names.compactMap { $0 }.filter { !$0.isEmpty }
        switch known.count {
        case 0:  return nil
        case 1:  return "\(known[0]) is typing\u{2026}"
        case 2:  return "\(known[0]) and \(known[1]) are typing\u{2026}"
        default: return "Several people are typing\u{2026}"
        }
    }

    /// In the place of an avatar.
    public static func initials(_ name: String?) -> String {
        let letters = (name ?? "").split(separator: " ").prefix(2).compactMap(\.first).map(String.init).joined()
        return letters.isEmpty ? "?" : letters.uppercased()
    }

    /// The tint token of the disc behind the initials: always the same one for a name.
    public static func discTint(_ name: String?) -> String {
        let tints = ["blue", "green", "orange", "purple", "pink", "teal", "indigo", "red"]
        var hash = 5381
        for byte in (name ?? "").utf8 {
            hash = ((hash << 5) &+ hash) &+ Int(byte)
        }
        return tints[Int(hash.magnitude % UInt(tints.count))]
    }
}
