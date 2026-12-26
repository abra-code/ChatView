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
struct DualRowContext: Identifiable, Equatable {
    let id: String
    let item: ChatItem
    let info: ChatTranscriptLayout.Info
    let isSelf: Bool
    let senderName: String?
    let avatarURL: String?
    let timestamp: Date?

    /// The row of each item, in their order.
    static func rows(_ items: [ChatItem], _ senders: ChatSenders) -> [DualRowContext] {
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

/// Who the senders are: what an item says of itself comes first, then the roster, then the role's label.
struct ChatSenders {
    /// Show a sender-name label above the first message of a run when role labels are on, or when the
    /// conversation has more than one non-self participant (a group).
    let showsNames: Bool
    private let roster: [String: Participant]
    private let labels: (ChatRole) -> String

    init(_ participants: [Participant], _ configuration: ChatConfiguration) {
        roster = Dictionary(participants.map { ($0.id, $0) }) { first, _ in first }
        labels = { configuration.style(for: $0).label }
        showsNames = configuration.showRoleLabels || participants.count { $0.isSelf != true } > 1
    }

    /// Self is role `.local`, or a sender marked isSelf in the roster (the user on another device).
    func isSelf(role: ChatRole, senderID: String?) -> Bool {
        role == .local || senderID.flatMap { roster[$0] }?.isSelf == true
    }

    fileprivate func key(role: ChatRole, senderID: String?) -> String {
        isSelf(role: role, senderID: senderID) ? "self" : senderID ?? role.rawValue
    }

    func name(role: ChatRole, senderID: String?, explicit: String?) -> String? {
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

/// The words and signs around a bubble.
enum ChatDualText {
    /// Under the last message of a run: the time, and that it was edited.
    static func time(_ timestamp: Date?, isEdited: Bool, showsTime: Bool) -> String? {
        guard showsTime, let timestamp else {
            // An edited message with no timestamp still shows the edited badge.
            return isEdited ? "(edited)" : nil
        }
        return ChatDateFormat.shortTime(timestamp) + (isEdited ? " \u{00B7} (edited)" : "")
    }

    /// `action` is what the user does on the platform: "tap" or "click".
    static func delivery(_ status: MessageStatus, action: String = "tap") -> String {
        switch status {
        case .sending:   "Sending\u{2026}"
        case .sent:      "Sent"
        case .delivered: "Delivered"
        case .read:      "Read"
        case .failed:    "Failed \u{2013} \(action) to retry"
        }
    }

    static let deleted = "Message deleted"

    static func typing(_ names: [String?]) -> String? {
        let known = names.compactMap { $0 }.filter { !$0.isEmpty }
        switch known.count {
        case 0:  return nil
        case 1:  return "\(known[0]) is typing\u{2026}"
        case 2:  return "\(known[0]) and \(known[1]) are typing\u{2026}"
        default: return "Several people are typing\u{2026}"
        }
    }

    /// In the place of an avatar.
    static func initials(_ name: String?) -> String {
        let letters = (name ?? "").split(separator: " ").prefix(2).compactMap(\.first).map(String.init).joined()
        return letters.isEmpty ? "?" : letters.uppercased()
    }

    /// The tint token of the disc behind the initials: always the same one for a name.
    static func discTint(_ name: String?) -> String {
        let tints = ["blue", "green", "orange", "purple", "pink", "teal", "indigo", "red"]
        var hash = 5381
        for byte in (name ?? "").utf8 {
            hash = ((hash << 5) &+ hash) &+ Int(byte)
        }
        return tints[Int(hash.magnitude % UInt(tints.count))]
    }
}
