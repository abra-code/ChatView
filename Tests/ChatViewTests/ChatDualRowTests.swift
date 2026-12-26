// Tests/ChatViewTests/ChatDualRowTests.swift
//
// Who has sent a row, on whose side it is, and the words around a bubble.

#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif
import XCTest
@_spi(ChatViewHost) @testable import ChatView

final class ChatDualRowTests: XCTestCase {
    private struct SilentLogger: ChatLogger {
        func log(_ message: String, _ level: ChatLogLevel) {}
    }

    private let people = [Participant(id: "me", name: "Me", isSelf: true), Participant(id: "ann", name: "Ann", avatarURL: "https://a/ann.png"),
                          Participant(id: "ann", name: "Another Ann")]

    private func senders(_ participants: [Participant]? = nil, _ values: [String: Any] = [:]) -> ChatSenders {
        ChatSenders(participants ?? people, ChatConfiguration(dictionary: values, logger: SilentLogger()))
    }

    private func message(_ id: String, _ role: ChatRole, _ sender: String? = nil, name: String? = nil, avatar: String? = nil,
                         at time: String? = nil) -> ChatItem {
        .message(ChatMessage(id: id, role: role, text: id, isStreaming: false, senderID: sender, senderName: name, avatarURL: avatar, timestamp: time))
    }

    func testTheUsersOwnRowsAreThoseOfAnyDevice() {
        let rows = DualRowContext.rows([message("1", .local), message("2", .remote, "me"), message("3", .remote, "ann"),
                                        message("4", .remote, "nobody")], senders())
        XCTAssertEqual(rows.map(\.isSelf), [true, true, false, false])
        XCTAssertEqual(rows.map(\.info.isFirstInRun), [true, false, true, true], "one run on two devices")
    }

    func testANameComesFromTheItemThenTheRosterThenTheRole() {
        let labels: [String: Any] = ["roles": ["remote": ["label": "Peer"]]]
        let rows = DualRowContext.rows([message("1", .remote, "ann", name: "Annie"), message("2", .remote, "ann", name: ""),
                                        message("3", .remote, "nobody"), message("4", .remote)], senders(nil, labels))
        XCTAssertEqual(rows.map(\.senderName), ["Annie", "Ann", "Peer", "Peer"])
        XCTAssertEqual(DualRowContext.rows([message("1", .remote)], senders(nil, ["roles": ["remote": ["label": ""]]])).map(\.senderName), [nil])
    }

    func testAnAvatarComesFromTheItemThenTheRoster() {
        let file = ChatItem.file(ChatFile(id: "f", role: .remote, senderID: "ann", name: "a.pdf"))
        let rows = DualRowContext.rows([message("1", .remote, "ann", avatar: "https://a/own.png"), message("2", .remote, "ann"), file,
                                        message("3", .remote, "nobody")], senders())
        XCTAssertEqual(rows.map(\.avatarURL), ["https://a/own.png", "https://a/ann.png", "https://a/ann.png", nil])
    }

    func testAnEventEndsARunAndHasNoSender() {
        let time = "2026-07-10T15:00:00Z"
        let event = ChatItem.callEvent(CallEvent(id: "c", timestamp: time, kind: .completed, durationSeconds: 5))
        let rows = DualRowContext.rows([message("1", .remote, "ann"), event, message("2", .remote, "ann"), .system(id: "s", text: "Hi")], senders())
        XCTAssertEqual(rows.map(\.info.isLastInRun), [true, true, true, true])
        XCTAssertNil(rows[1].senderName)
        XCTAssertEqual(rows[1].timestamp, ChatTimestamp.parse(time))
        XCTAssertNil(rows[3].timestamp)
    }

    func testNamesAreShownInAGroupOrWithRoleLabels() {
        let two = people + [Participant(id: "bob", name: "Bob", isSelf: false)]
        let without: [String: Any] = ["appearance": ["showRoleLabels": false]]
        XCTAssertTrue(senders(two, without).showsNames)
        XCTAssertFalse(senders([people[0], people[1]], without).showsNames)
        XCTAssertTrue(senders([]).showsNames)
    }

    func testTheTimeSaysThatAMessageWasEdited() {
        let date = Date(timeIntervalSince1970: 0)
        let time = ChatDateFormat.shortTime(date)
        XCTAssertEqual(ChatDualText.time(date, isEdited: false, showsTime: true), time)
        XCTAssertEqual(ChatDualText.time(date, isEdited: true, showsTime: true), time + " \u{00B7} (edited)")
        XCTAssertEqual(ChatDualText.time(date, isEdited: true, showsTime: false), "(edited)")
        XCTAssertNil(ChatDualText.time(date, isEdited: false, showsTime: false))
        XCTAssertNil(ChatDualText.time(nil, isEdited: false, showsTime: true))
    }

