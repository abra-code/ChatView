// Tests/ChatViewTests/Gtk/ChatGtkBubbleTests.swift
//
// A chat between people in a window: where the bubbles are and how wide, and what stands around them.

import CChatViewGtk
import FoundationEssentials
import XCTest
@_spi(ChatViewHost) @testable import ChatView

private struct SilentLogger: ChatLogger {
    func log(_ message: String, _ level: ChatLogLevel) {}
}

private final class ResendTransport: ChatTransport, @unchecked Sendable {
    @MainActor static var resent: [String] = []
    @MainActor static var asked: [String] = []
    let capabilities = ChatTransportCapabilities(paging: true, typing: true)
    let events = AsyncStream<ChatEvent> { _ in }
    func start() async {}
    func stop() async {}
    func send(_ command: ChatCommand) async {
        if case .resendMessage(let id) = command {
            await MainActor.run { Self.resent.append(id) }
        }
        if case .loadEarlier(let id, _) = command {
            await MainActor.run { Self.asked.append(id) }
        }
    }
}

@MainActor
private final class Host: ChatContentSource {
    let transcript: Any?
    init(_ transcript: Any?) { self.transcript = transcript }
    func observeChatContent(_ handler: @escaping (Any?) -> Void) -> ChatObservation {
        handler(transcript)
        return ChatObservation {}
    }
    func observeChatConfig(_ handler: @escaping (Any?) -> Void) -> ChatObservation {
        handler(["protocol": "resend-test", "transport": [:] as [String: Any]] as [String: Any])
        return ChatObservation {}
    }
}

@MainActor
final class ChatGtkBubbleTests: XCTestCase {
    private typealias Widget = UnsafeMutablePointer<GtkWidget>

    private var windows: [Widget] = []

    override func setUp() async throws {
        try XCTSkipUnless(gtkDisplay(), "needs a display")
    }

    override func tearDown() async throws {
        for window in windows {
            gtk_window_destroy(window.cast(to: GtkWindow.self))
        }
        windows = []
        if gtkDisplay() {
            pump(20)
        }
    }

    // MARK: - Help

    private func pump(_ milliseconds: Int = 120) {
        let end = g_get_monotonic_time() + gint64(milliseconds) * 1000
        while g_get_monotonic_time() < end {
            if g_main_context_iteration(nil, 0) == 0 {
                g_usleep(500)
            }
        }
    }

    private let people = [Participant(id: "ann", name: "Ann Lee"), Participant(id: "bob", name: "Bob"), Participant(id: "me", name: "Me", isSelf: true)]

    private func configuration(_ appearance: [String: Any] = [:], readOnly: Bool = true) -> ChatConfiguration {
        let dual: [String: Any] = ["alignment": "dual", "showAvatars": true]
        return ChatConfiguration(dictionary: ["readOnly": readOnly, "appearance": dual.merging(appearance) { _, new in new }], logger: SilentLogger())
    }

    private func message(_ id: String, _ text: String, from sender: String, at time: String? = "2026-07-10T15:00:00Z",
                         status: MessageStatus? = nil, edited: String? = nil, deleted: Bool? = nil, replyTo: ReplyRef? = nil,
                         reactions: [Reaction]? = nil) -> ChatItem {
        .message(ChatMessage(id: id, role: sender == "me" ? .local : .remote, text: text, isStreaming: false,
                             senderID: sender, timestamp: time, status: status, reactions: reactions,
                             editedAt: edited, replyTo: replyTo, deleted: deleted))
    }

    private func show(_ items: [ChatItem], _ appearance: [String: Any] = [:], width: Int32 = 500) -> ChatGtkTranscript {
        let configuration = configuration(appearance)
        let transcript = ChatGtkTranscript(look: ChatGtkRowLook(configuration))
        let window = gtk_window_new()!
        gtk_window_set_default_size(window.cast(to: GtkWindow.self), width, 500)
        gtk_window_set_child(window.cast(to: GtkWindow.self), transcript.widget)
        update(transcript, items, appearance)
        gtk_window_present(window.cast(to: GtkWindow.self))
        windows.append(window)
        pump(250)
        return transcript
    }

