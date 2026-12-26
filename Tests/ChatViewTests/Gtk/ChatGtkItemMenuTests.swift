// Tests/ChatViewTests/Gtk/ChatGtkItemMenuTests.swift
//
// What a user does with a message in a chat between people: the menu, reactions, replies, editing and deleting.

import CChatViewGtk
import FoundationEssentials
import XCTest
@_spi(ChatViewHost) @testable import ChatView

private struct SilentLogger: ChatLogger {
    func log(_ message: String, _ level: ChatLogLevel) {}
}

private final class MenuTransport: ChatTransport, @unchecked Sendable {
    @MainActor static var sent: [String] = []
    @MainActor static var capabilities = ChatTransportCapabilities()
    let capabilities: ChatTransportCapabilities
    let events = AsyncStream<ChatEvent> { _ in }
    @MainActor init() { capabilities = Self.capabilities }
    func start() async {}
    func stop() async {}
    func send(_ command: ChatCommand) async {
        let text: String? = switch command {
        case .toggleReaction(let id, let emoji, let adds): "\(adds ? "add" : "remove") \(emoji) \(id)"
        case .sendMessage(let text, let id, _): "send \(text) to \(id ?? "nobody")"
        case .prompt(let text): "send \(text)"
        case .editMessage(let id, let text): "edit \(id): \(text)"
        case .deleteMessage(let id): "delete \(id)"
        default: nil
        }
        if let text {
            await MainActor.run { Self.sent.append(text) }
        }
    }
}

@MainActor
private final class Host: ChatContentSource {
    private let transcript: String
    init(_ items: [ChatItem]) throws {
        let list = try items.map { String(decoding: try JSONEncoder().encode($0), as: UTF8.self) }.joined(separator: ",")
        transcript = "{\"version\": 2, \"items\": [\(list)]}"
    }
    func observeChatContent(_ handler: @escaping (Any?) -> Void) -> ChatObservation {
        handler(transcript)
        return ChatObservation {}
    }
    func observeChatConfig(_ handler: @escaping (Any?) -> Void) -> ChatObservation {
        handler(["protocol": "menu-test", "transport": [:] as [String: Any]] as [String: Any])
        return ChatObservation {}
    }
}

@MainActor
final class ChatGtkItemMenuTests: XCTestCase {
    private typealias Widget = UnsafeMutablePointer<GtkWidget>

    private var windows: [Widget] = []
    private var hosts: [Host] = []

    override func setUp() async throws {
        try XCTSkipUnless(gtkDisplay(), "needs a display")
        MenuTransport.sent = []
        MenuTransport.capabilities = ChatTransportCapabilities(reactions: true, editing: true, deletion: true, replies: true)
    }

    override func tearDown() async throws {
        for window in windows {
            gtk_window_destroy(window.cast(to: GtkWindow.self))
        }
        (windows, hosts) = ([], [])
        if gtkDisplay() {
            pump(20)
        }
    }

    // MARK: - Help

    private func pump(_ milliseconds: Int) {
        let end = g_get_monotonic_time() + gint64(milliseconds) * 1000
        while g_get_monotonic_time() < end {
            if g_main_context_iteration(nil, 0) == 0 {
                g_usleep(500)
            }
        }
    }

