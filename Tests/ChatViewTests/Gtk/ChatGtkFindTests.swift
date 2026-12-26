// Tests/ChatViewTests/Gtk/ChatGtkFindTests.swift
//
// The search in a conversation: the bar, the marks in each kind of row, and the way to a match.

import CChatViewGtk
import FoundationEssentials
import RichText
import XCTest
@_spi(ChatViewHost) @testable import ChatView

private struct SilentLogger: ChatLogger {
    func log(_ message: String, _ level: ChatLogLevel) {}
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
        handler(["protocol": "local", "transport": [:] as [String: Any]] as [String: Any])
        return ChatObservation {}
    }
}

@MainActor
final class ChatGtkFindTests: XCTestCase {
    private typealias Widget = UnsafeMutablePointer<GtkWidget>

    private var windows: [Widget] = []
    private var hosts: [Host] = []

    override func setUp() async throws {
        try XCTSkipUnless(gtkDisplay(), "needs a display")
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

    private func pump(_ milliseconds: Int = 120) {
        let end = g_get_monotonic_time() + gint64(milliseconds) * 1000
        while g_get_monotonic_time() < end {
            if g_main_context_iteration(nil, 0) == 0 {
                g_usleep(500)
            }
        }
    }

    private func message(_ id: String, _ text: String, role: ChatRole = .remote) -> ChatItem {
        .message(ChatMessage(id: id, role: role, text: text, isStreaming: false))
    }

    private func show(_ items: [ChatItem], alignment: String = "single", settings: [String: Any] = [:]) throws -> ChatGtkView {
        let host = try Host(items)
        hosts.append(host)
        let dictionary: [String: Any] = ["appearance": ["alignment": alignment]]
        let view = ChatGtkView(configuration: ChatConfiguration(dictionary: dictionary.merging(settings) { $1 }, logger: SilentLogger()),
                               logger: SilentLogger(), contentSource: host)
        let window = gtk_window_new()!
        gtk_window_set_default_size(window.cast(to: GtkWindow.self), 500, 500)
        gtk_window_set_child(window.cast(to: GtkWindow.self), Widget(view.widget))
        gtk_window_present(window.cast(to: GtkWindow.self))
        windows.append(window)
        pump(300)
        return view
    }

    private func text(_ widget: Widget) -> String {
        String(cString: gtk_label_get_text(OpaquePointer(widget)))
    }

    /// The marked parts of a text, the one the reader is on in brackets.
    private func marks(_ body: RichTextGtkView?) throws -> [String] {
        let buffer = gtk_text_view_get_buffer(Widget(try XCTUnwrap(body).widget).cast(to: GtkTextView.self))!
        let table = gtk_text_buffer_get_tag_table(buffer)
        var found: [(Int32, String)] = []
        for name in ["chat-found", "chat-found-current"] {
            guard let tag = gtk_text_tag_table_lookup(table, name) else {
                continue
            }
            var (start, end) = (GtkTextIter(), GtkTextIter())
            gtk_text_buffer_get_start_iter(buffer, &start)
            while gtk_text_iter_starts_tag(&start, tag) != 0 || gtk_text_iter_forward_to_tag_toggle(&start, tag) != 0 {
                guard gtk_text_iter_starts_tag(&start, tag) != 0 else {
                    continue
                }
                end = start
                gtk_text_iter_forward_to_tag_toggle(&end, tag)
                let characters = gtk_text_buffer_get_text(buffer, &start, &end, 0)!
                let part = String(cString: characters)
                g_free(characters)
                found.append((gtk_text_iter_get_offset(&start), name == "chat-found" ? part : "[\(part)]"))
                start = end
            }
        }
        return found.sorted { $0.0 < $1.0 }.map(\.1)
    }

    private func marks(_ label: Widget) -> [String] {
        guard let list = gtk_label_get_attributes(OpaquePointer(label)) else {
            return []
        }
        let bytes = Array(text(label).utf8)
        let all = pango_attr_list_get_attributes(list)
        defer { g_slist_free_full(all) { pango_attribute_destroy($0?.assumingMemoryBound(to: PangoAttribute.self)) } }
        var parts: [String] = []
        var next = all
        while let one = next {
            let made = one.pointee.data.assumingMemoryBound(to: PangoAttribute.self)
            if pango_attribute_as_color(made) != nil {
                parts.append(String(decoding: bytes[Int(made.pointee.start_index)..<Int(made.pointee.end_index)], as: UTF8.self))
            }
            next = one.pointee.next
        }
        return parts
    }

    /// Whether a row's match is in sight.
    private func isInSight(_ view: ChatGtkView) throws -> Bool {
        let hit = try XCTUnwrap(view.store.find.current)
        let row = try XCTUnwrap(view.transcript.rows.first { $0.item.id == hit.itemID })
        let place = row.place(of: hit.field)
        var (from, to) = (graphene_point_t(x: 0, y: Float(place.top)), graphene_point_t())
        XCTAssertNotEqual(gtk_widget_compute_point(place.widget, view.transcript.widget, &from, &to), 0)
        return to.y >= 0 && Double(to.y) + place.height <= Double(gtk_widget_get_height(view.transcript.widget))
    }

    private func pressReturn(in field: Widget) {
        var value = GValue()
        g_value_init(&value, gtk_search_entry_get_type())
        g_value_set_object(&value, field)
        g_signal_emitv(&value, g_signal_lookup("activate", gtk_search_entry_get_type()), 0, nil)
        g_value_unset(&value)
    }

    /// Runs the view's shortcut for `keys` as a key press would, and says whether it was used.
    private func press(_ keys: String, in view: ChatGtkView) throws -> Bool {
        let widget = Widget(view.widget)
        let controllers = try XCTUnwrap(gtk_widget_observe_controllers(widget))
        defer { g_object_unref(UnsafeMutableRawPointer(controllers)) }
        for index in 0..<g_list_model_get_n_items(controllers) {
            let item = try XCTUnwrap(g_list_model_get_item(controllers, index))
            defer { g_object_unref(item) }
            guard g_type_check_instance_is_a(item.assumingMemoryBound(to: GTypeInstance.self), gtk_shortcut_controller_get_type()) != 0 else {
                continue
            }
            let shortcuts = OpaquePointer(item)
            for place in 0..<g_list_model_get_n_items(shortcuts) {
                let shortcut = try XCTUnwrap(g_list_model_get_item(shortcuts, place))
                defer { g_object_unref(shortcut) }
                let trigger = try XCTUnwrap(gtk_shortcut_trigger_to_string(gtk_shortcut_get_trigger(OpaquePointer(shortcut))))
                defer { g_free(trigger) }
                if String(cString: trigger) == keys {
                    return gtk_shortcut_action_activate(gtk_shortcut_get_action(OpaquePointer(shortcut)), GTK_SHORTCUT_ACTION_EXCLUSIVE, widget, nil) != 0
                }
            }
        }
        XCTFail("no shortcut \(keys)")
        return false
    }

    // MARK: - Marks

    func testEachKindOfRowIsMarked() throws {
        let call = ToolCallModel(id: "t", title: "Look for\nthe w\u{F6}rd", kind: .search, status: .completed, contentText: "", rawInput: "a word", rawOutput: "word, word")
        let view = try show([message("1", "A **wo**rd and a w\u{F6}rd"), .system(id: "s", text: "\u{E9} word"), .error(id: "e", text: "No word"),
                             .thought(ChatMessage(id: "h", role: .agent, text: "The word", isStreaming: false)), .toolCall(call),
                             .file(ChatFile(id: "f", role: .remote, name: "word.txt"))])
        view.store.setFindScope(.all)
        view.store.setFindQuery("word")
        pump()
        let rows = view.transcript.rows
        XCTAssertEqual(try marks(rows[0].card?.body), ["[word]", "w\u{F6}rd"])
        XCTAssertEqual(rows[1].label.map(marks), ["word"])
        XCTAssertEqual(rows[2].label.map(marks), ["word"])
        XCTAssertEqual(rows[3].thoughtCard?.disclosure.isOpen, false)
        XCTAssertEqual(rows[5].label.map(marks), ["word"])
        XCTAssertEqual(rows[4].toolCard.map { marks($0.title) }, ["w\u{F6}rd"])
        XCTAssertEqual(rows[4].toolCard?.isOpen, false)

        // A folded part opens when the reader comes to it.
        while view.store.find.current?.itemID != "h" {
            view.store.findNext()
        }
        pump()
        XCTAssertEqual(try marks(rows[3].thoughtCard?.markdown?.body), ["[word]"])
        view.store.findNext()
        pump()
        XCTAssertEqual(rows[4].toolCard?.isOpen, false, "the title is in sight")
        view.store.findNext()
        view.store.findNext()
        pump()
        XCTAssertEqual(rows[4].toolCard?.isOpen, true)
        XCTAssertEqual(try rows[4].toolCard?.texts.map { try marks($0.view) }, [["word"], ["[word]", "word"]])
        XCTAssertTrue(try isInSight(view))

        view.store.dismissFind()
        pump()
        XCTAssertEqual(try marks(rows[0].card?.body), [])
        XCTAssertEqual(rows[1].label.map(marks), [])
        XCTAssertEqual(try rows[4].toolCard?.texts.map { try marks($0.view) }, [[], []])
    }

    func testBubblesAreMarked() throws {
        let image = ChatImage(url: URL(string: "https://example.invalid/a.png")!, alt: "")
        let view = try show([message("1", "A word"), .file(ChatFile(id: "f", role: .remote, name: "word.txt", caption: "The word")),
                             .image(ChatImageItem(id: "p", role: .remote, image: image, caption: "Word"))], alignment: "dual", settings: ["remoteImages": "never"])
        view.store.setFindQuery("word")
        pump()
        let bubbles = view.transcript.rows.compactMap(\.bubble)
        XCTAssertEqual(try bubbles.map { try marks($0.markdown?.body) }, [["[word]"], ["word"], ["Word"]])
        XCTAssertEqual(bubbles[1].file.map { marks($0.name) }, ["word"])
    }

    func testANewTextIsMarkedAnew() throws {
        let view = try show([message("1", "A word", role: .agent)])
        view.store.setFindQuery("word")
        pump()
        view.store.route(.messageReceived(ChatMessage(id: "1", role: .agent, text: "Another word here", isStreaming: false)))
        view.store.route(.messageReceived(ChatMessage(id: "2", role: .agent, text: "word", isStreaming: false)))
        pump()
        XCTAssertEqual(try marks(view.transcript.rows[0].card?.body).count, 1)
        XCTAssertEqual(try marks(view.transcript.rows[1].card?.body).count, 1)
    }

    // MARK: - The way to a match

    func testAMatchComesIntoSight() throws {
        let long = (0..<200).map { $0 == 150 ? "Paragraph with the needle." : "Paragraph \($0)." }.joined(separator: "\n\n")
        let view = try show([message("1", "A needle")] + (0..<30).map { message("m\($0)", "Text \($0)\n\nMore") } + [message("long", long), message("end", "The end")])
        XCTAssertTrue(view.transcript.isFollowing)
        view.store.setFindQuery("needle")
        pump(300)
        XCTAssertTrue(try isInSight(view))
        XCTAssertFalse(view.transcript.isFollowing)
        view.store.findNext()
        pump(300)
        XCTAssertEqual(view.store.find.current?.itemID, "long")
        XCTAssertTrue(try isInSight(view), "deep in a long message")
        // What is in sight does not move.
        let place = gtk_adjustment_get_value(view.transcript.adjustment)
        view.store.setFindQuery("the needle")
        pump(300)
        XCTAssertEqual(gtk_adjustment_get_value(view.transcript.adjustment), place)
        // The reader can go on.
        gtk_adjustment_set_value(view.transcript.adjustment, 0)
        view.store.route(.messageReceived(ChatMessage(id: "new", role: .remote, text: "New", isStreaming: false)))
        pump(300)
        XCTAssertEqual(gtk_adjustment_get_value(view.transcript.adjustment), 0)
    }

    func testAMatchAtTheEndLeavesTheEndFollowed() throws {
        let view = try show((0..<30).map { message("m\($0)", "Text \($0)\n\nMore") } + [message("end", "The needle")])
        view.store.setFindQuery("needle")
        pump(200)
        XCTAssertTrue(view.transcript.isFollowing)
        // Higher than what counts as near the end, while the place of the match is still looked after.
        view.store.route(.messageReceived(ChatMessage(id: "new", role: .remote, text: "New\n\nand\n\nhigh", isStreaming: false)))
        pump(300)
        XCTAssertTrue(view.transcript.isFollowing)
        XCTAssertTrue(try isInSight(view))
    }

    // MARK: - The bar

    func testTheBar() throws {
        let view = try show([message("1", "One word"), message("2", "Two words"), message("3", "Three")])
        let bar = view.findBar
        XCTAssertEqual(gtk_search_bar_get_search_mode(OpaquePointer(bar.widget)), 0)
        view.store.presentFind()
        pump(400)
        XCTAssertNotEqual(gtk_search_bar_get_search_mode(OpaquePointer(bar.widget)), 0)
        XCTAssertNotNil(gtk_widget_get_focus_child(bar.field), "the keyboard is in the field")
        gtk_editable_set_text(OpaquePointer(bar.field), "word")
        pump(400)
        XCTAssertEqual(text(bar.count), "1 of 2")
        click(bar.next)
        pump()
        XCTAssertEqual(text(bar.count), "2 of 2")
        pressReturn(in: bar.field)
        pump()
        XCTAssertEqual(text(bar.count), "1 of 2")
        let words = try XCTUnwrap(bar.checks.first { if case .option(\.wholeWord) = $0.choice { true } else { false } }).button
        gtk_check_button_set_active(words.cast(to: GtkCheckButton.self), 1)
        pump()
        XCTAssertEqual(text(bar.count), "1 of 1")
        gtk_editable_set_text(OpaquePointer(bar.field), "nothing")
        pump(400)
        XCTAssertEqual(text(bar.count), "No matches")
        XCTAssertEqual(gtk_widget_get_sensitive(bar.next), 0)

        gtk_search_bar_set_search_mode(OpaquePointer(bar.widget), 0)
        pump(400)
        XCTAssertFalse(view.store.find.isPresented)
        XCTAssertEqual(view.store.find.query, "")
        XCTAssertNil(gtk_widget_get_focus_child(bar.field))
        view.store.presentFind()
        pump(400)
        XCTAssertEqual(String(cString: gtk_editable_get_text(OpaquePointer(bar.field))), "")
        view.store.dismissFind()
        pump(400)
        XCTAssertEqual(gtk_search_bar_get_search_mode(OpaquePointer(bar.widget)), 0)
    }

    func testTheKeys() throws {
        let view = try show([message("1", "One word"), message("2", "Two words")])
        XCTAssertFalse(try press("<Control>g", in: view), "with the bar closed it is for the window")
        XCTAssertTrue(try press("<Control>f", in: view))
        XCTAssertTrue(view.store.find.isPresented)
        view.store.setFindQuery("word")
        XCTAssertTrue(try press("<Control>g", in: view))
        XCTAssertEqual(view.store.find.currentIndex, 1)
        pump()

        let hidden = try show([message("1", "One word")], settings: ["showFindBar": false])
        XCTAssertFalse(try press("<Control>f", in: hidden))
        XCTAssertFalse(hidden.store.find.isPresented)
    }

    func testEscapeEndsAnEditFirst() throws {
        let view = try show([message("1", "One word", role: .local)], alignment: "dual")
        let composer = try XCTUnwrap(view.composer)
        XCTAssertFalse(view.escapePressed())
        view.store.setFindQuery("word")
        view.store.presentFind(focus: false)
        composer.edit(ChatMessage(id: "1", role: .local, text: "One word", isStreaming: false))
        pump()
        XCTAssertNotNil(composer.task)
        XCTAssertTrue(view.escapePressed())
        XCTAssertNil(composer.task)
        XCTAssertTrue(view.store.find.isPresented)
        pump(700)
        XCTAssertTrue(view.escapePressed())
        XCTAssertFalse(view.store.find.isPresented)
        XCTAssertEqual(view.store.find.query, "")
        pump(700)
        XCTAssertFalse(view.escapePressed(), "it is for the window then")
    }

    func testAHostsSearchLeavesTheKeyboardWhereItIs() throws {
        let view = try show([message("1", "One word")])
        gtk_widget_grab_focus(try XCTUnwrap(view.composer).field)
        view.store.setFindQuery("word")
        view.store.presentFind(focus: false)
        pump(400)
        XCTAssertNotEqual(gtk_search_bar_get_search_mode(OpaquePointer(view.findBar.widget)), 0)
        XCTAssertEqual(String(cString: gtk_editable_get_text(OpaquePointer(view.findBar.field))), "word")
        XCTAssertNotEqual(gtk_widget_is_focus(try XCTUnwrap(view.composer).field), 0)
        view.store.presentFind()
        pump()
        XCTAssertNotNil(gtk_widget_get_focus_child(view.findBar.field), "a second time, by the user")
    }
}