    private func update(_ transcript: ChatGtkTranscript, _ items: [ChatItem], _ appearance: [String: Any] = [:]) {
        transcript.show(entries: ChatGtkPlace.entries(items, people, configuration(appearance), showsReactions: true))
    }

    private func bubble(_ transcript: ChatGtkTranscript, _ index: Int) throws -> ChatGtkBubble {
        try XCTUnwrap(transcript.rows[index].bubble)
    }

    /// In its row.
    private func frame(_ widget: Widget, in row: Widget) throws -> (left: Double, right: Double, top: Double, bottom: Double) {
        var bounds = graphene_rect_t()
        guard gtk_widget_compute_bounds(widget, row, &bounds) != 0 else {
            throw XCTSkip("not placed")
        }
        let (x, y) = (Double(bounds.origin.x), Double(bounds.origin.y))
        return (x, x + Double(bounds.size.width), y, y + Double(bounds.size.height))
    }

    private func text(_ widget: Widget?) -> String? {
        widget.map { String(cString: gtk_label_get_text(OpaquePointer($0))) }
    }

    private let long = String(repeating: "Some more words. ", count: 30)

    // MARK: - Places

    func testABubbleIsAsWideAsItsTextAndAtItsSide() throws {
        let transcript = show([message("1", "Hi", from: "ann"), message("2", long, from: "ann"), message("3", "Yes", from: "me"), message("4", long, from: "me")])
        let frames = try (0..<4).map { index in
            let bubble = try bubble(transcript, index)
            return try frame(bubble.box, in: transcript.rows[index].widget)
        }
        let width = Double(gtk_widget_get_width(transcript.rows[0].widget))
        for index in 0..<2 {
            XCTAssertEqual(frames[index].left, 34, accuracy: 1, "beside the avatar's room")
        }
        for index in 2..<4 {
            XCTAssertEqual(frames[index].right, width, accuracy: 1)
        }
        for index in [0, 2] {
            XCTAssertLessThan(frames[index].right - frames[index].left, 80)
        }
        for index in [1, 3] {
            let part = (frames[index].right - frames[index].left) / width
            XCTAssertLessThanOrEqual(part, 0.751)
            XCTAssertGreaterThan(part, 0.6)
            XCTAssertGreaterThan(frames[index].bottom - frames[index].top, 60, "all its lines")
        }
        let textHeight = try Double(gtk_widget_get_height(Widget(XCTUnwrap(bubble(transcript, 1).markdown?.body).widget)))
        XCTAssertEqual(frames[1].bottom - frames[1].top, textHeight + 14, accuracy: 1, "and nothing below them")
    }

    func testARightToLeftWindowMirrorsTheSides() throws {
        gtk_widget_set_default_direction(GTK_TEXT_DIR_RTL)
        defer { gtk_widget_set_default_direction(GTK_TEXT_DIR_LTR) }
        let transcript = show([message("1", "Hi", from: "ann"), message("2", "Yes", from: "me")])
        let width = Double(gtk_widget_get_width(transcript.rows[0].widget))
        XCTAssertEqual(try frame(bubble(transcript, 0).box, in: transcript.rows[0].widget).right, width - 34, accuracy: 1)
        XCTAssertEqual(try frame(bubble(transcript, 1).box, in: transcript.rows[1].widget).left, 0, accuracy: 1)
    }

    func testANarrowWindowHasRoomForAllOfARow() throws {
        let transcript = show([message("1", long, from: "ann"), message("2", long, from: "me")], width: 180)
        let width = Double(gtk_widget_get_width(transcript.rows[0].widget))
        XCTAssertLessThan(width, 200)
        XCTAssertLessThanOrEqual(try frame(bubble(transcript, 0).box, in: transcript.rows[0].widget).right, width - 45, "whose side it is stays plain")
        XCTAssertGreaterThanOrEqual(try frame(bubble(transcript, 1).box, in: transcript.rows[1].widget).left, 45)
    }

    // MARK: - Around a bubble