    /// The store sends in tasks.
    private func settle() async throws {
        for _ in 0..<8 {
            pump(20)
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    private func message(_ id: String, _ text: String, from sender: String, reactions: [Reaction]? = nil) -> ChatItem {
        .message(ChatMessage(id: id, role: sender == "me" ? .local : .remote, text: text, isStreaming: false, senderID: sender,
                             reactions: reactions))
    }

    private var items: [ChatItem] {
        [message("1", "One\nmore", from: "ann", reactions: [Reaction(emoji: "\u{1F602}", count: 1, mine: true)]), message("2", "Two", from: "me"),
         .file(ChatFile(id: "f", role: .remote, senderID: "ann", name: "notes.txt", sizeBytes: 10))]
    }

    private func show(_ items: [ChatItem]? = nil, features: [String: Any] = ["reactions": true, "editing": true, "deletion": true, "replies": true],
                      settings: [String: Any] = [:]) async throws -> ChatGtkView {
        ChatTransportRegistry.shared.register("menu-test") { _, _ in MainActor.assumeIsolated { MenuTransport() } }
        let host = try Host(items ?? self.items)
        hosts.append(host)
        let dictionary: [String: Any] = ["features": features, "appearance": ["alignment": "dual"]]
        let view = ChatGtkView(configuration: ChatConfiguration(dictionary: dictionary.merging(settings) { $1 }, logger: SilentLogger()),
                               logger: SilentLogger(), contentSource: host)
        let window = gtk_window_new()!
        gtk_window_set_default_size(window.cast(to: GtkWindow.self), 500, 500)
        gtk_window_set_child(window.cast(to: GtkWindow.self), Widget(view.widget))
        gtk_window_present(window.cast(to: GtkWindow.self))
        windows.append(window)
        try await settle()
        view.store.route(.participantsChanged([Participant(id: "ann", name: "Ann Lee"), Participant(id: "me", name: "Me", isSelf: true)]))
        try await settle()
        return view
    }

    private func openMenu(_ view: ChatGtkView, _ id: String) throws -> Bool {
        let row = try XCTUnwrap(view.transcript.rows.first { $0.item.id == id })
        var middle = graphene_point_t()
        var start = graphene_point_t(x: 12, y: 12)
        let box = try XCTUnwrap(row.bubble).box
        XCTAssertNotEqual(gtk_widget_compute_point(box, view.transcript.widget, &start, &middle), 0)
        return view.transcript.openMenu(atX: Double(middle.x), Double(middle.y), isPoint: true)
    }

    private func choose(_ choice: ChatGtkItemMenu.Choice, _ view: ChatGtkView) async throws {
        let popover = try XCTUnwrap(view.menu.shown?.popover)
        XCTAssertNotEqual(gtk_widget_activate_action_variant(popover, "item.choose", g_variant_new_string(choice.rawValue)), 0)
        gtk_popover_popdown(popover.cast(to: GtkPopover.self))
        try await settle()
        XCTAssertNil(view.menu.shown)
    }

    private func text(_ widget: Widget) -> String {
        String(cString: gtk_label_get_text(OpaquePointer(widget)))
    }

    private func hasFocus(_ widget: Widget) -> Bool {
        gtk_widget_is_focus(widget) != 0
    }

    // MARK: - The menu

    func testEachItemHasWhatIsPossibleWithIt() async throws {
        let view = try await show()
        XCTAssertEqual(view.menu.entries("1").choices, [.reply, .copy])
        XCTAssertEqual(view.menu.entries("2").choices, [.reply, .edit, .copy, .delete])
        XCTAssertEqual(view.menu.entries("f").choices, [.reply])
        XCTAssertEqual(view.menu.entries("1").ownReactions, ["\u{1F602}"])
        XCTAssertTrue(view.menu.entries("gone").isEmpty)

        view.store.route(.messageDeleted(itemID: "2"))
        try await settle()
        XCTAssertFalse(try openMenu(view, "2"))
        view.configuration = ChatConfiguration(dictionary: ["appearance": ["alignment": "dual"], "input": ["enabled": false]], logger: SilentLogger())
        XCTAssertEqual(view.menu.entries("1").choices, [.copy], "no field to write in")
    }

    func testWhatTheServerOrTheDocumentCannotDoIsNotThere() async throws {
        let plain = try await show(features: [:])
        XCTAssertEqual(plain.menu.entries("2"), .init(choices: [.copy]))
        XCTAssertFalse(try openMenu(plain, "f"), "nothing to do with a file")
        MenuTransport.capabilities = ChatTransportCapabilities()
        let other = try await show()
        XCTAssertEqual(other.menu.entries("2"), .init(choices: [.copy]))
        let viewer = try await show(settings: ["readOnly": true])
        XCTAssertEqual(viewer.menu.entries("2"), .init(choices: [.copy]))
    }

    func testTheMenuOpensFromTheKeyboard() async throws {
        let view = try await show()
        XCTAssertFalse(view.transcript.openMenuOfFocus())
        let message = try XCTUnwrap(view.transcript.rows[0].bubble?.markdown?.body)
        gtk_widget_grab_focus(Widget(message.widget))
        XCTAssertTrue(view.transcript.openMenuOfFocus())
        XCTAssertEqual(view.menu.shown?.id, "1")
        // A file has no text to go to with Tab.
        let file = try XCTUnwrap(view.transcript.rows[2].bubble?.box)
        XCTAssertNotEqual(gtk_widget_grab_focus(file), 0)
        XCTAssertTrue(view.transcript.openMenuOfFocus())
        XCTAssertEqual(view.menu.shown?.id, "f")
        let plain = try await show(features: [:])
        XCTAssertEqual(gtk_widget_get_focusable(try XCTUnwrap(plain.transcript.rows[2].bubble).box), 0)
    }

    func testTheKeyboardGoesBackWhenTheMenuCloses() async throws {
        let view = try await show()
        let message = Widget(try XCTUnwrap(view.transcript.rows[0].bubble?.markdown?.body).widget)
        gtk_widget_grab_focus(message)
        XCTAssertTrue(view.transcript.openMenuOfFocus())
        try await settle()
        XCTAssertFalse(hasFocus(message))
        gtk_popover_popdown(try XCTUnwrap(view.menu.shown?.popover).cast(to: GtkPopover.self))
        try await settle()
        XCTAssertTrue(hasFocus(message))
        XCTAssertTrue(view.transcript.openMenuOfFocus())
        try await settle()
        try await choose(.copy, view)
        XCTAssertTrue(hasFocus(message))

        // GTK gave it to the first message, and scrolled to the beginning.
        let many = (0..<60).map { self.message("m\($0)", "Message \($0)", from: $0 % 2 == 0 ? "ann" : "me") }
        let long = try await show(many)
        let composer = try XCTUnwrap(long.composer)
        gtk_widget_grab_focus(composer.field)
        try await settle()
        let end = gtk_adjustment_get_value(long.transcript.adjustment)
        XCTAssertGreaterThan(end, 500)
        XCTAssertTrue(try openMenu(long, "m58"))
        try await settle()
        click(try XCTUnwrap(long.menu.shown).reactions[0])
        try await settle()
        XCTAssertTrue(hasFocus(composer.field))
        XCTAssertEqual(gtk_adjustment_get_value(long.transcript.adjustment), end)
    }

    func testAReactionOfTheMenu() async throws {
        let view = try await show()
        XCTAssertTrue(try openMenu(view, "1"))
        var buttons = try XCTUnwrap(view.menu.shown).reactions
        XCTAssertEqual(buttons.count, 6)
        click(buttons[0])
        try await settle()
        XCTAssertNil(view.menu.shown)
        XCTAssertTrue(try openMenu(view, "1"))
        buttons = try XCTUnwrap(view.menu.shown).reactions
        XCTAssertNotEqual(gtk_widget_has_css_class(buttons[2], ChatGtkStyle.ownReaction), 0)
        click(buttons[2])
        try await settle()
        XCTAssertEqual(MenuTransport.sent, ["add \u{1F44D} 1", "remove \u{1F602} 1"])
    }

    func testTheMenuClosesWhenItsMessageIsDeleted() async throws {
        let view = try await show()
        XCTAssertTrue(try openMenu(view, "2"))
        view.store.route(.messageDeleted(itemID: "1"))
        view.store.route(.reactionsChanged(itemID: "2", reactions: [Reaction(emoji: "\u{1F44D}", count: 1, mine: false)]))
        try await settle()
        XCTAssertNotNil(view.menu.shown)
        view.store.route(.messageDeleted(itemID: "2"))
        try await settle()
        XCTAssertNil(view.menu.shown)
    }

    func testTheViewGoesWhileItsMenuIsOpen() async throws {
        var view: ChatGtkView? = try await show()
        XCTAssertTrue(try openMenu(XCTUnwrap(view), "2"))
        pump(50)
        weak let gone = view
        view = nil
        XCTAssertNil(gone)
        pump(50)
        view = try await show()
        XCTAssertTrue(try openMenu(XCTUnwrap(view), "2"))
        gtk_window_destroy(windows.removeLast().cast(to: GtkWindow.self))
        pump(50)
        view = nil
        pump(50)
    }

    func testCopyTakesTheMessageOrWhatIsSelected() async throws {
        let view = try await show()
        func copied() -> String? {
            final class Text { var text: String?; var isDone = false }
            let box = Text()
            gdk_clipboard_read_text_async(gtk_widget_get_clipboard(view.transcript.widget), nil, { source, result, data in
                let box = Unmanaged<Text>.fromOpaque(data!).takeRetainedValue()
                if let read = gdk_clipboard_read_text_finish(OpaquePointer(source), result, nil) {
                    box.text = String(cString: read)
                    g_free(read)
                }
                box.isDone = true
            }, Unmanaged.passRetained(box).toOpaque())
            for _ in 0..<50 where !box.isDone {
                pump(20)
            }
            return box.text
        }
        XCTAssertTrue(try openMenu(view, "1"))
        try await choose(.copy, view)
        XCTAssertEqual(copied(), "One\nmore")
        let body = try XCTUnwrap(view.transcript.rows[0].bubble?.markdown?.body)
        let buffer = gtk_text_view_get_buffer(Widget(body.widget).cast(to: GtkTextView.self))!
        var (start, end) = (GtkTextIter(), GtkTextIter())
        gtk_text_buffer_get_iter_at_offset(buffer, &start, 0)
        gtk_text_buffer_get_iter_at_offset(buffer, &end, 2)
        gtk_text_buffer_select_range(buffer, &start, &end)
        XCTAssertTrue(try openMenu(view, "1"))
        try await choose(.copy, view)
        XCTAssertEqual(copied(), "On")
    }

    func testDeleteAsksFirst() async throws {
        let view = try await show()
        var answers: [@MainActor () -> Void] = []
        view.askToDelete = { answers.append($0) }
        XCTAssertTrue(try openMenu(view, "2"))
        try await choose(.delete, view)
        XCTAssertEqual(MenuTransport.sent, [])
        try XCTUnwrap(answers.first)()
        try await settle()
        XCTAssertEqual(MenuTransport.sent, ["delete 2"])

        // Deleted while the question was open.
        XCTAssertTrue(try openMenu(view, "2"))
        try await choose(.delete, view)
        view.store.route(.messageDeleted(itemID: "2"))
        try await settle()
        try XCTUnwrap(answers.last)()
        try await settle()
        XCTAssertEqual(MenuTransport.sent, ["delete 2"])
    }

    func testTheQuestion() async throws {
        let view = try await show()
        let chat = Widget(view.widget)
        var answers = 0
        func ask() -> ChatGtkQuestion { ChatGtkQuestion.ask("Delete this message?", action: "Delete", over: chat) { answers += 1 } }
        func isOpen(_ question: ChatGtkQuestion) -> Bool {
            let list = gtk_window_list_toplevels()
            defer { g_list_free(list) }
            return g_list_find(list, question.window) != nil
        }
        let first = ask()
        try await settle()
        XCTAssertEqual(gtk_window_get_transient_for(first.window.cast(to: GtkWindow.self)), windows[0].cast(to: GtkWindow.self))
        XCTAssertNotEqual(gtk_window_get_modal(first.window.cast(to: GtkWindow.self)), 0)
        XCTAssertTrue(hasFocus(first.no))
        click(first.no)
        XCTAssertFalse(isOpen(first))
        XCTAssertEqual(answers, 0)
        let second = ask()
        try await settle()
        click(second.yes)
        XCTAssertFalse(isOpen(second))
        XCTAssertEqual(answers, 1)
        // It goes with the chat's window.
        let third = ask()
        try await settle()
        gtk_window_destroy(windows.removeLast().cast(to: GtkWindow.self))
        try await settle()
        XCTAssertFalse(isOpen(third))
        XCTAssertEqual(answers, 1)
    }

    // MARK: - Replies

    func testAReply() async throws {
        let view = try await show()
        let composer = try XCTUnwrap(view.composer)
        XCTAssertEqual(gtk_widget_get_visible(composer.bar.widget), 0)
        view.store.draft = "Yes"
        XCTAssertTrue(try openMenu(view, "1"))
        try await choose(.reply, view)
        XCTAssertNotEqual(gtk_widget_get_visible(composer.bar.widget), 0)
        XCTAssertEqual(text(composer.bar.title), "Replying to Ann Lee")
        XCTAssertEqual(text(composer.bar.detail), "One more")
        XCTAssertTrue(hasFocus(composer.field))
        click(composer.sendButton)
        try await settle()
        XCTAssertEqual(MenuTransport.sent, ["send Yes to 1"])
        XCTAssertEqual(gtk_widget_get_visible(composer.bar.widget), 0)
        XCTAssertEqual(view.transcript.rows.last?.bubble?.quote?.reply.itemID, "1")

        // Without a text there is nothing to send, and the reply waits.
        XCTAssertTrue(try openMenu(view, "f"))
        try await choose(.reply, view)
        XCTAssertEqual(text(composer.bar.detail), "notes.txt")
        composer.returnPressed(GdkModifierType(rawValue: 0), event: nil)
        XCTAssertNotNil(composer.task)
        view.store.draft = "No"
        try await settle()
        XCTAssertTrue(composer.escapePressed())
        XCTAssertNil(composer.task)
        XCTAssertEqual(view.store.draft, "No")
        XCTAssertFalse(composer.escapePressed(at: g_get_monotonic_time() + 2_000_000), "left to the window")
    }

    func testAReplyEndsWithItsMessage() async throws {
        let view = try await show()
        let composer = try XCTUnwrap(view.composer)
        XCTAssertTrue(try openMenu(view, "1"))
        try await choose(.reply, view)
        view.store.route(.messageDeleted(itemID: "2"))
        try await settle()
        XCTAssertNotNil(composer.task)
        view.store.route(.messageDeleted(itemID: "1"))
        try await settle()
        XCTAssertNil(composer.task)
        XCTAssertEqual(gtk_widget_get_visible(composer.bar.widget), 0)
    }

    // MARK: - Editing

    func testAnEdit() async throws {
        let view = try await show()
        let composer = try XCTUnwrap(view.composer)
        view.store.draft = "Not yet"
        try await settle()
        XCTAssertTrue(try openMenu(view, "2"))
        try await choose(.edit, view)
        XCTAssertEqual(text(composer.bar.title), "Editing message")
        XCTAssertEqual(gtk_widget_get_visible(composer.bar.detail), 0)
        XCTAssertTrue(hasFocus(composer.field))
        XCTAssertEqual(view.store.draft, "Two")
        click(composer.sendButton)
        try await settle()
        XCTAssertEqual(MenuTransport.sent, [], "it is the same text")
        XCTAssertEqual(view.store.draft, "Not yet")

        XCTAssertTrue(try openMenu(view, "2"))
        try await choose(.edit, view)
        view.store.draft = "Three"
        try await settle()
        click(composer.sendButton)
        try await settle()
        XCTAssertEqual(MenuTransport.sent, ["edit 2: Three"])
        XCTAssertNil(composer.task)
        XCTAssertEqual(view.store.draft, "Not yet")

        // Another one while it is edited, and then given up.
        XCTAssertTrue(try openMenu(view, "2"))
        try await choose(.edit, view)
        XCTAssertTrue(try openMenu(view, "1"))
        try await choose(.reply, view)
        XCTAssertEqual(view.store.draft, "Not yet")
        XCTAssertTrue(try openMenu(view, "2"))
        try await choose(.edit, view)
        gtk_widget_grab_focus(composer.bar.cancel)
        click(composer.bar.cancel)
        XCTAssertEqual(view.store.draft, "Not yet")
        XCTAssertTrue(hasFocus(composer.field))
    }
}