    func testTheDetailOfAFile() {
        func detail(_ kind: ChatFile.Kind, _ status: FileTransferStatus, bytes: Int? = nil, seconds: Int? = nil, progress: Double? = nil) -> String {
            ChatDualText.fileDetail(ChatFile(id: "f", role: .remote, name: "a", sizeBytes: bytes, kind: kind, durationSeconds: seconds,
                                             transferStatus: status, progress: progress))
        }
        XCTAssertEqual(detail(.file, .completed, bytes: 5000), ChatDualText.fileSize(5000))
        XCTAssertEqual(detail(.file, .transferring, bytes: 5000, progress: 0.426), ChatDualText.fileSize(5000) + " \u{00B7} 42%")
        XCTAssertEqual(detail(.file, .pending), "Waiting\u{2026}")
        XCTAssertEqual(detail(.file, .cancelled, bytes: -1), "Canceled")
        XCTAssertEqual(detail(.voice, .completed, bytes: 5000, seconds: 65), "1:05")
        XCTAssertEqual(detail(.voice, .completed), "")
        for (progress, text) in [(nil, "0%"), (-1, "0%"), (.nan, "0%"), (1e300, "100%"), (.infinity, "100%")] as [(Double?, String)] {
            XCTAssertEqual(detail(.file, .transferring, progress: progress), text)
        }
    }

    func testTheSizeOfAFile() {
        let sizes = [0, 1, 999, 1000, 999_499, 999_500, 1_249_999, 12_345_678, 999_950_000, 1_234_567_890, 1_005_000_000, 5_000_000_000_000, 1_234_567_890_123]
        XCTAssertEqual(sizes.map(ChatDualText.portableFileSize), ["Zero KB", "1 byte", "999 bytes", "1 KB", "999 KB", "1 MB", "1.2 MB", "12.3 MB",
                                                                 "1 GB", "1.23 GB", "1.01 GB", "5 TB", "1.23 TB"])
        XCTAssertEqual(ChatDualText.portableFileSize(.max), "9.22 EB")
        XCTAssertEqual(ChatDualText.fileSize(999), "999 bytes")
    }

    func testWhatAReplyIsTo() throws {
        let configuration = ChatConfiguration(dictionary: ["appearance": ["alignment": "dual"]], logger: SilentLogger())
        let senders = ChatSenders([Participant(id: "ann", name: "Ann Lee")], configuration)
        func message(_ text: String, deleted: Bool? = nil, sender: String? = "ann") -> ChatItem {
            .message(ChatMessage(id: "1", role: .remote, text: text, isStreaming: false, senderID: sender, deleted: deleted))
        }
        let target = try XCTUnwrap(ChatReplyTarget(message(" One\nmore "), senders))
        XCTAssertEqual([target.id, target.excerpt, target.title], ["1", "One more", "Replying to Ann Lee"])
        let long = try XCTUnwrap(ChatReplyTarget(message(String(repeating: "a", count: 121)), senders))
        XCTAssertEqual(long.excerpt, String(repeating: "a", count: 120) + "\u{2026}")
        XCTAssertNil(ChatReplyTarget(message("One", deleted: true), senders))
        XCTAssertNil(ChatReplyTarget(.system(id: "s", text: "Ann has joined"), senders))
        func file(_ caption: String?) -> String? {
            ChatReplyTarget(.file(ChatFile(id: "f", role: .remote, name: "notes.txt", caption: caption)), senders)?.excerpt
        }
        XCTAssertEqual([file(nil), file(""), file("The list")], ["notes.txt", "notes.txt", "The list"])
    }

    func testOtherWords() {
        XCTAssertEqual(ChatDualText.delivery(.failed), "Failed \u{2013} tap to retry")
        XCTAssertEqual(ChatDualText.delivery(.failed, action: "click"), "Failed \u{2013} click to retry")
        XCTAssertNil(ChatDualText.typing([nil, ""]))
        XCTAssertEqual(ChatDualText.typing(["Ann", nil]), "Ann is typing\u{2026}")
        XCTAssertEqual(ChatDualText.typing(["Ann", "Bob"]), "Ann and Bob are typing\u{2026}")
        XCTAssertEqual(ChatDualText.typing(["Ann", "Bob", "Cy"]), "Several people are typing\u{2026}")
        XCTAssertEqual(["ann lee ray", "Bob", nil, " "].map(ChatDualText.initials), ["AL", "B", "?", "?"])
        XCTAssertEqual(ChatDualText.discTint("Ann"), ChatDualText.discTint("Ann"))
        XCTAssertGreaterThan(Set((0..<40).map { ChatDualText.discTint("Name \($0)") }).count, 4)
    }
}