    func testNamesAvatarsAndTimesOfRuns() throws {
        let transcript = show([message("1", "One", from: "ann"), message("2", "Two", from: "ann"), message("3", "Three", from: "bob"), message("4", "Four", from: "me", at: "2026-07-12T15:00:00Z")])
        let bubbles = try (0..<4).map { try bubble(transcript, $0) }
        XCTAssertEqual(bubbles.map { text($0.name) }, ["Ann Lee", nil, "Bob", nil])
        XCTAssertEqual(bubbles.map { $0.avatar?.subject.name }, [nil, "Ann Lee", "Bob", nil])
        XCTAssertEqual(bubbles.map { $0.time != nil }, [false, true, true, true])
        XCTAssertEqual(transcript.rows.map { $0.placed?.day != nil }, [false, false, false, true], "a day is named where the next one begins")

        // The avatar is at the lower edge of the bubble.
        let row = transcript.rows[1].widget
        let avatar = try frame(XCTUnwrap(bubbles[1].avatar).widget, in: row)
        XCTAssertEqual(avatar.bottom, try frame(bubbles[1].box, in: row).bottom, accuracy: 1)
        XCTAssertEqual(avatar.right - avatar.left, 28, accuracy: 0.5)
        XCTAssertEqual(avatar.bottom - avatar.top, 28, accuracy: 0.5)
    }

    func testTheNextMessageOfARunTakesTheAvatarAndTheTime() throws {
        let first = message("1", "One", from: "ann")
        let transcript = show([first])
        let before = try bubble(transcript, 0)
        XCTAssertNotNil(before.avatar)
        update(transcript, [first, message("2", "Two", from: "ann")])
        XCTAssertTrue(try bubble(transcript, 0) === before, "the row stays")
        XCTAssertNil(before.avatar)
        XCTAssertNil(before.time)
        XCTAssertNotNil(try bubble(transcript, 1).avatar)
        update(transcript, [first])
        XCTAssertNotNil(before.avatar)
        XCTAssertNotNil(before.time)
    }

    func testWithoutAvatarsThereIsNoRoomForThem() throws {
        let transcript = show([message("1", "One", from: "ann")], ["showAvatars": false, "showTimestamps": false])
        let bubble = try bubble(transcript, 0)
        XCTAssertEqual(try frame(bubble.box, in: transcript.rows[0].widget).left, 0, accuracy: 1)
        XCTAssertNil(bubble.avatar)
        XCTAssertNil(bubble.time)
    }

    func testADeletedMessageAndAnEditedOne() throws {
        let transcript = show([message("1", "Secret", from: "ann", edited: "2026-07-10T15:01:00Z")])
        let bubble = try bubble(transcript, 0)
        XCTAssertTrue(try XCTUnwrap(text(bubble.time)).hasSuffix("(edited)"))
        gtk_widget_grab_focus(try Widget(XCTUnwrap(bubble.markdown?.body).widget))
        update(transcript, [message("1", "Secret", from: "ann", deleted: true)])
        XCTAssertTrue(try self.bubble(transcript, 0) === bubble)
        XCTAssertTrue(transcript.hasFocus, "the text had the keyboard")
        XCTAssertNil(bubble.markdown)
        XCTAssertEqual(text(gtk_widget_get_first_child(bubble.box)), "Message deleted")
        update(transcript, [message("1", "Back", from: "ann")])
        XCTAssertEqual(bubble.markdown?.shownText, "Back")
        XCTAssertNil(gtk_widget_get_next_sibling(gtk_widget_get_first_child(bubble.box)))
    }

    func testDeliveryStates() throws {
        let transcript = show([message("1", "One", from: "me", status: .failed), message("2", "Two", from: "me", status: .sent), message("3", "Hi", from: "ann", status: .read)])
        var resent: [String] = []
        transcript.onResend = { resent.append($0) }
        let failed = try bubble(transcript, 0)
        let button = try XCTUnwrap(failed.delivery)
        XCTAssertNil(failed.time, "it is not the last of its run")
        XCTAssertEqual(text(try bubble(transcript, 1).delivery), "Sent")
        XCTAssertNil(try bubble(transcript, 2).delivery, "another's")

        gtk_widget_grab_focus(button)
        click(button)
        XCTAssertEqual(resent, ["1"])
        update(transcript, [message("1", "One", from: "me", status: .sending), message("2", "Two", from: "me", status: .read), message("3", "Hi", from: "ann")])
        XCTAssertNil(failed.delivery, "the last of the run says it")
        XCTAssertTrue(transcript.hasFocus, "the keyboard does not go to another message")
        XCTAssertEqual(text(try bubble(transcript, 1).delivery), "Read")
    }

