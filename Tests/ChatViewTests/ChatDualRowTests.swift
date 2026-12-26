// Tests/ChatViewTests/ChatDualRowTests.swift
//
// Who has sent a row, on whose side it is, and the words around a bubble.

#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif
import XCTest
@testable import ChatView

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