    func testAPictureIsAtItsSide() throws {
        let image = ChatImage(url: try XCTUnwrap(URL(string: "https://example.invalid/a.png")), alt: "A cat")
        let transcript = show([.image(ChatImageItem(id: "p", role: .local, image: image))], ["showDeliveryStatus": false])
        let bubble = try bubble(transcript, 0)
        XCTAssertNotNil(bubble.picture)
        XCTAssertTrue(bubble.picture === transcript.rows[0].picture)
        let row = transcript.rows[0].widget
        XCTAssertEqual(try frame(bubble.box, in: row).right, Double(gtk_widget_get_width(row)), accuracy: 1)
    }

    func testTheCaptionOfAPictureIsInOneBubbleWithIt() throws {
        let image = ChatImage(url: try XCTUnwrap(URL(string: "https://example.invalid/a.png")), alt: "A cat")
        func item(_ caption: String?) -> ChatItem {
            .image(ChatImageItem(id: "p", role: .remote, senderID: "ann", image: image, caption: caption))
        }
        let transcript = show([item(long)], width: 700)
        let bubble = try bubble(transcript, 0)
        let picture = try XCTUnwrap(bubble.picture)
        XCTAssertNotEqual(bubble.box, picture.widget)
        XCTAssertEqual(bubble.markdown?.shownText, long)
        let row = transcript.rows[0].widget
        let (outer, inner) = try (frame(bubble.box, in: row), frame(picture.widget, in: row))
        XCTAssertEqual(outer.right - outer.left, ChatGtkPicture.maxWidth, accuracy: 1, "no wider than a picture")
        XCTAssertEqual(outer.left, inner.left, accuracy: 0.5)
        XCTAssertEqual(outer.top, inner.top, accuracy: 0.5)
        XCTAssertGreaterThan(outer.bottom, inner.bottom + 20)

        update(transcript, [item("Another")])
        XCTAssertTrue(try self.bubble(transcript, 0) === bubble)
        XCTAssertEqual(bubble.markdown?.shownText, "Another")
        update(transcript, [item(nil)])
        XCTAssertNil(try self.bubble(transcript, 0).markdown)
        XCTAssertEqual(try self.bubble(transcript, 0).box, try self.bubble(transcript, 0).picture?.widget)
    }

    // MARK: - Files

    private func file(_ status: FileTransferStatus = .completed, progress: Double? = nil, name: String = "map.pdf", caption: String? = nil,
                      kind: ChatFile.Kind = .file, seconds: Int? = nil) -> ChatItem {
        .file(ChatFile(id: "f", role: .remote, senderID: "ann", name: name, sizeBytes: 5000, kind: kind, durationSeconds: seconds,
                       transferStatus: status, progress: progress, caption: caption))
    }

    func testAFileAndItsTransfer() throws {
        let transcript = show([file(.transferring, progress: 0.25)])
        var (canceled, resent): ([String], [String]) = ([], [])
        transcript.onCancel = { canceled.append($0) }
        transcript.onResend = { resent.append($0) }
        let card = try XCTUnwrap(bubble(transcript, 0).file)
        XCTAssertEqual(text(card.name), "map.pdf")
        XCTAssertEqual(text(card.detail), "5 KB \u{00B7} 25%")
        let button = try XCTUnwrap(card.cancel)
        click(button)
        XCTAssertEqual(canceled, ["f"])

        update(transcript, [file(.transferring, progress: 0.5)])
        XCTAssertTrue(try bubble(transcript, 0).file === card)
        XCTAssertEqual(card.cancel, button, "the button stays, and the keyboard with it")
        XCTAssertEqual(gtk_progress_bar_get_fraction(OpaquePointer(try XCTUnwrap(card.progress))), 0.5)

        gtk_widget_grab_focus(button)
        update(transcript, [file(.failed)])
        XCTAssertNil(card.cancel)
        XCTAssertTrue(transcript.hasFocus)
        click(try XCTUnwrap(card.retry))
        XCTAssertEqual(resent, ["f"])

        update(transcript, [file()])
        XCTAssertNil(card.retry)
        XCTAssertNil(card.progress)
        XCTAssertEqual(text(card.detail), "5 KB")
    }

    func testTheCaptionOfAFileComesAndGoes() throws {
        let transcript = show([file(caption: "The *way* there")])
        let bubble = try bubble(transcript, 0)
        XCTAssertEqual(bubble.markdown?.shownText, "The *way* there")
        update(transcript, [file()])
        XCTAssertTrue(try self.bubble(transcript, 0) === bubble)
        XCTAssertNil(bubble.markdown)
        XCTAssertEqual(gtk_widget_get_last_child(bubble.box), bubble.file?.widget)
    }

    func testAFilesNameCannotHideWhatItIs() throws {
        let transcript = show([file(name: "photo\u{202E}gnp.exe"), message("1", long, from: "ann")])
        let card = try XCTUnwrap(bubble(transcript, 0).file)
        XCTAssertEqual(text(card.name), "photo<U+202E>gnp.exe")
        update(transcript, [file(name: String(repeating: "long ", count: 60) + ".pdf")])
        pump()
        let row = transcript.rows[0].widget
        let place = try frame(bubble(transcript, 0).box, in: row)
        XCTAssertLessThanOrEqual(place.right - place.left, Double(gtk_widget_get_width(row)) * 0.751)
    }

    func testAVoiceMessage() throws {
        let transcript = show([file(name: "3f2a.m4a", kind: .voice, seconds: 65)])
        let card = try XCTUnwrap(bubble(transcript, 0).file)
        XCTAssertEqual(text(card.name), "Voice message")
        XCTAssertEqual(text(card.detail), "1:05")
        update(transcript, [file(name: "3f2a.m4a", kind: .voice)])
        XCTAssertEqual(gtk_widget_get_visible(card.detail), 0)
    }

    // MARK: - Reactions and quotes

    func testReactionsAreAtTheCornerAboveTheBubble() throws {
        let some = [Reaction(emoji: "\u{1F44D}", count: 2, mine: true), Reaction(emoji: "\u{1F602}", count: 1, mine: false)]
        let words = "Some words to answer to, and some more"
        let transcript = show([message("1", words, from: "ann", reactions: some), message("2", words, from: "me", reactions: some),
                               message("3", "Hi", from: "ann", reactions: some), message("4", words, from: "ann")])
        for index in 0..<3 {
            let bubble = try bubble(transcript, index)
            let row = transcript.rows[index].widget
            let badge = try frame(XCTUnwrap(bubble.reactions).widget, in: row)
            let box = try frame(bubble.box, in: row)
            XCTAssertEqual(badge.bottom, box.top + 6, accuracy: 1)
            XCTAssertGreaterThanOrEqual(badge.top, 0, "in the row's own room")
            switch index {
            case 0: XCTAssertEqual(badge.right, box.right + 10, accuracy: 1)
            case 1: XCTAssertEqual(badge.left, box.left - 10, accuracy: 1)
            default: XCTAssertEqual(badge.left, box.left, accuracy: 1, "wider than the bubble")
            }
        }
        XCTAssertNil(try bubble(transcript, 3).reactions)
    }

    func testAReactionIsToggledAndItsButtonStays() throws {
        func items(_ reactions: [Reaction]) -> [ChatItem] { [message("1", "One", from: "ann", reactions: reactions)] }
        let transcript = show(items([Reaction(emoji: "A", count: 1, mine: false), Reaction(emoji: "B", count: 3, mine: true)]))
        var asked: [String] = []
        transcript.onReact = { asked.append($0 + $1) }
        let badge = try XCTUnwrap(bubble(transcript, 0).reactions)
        XCTAssertEqual(badge.chips.map { gtk_widget_get_visible($0.count) }, [0, 1])
        XCTAssertEqual(text(badge.chips[1].count), "3")
        let first = badge.chips[0].button
        click(first)
        XCTAssertEqual(asked, ["1A"])
        gtk_widget_grab_focus(first)
        update(transcript, items([Reaction(emoji: "B", count: 2, mine: false), Reaction(emoji: "A", count: 2, mine: true)]))
        XCTAssertEqual(badge.chips.map(\.emoji), ["B", "A"])
        XCTAssertEqual(badge.chips[1].button, first)
        XCTAssertEqual(gtk_widget_get_next_sibling(badge.chips[0].button), first)
        XCTAssertNotEqual(gtk_widget_is_focus(first), 0)
        update(transcript, items([Reaction(emoji: "B", count: 2, mine: false)]))
        XCTAssertTrue(transcript.hasFocus)
        update(transcript, items([]))
        XCTAssertNil(try bubble(transcript, 0).reactions)
    }

    func testManyReactionsTakeMoreLines() throws {
        let many = (0..<30).map { Reaction(emoji: "e\($0)", count: 2, mine: false) }
        let transcript = show([message("1", "Hi", from: "ann", reactions: many)])
        let bubble = try bubble(transcript, 0)
        let row = transcript.rows[0].widget
        let badge = try frame(XCTUnwrap(bubble.reactions).widget, in: row)
        XCTAssertGreaterThan(badge.bottom - badge.top, 60)
        XCTAssertGreaterThanOrEqual(badge.top, 0)
        XCTAssertLessThanOrEqual(badge.right, Double(gtk_widget_get_width(row)))
    }

    func testAQuoteLeadsToItsMessage() throws {
        let quote = ReplyRef(itemID: "new3", excerpt: "Message 3", senderName: "Ann Lee")
        let transcript = show(many("new") + [message("r", "Yes", from: "me", replyTo: quote)])
        var opened: [String] = []
        transcript.onOpenQuote = { [weak transcript] id in
            opened.append(id)
            transcript?.showItem(id)
        }
        let last = try XCTUnwrap(transcript.rows.last?.bubble)
        XCTAssertEqual(gtk_widget_get_first_child(last.box), last.quote?.widget)
        click(try XCTUnwrap(last.quote?.widget))
        pump()
        XCTAssertEqual(opened, ["new3"])
        XCTAssertFalse(transcript.isFollowing)
        let page = gtk_adjustment_get_page_size(transcript.adjustment)
        let shown = try top(transcript, "new3")
        XCTAssertTrue((0...page - 20).contains(shown), "\(shown)")
        let box = try bubble(transcript, 3).box
        XCTAssertNotEqual(gtk_widget_has_css_class(box, ChatGtkStyle.highlighted), 0)
        pump(1100)
        XCTAssertEqual(gtk_widget_has_css_class(box, ChatGtkStyle.highlighted), 0)

        // What is in view stays where it is.
        let place = gtk_adjustment_get_value(transcript.adjustment)
        XCTAssertTrue(transcript.showItem("new3"))
        XCTAssertEqual(gtk_adjustment_get_value(transcript.adjustment), place)
        XCTAssertFalse(transcript.showItem("gone"))

        update(transcript, [message("r", "Yes", from: "me", deleted: true, replyTo: quote)])
        XCTAssertNil(transcript.rows[0].bubble?.quote)
    }

    // MARK: - Typing and earlier messages

    func testWhoIsTypingIsBelowTheLastMessage() throws {
        let transcript = show([message("1", "Hi", from: "ann")])
        transcript.typing = ["Bob"]
        let row = try XCTUnwrap(transcript.typingRow)
        XCTAssertEqual(text(row.label), "Bob is typing\u{2026}")
        update(transcript, [message("1", "Hi", from: "ann"), message("2", "Yes", from: "me")])
        XCTAssertEqual(gtk_widget_get_prev_sibling(row.widget), transcript.rows[1].widget)
        transcript.typing = ["Bob", "Ann Lee"]
        XCTAssertTrue(transcript.typingRow === row)
        XCTAssertEqual(text(row.label), "Bob and Ann Lee are typing\u{2026}")
        transcript.typing = [nil]
        XCTAssertEqual(gtk_widget_get_visible(row.label), 0)
        transcript.typing = []
        XCTAssertNil(transcript.typingRow)
        XCTAssertNil(gtk_widget_get_next_sibling(transcript.rows[1].widget))
    }

    private func many(_ name: String, _ count: Int = 40) -> [ChatItem] {
        (0..<count).map { message("\(name)\($0)", $0 % 5 == 0 ? long : "Message \($0)", from: $0 % 3 == 0 ? "me" : "ann", at: nil) }
    }

    /// Where the row of an item is in the window.
    private func top(_ transcript: ChatGtkTranscript, _ id: String) throws -> Double {
        let row = try XCTUnwrap(transcript.rows.first { $0.item.id == id })
        return try frame(row.widget, in: transcript.widget).top
    }

    func testEarlierMessagesDoNotMoveWhatTheReaderSees() throws {
        for value in [0.0, 150, 900] {
            let transcript = show(many("new"))
            XCTAssertFalse(transcript.isNearTop, "it opens at its end")
            gtk_adjustment_set_value(transcript.adjustment, value)
            pump()
            XCTAssertEqual(transcript.isNearTop, value <= 200)
            let seen = try XCTUnwrap(transcript.rows.first { try! frame($0.widget, in: transcript.widget).bottom > 0 }).item.id
            var before = try top(transcript, seen)
            transcript.isLoadingEarlier = true
            pump()
            if value == 0 {
                XCTAssertGreaterThan(try top(transcript, seen), before + 15, "the reader sees that something loads")
                XCTAssertEqual(gtk_adjustment_get_value(transcript.adjustment), 0)
                before = try top(transcript, seen)
            }
            XCTAssertEqual(try top(transcript, seen), before, accuracy: 1, "at \(value)")
            XCTAssertEqual(gtk_widget_get_next_sibling(transcript.loadingRow), transcript.rows[0].widget)

            update(transcript, many("old") + many("new"))
            transcript.isLoadingEarlier = false
            pump(300)
            XCTAssertEqual(try top(transcript, seen), before, accuracy: 1, "at \(value)")
            XCTAssertFalse(transcript.isNearTop)
            XCTAssertFalse(transcript.isFollowing)

            // The reader is free again.
            let place = gtk_adjustment_get_value(transcript.adjustment)
            gtk_adjustment_set_value(transcript.adjustment, place - 50)
            pump()
            XCTAssertEqual(gtk_adjustment_get_value(transcript.adjustment), place - 50, accuracy: 0.5)
        }
    }

    func testEarlierMessagesComeWhileTheEndIsFollowed() {
        let transcript = show(many("new"))
        update(transcript, many("old") + many("new"))
        pump(300)
        XCTAssertTrue(transcript.isFollowing)
        let adjustment = transcript.adjustment
        XCTAssertEqual(gtk_adjustment_get_value(adjustment), gtk_adjustment_get_upper(adjustment) - gtk_adjustment_get_page_size(adjustment), accuracy: 1)
    }

    func testTheViewAsksForEarlierMessagesAtTheBeginning() async throws {
        ChatTransportRegistry.shared.register("resend-test") { _, _ in ResendTransport() }
        ResendTransport.asked = []
        let list = try many("new").map { String(decoding: try JSONEncoder().encode($0), as: UTF8.self) }.joined(separator: ",")
        let host = Host("{\"version\": 2, \"items\": [\(list)]}")
        let view = ChatGtkView(configuration: configuration(readOnly: false), logger: SilentLogger(), contentSource: host)
        let window = gtk_window_new()!
        gtk_window_set_default_size(window.cast(to: GtkWindow.self), 500, 500)
        gtk_window_set_child(window.cast(to: GtkWindow.self), Widget(view.widget))
        gtk_window_present(window.cast(to: GtkWindow.self))
        windows.append(window)
        func settle() async throws {
            for _ in 0..<8 {
                pump(20)
                try await Task.sleep(for: .milliseconds(5))
            }
        }
        try await settle()
        view.store.route(.connectionStateChanged(.connected))
        try await settle()
        XCTAssertEqual(ResendTransport.asked, [])
        gtk_adjustment_set_value(view.transcript.adjustment, 40)
        try await settle()
        XCTAssertEqual(ResendTransport.asked, ["new0"])
        XCTAssertTrue(view.transcript.isLoadingEarlier)
        view.store.route(.historyPage(items: many("old"), hasMore: true))
        try await settle()
        XCTAssertFalse(view.transcript.isLoadingEarlier)
        XCTAssertEqual(view.transcript.rows.count, 80)
        XCTAssertEqual(ResendTransport.asked, ["new0"], "one page for one time at the beginning")
        gtk_adjustment_set_value(view.transcript.adjustment, 0)
        try await settle()
        XCTAssertEqual(ResendTransport.asked, ["new0", "old0"])

        view.store.route(.typingChanged(isTyping: true, senderID: "ann", senderName: "Ann Lee"))
        try await settle()
        XCTAssertEqual(view.transcript.typing, ["Ann Lee"])
        withExtendedLifetime(host) {}
    }

    // MARK: - Rows

    func testAgentsWorkIsNotShownAndNoticesAreInTheMiddle() {
        let transcript = show([.thought(ChatMessage(id: "t", role: .agent, text: "hm", isStreaming: false)), .system(id: "s", text: "Ann has joined"),
                               message("1", "Hi", from: "ann")])
        XCTAssertEqual(transcript.rows.map(\.item.id), ["s", "1"])
        XCTAssertNil(transcript.rows[0].bubble)
        XCTAssertNotNil(transcript.rows[0].placed)
    }

    func testTheViewDrawsWhatItsConfigurationSays() async throws {
        ChatTransportRegistry.shared.register("resend-test") { _, _ in ResendTransport() }
        ResendTransport.resent = []
        let items = [message("1", "Hi", from: "ann"), message("2", "Yes", from: "me", status: .failed)]
        let list = try items.map { String(decoding: try JSONEncoder().encode($0), as: UTF8.self) }.joined(separator: ",")
        let host = Host("{\"version\": 2, \"items\": [\(list)]}")
        let view = ChatGtkView(configuration: configuration(readOnly: false), logger: SilentLogger(), contentSource: host)
        let window = gtk_window_new()!
        gtk_window_set_child(window.cast(to: GtkWindow.self), Widget(view.widget))
        gtk_window_present(window.cast(to: GtkWindow.self))
        windows.append(window)
        pump(300)
        XCTAssertEqual(view.transcript.rows.map { $0.bubble != nil }, [true, true])
        view.store.route(.participantsChanged(people))
        pump()
        XCTAssertEqual(text(view.transcript.rows[0].bubble?.name), "Ann Lee", "the names come later")

        click(try XCTUnwrap(view.transcript.rows[1].bubble?.delivery))
        for _ in 0..<5 {
            pump(15)
            try await Task.sleep(for: .milliseconds(5))   // the store sends in a task
        }
        XCTAssertEqual(ResendTransport.resent, ["2"])
        XCTAssertEqual(text(view.transcript.rows[1].bubble?.delivery), "Sending\u{2026}")

        view.configuration = configuration(["alignment": "single"], readOnly: false)
        XCTAssertTrue(view.transcript.rows.isEmpty, "the rows are made once, from the next entries")
        pump()
        XCTAssertEqual(view.transcript.rows.map { $0.card != nil }, [true, true])
        view.configuration = configuration(readOnly: false)
        pump()
        XCTAssertEqual(view.transcript.rows.map { $0.bubble != nil }, [true, true])
        withExtendedLifetime(host) {}
    }

    func testALongConversationIsWorkedOutFast() {
        let items = (0..<2000).map { message("\($0)", "Text", from: $0 % 3 == 0 ? "me" : "ann", at: "2026-07-\(10 + $0 / 200)T15:00:00Z") }
        let start = g_get_monotonic_time()
        XCTAssertEqual(ChatGtkPlace.entries(items, people, configuration()).count, 2000)
        let milliseconds = Double(g_get_monotonic_time() - start) / 1000
        print("2000 places: \(milliseconds) ms")
        XCTAssertLessThan(milliseconds, 200)
    }
}
