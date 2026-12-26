// Tests/ChatViewTests/Gtk/ChatGtkCommandMenuTests.swift
//
// The slash commands over the composer. They need a display, and skip themselves without one.

import CChatViewGtk
import FoundationEssentials
import XCTest
@_spi(ChatViewHost) @testable import ChatView

private struct SilentLogger: ChatLogger {
    func log(_ message: String, _ level: ChatLogLevel) {}
}

@MainActor
private final class Host: ChatContentSource {
    func observeChatContent(_ handler: @escaping (Any?) -> Void) -> ChatObservation {
        handler(nil)
        return ChatObservation {}
    }

    func observeChatConfig(_ handler: @escaping (Any?) -> Void) -> ChatObservation {
        handler(["protocol": "command-test", "transport": [:] as [String: Any]] as [String: Any])
        return ChatObservation {}
    }
}

private final class SilentTransport: ChatTransport, @unchecked Sendable {
    let events = AsyncStream<ChatEvent> { _ in }
    func start() async {}
    func stop() async {}
    func send(_ command: ChatCommand) async {}
}

@MainActor
final class ChatGtkCommandMenuTests: XCTestCase {
    private typealias Widget = UnsafeMutablePointer<GtkWidget>

    private var window: Widget?
    private let host = Host()

    override func setUp() async throws {
        try XCTSkipUnless(gtkDisplay(), "needs a display")
        ChatTransportRegistry.shared.register("command-test") { _, _ in SilentTransport() }
    }

    override func tearDown() async throws {
        if let window {
            gtk_window_destroy(window.cast(to: GtkWindow.self))
            pump(20)
        }
        window = nil
    }

    // MARK: - Help

    private func pump(_ milliseconds: Int = 150) {
        let end = g_get_monotonic_time() + gint64(milliseconds) * 1000
        while g_get_monotonic_time() < end {
            if g_main_context_iteration(nil, 0) == 0 {
                g_usleep(500)
            }
        }
    }

    private func present(_ values: [String: Any] = [:], height: Int32 = 500, width: Int32 = 500) -> ChatGtkView {
        let view = ChatGtkView(configuration: ChatConfiguration(dictionary: values, logger: SilentLogger()), logger: SilentLogger(),
                               contentSource: host)
        let window = gtk_window_new()!
        gtk_window_set_default_size(window.cast(to: GtkWindow.self), width, height)
        gtk_window_set_child(window.cast(to: GtkWindow.self), Widget(view.widget))
        gtk_window_present(window.cast(to: GtkWindow.self))
        self.window = window
        pump(250)
        return view
    }

    private func children(_ widget: Widget) -> [Widget] {
        var result: [Widget] = []
        var child = gtk_widget_get_first_child(widget)
        while let current = child {
            result.append(current)
            child = gtk_widget_get_next_sibling(current)
        }
        return result
    }

    private func all(_ type: GType, in widget: Widget) -> [Widget] {
        let isOne = g_type_check_instance_is_a(UnsafeMutableRawPointer(widget).assumingMemoryBound(to: GTypeInstance.self), type) != 0
        return (isOne ? [widget] : []) + children(widget).flatMap { all(type, in: $0) }
    }

    private func isShown(_ widget: Widget) -> Bool {
        gtk_widget_get_visible(widget) != 0
    }

    private func text(_ label: Widget) -> String {
        String(cString: gtk_label_get_text(OpaquePointer(label)))
    }

    private var focus: Widget? {
        window.flatMap { gtk_window_get_focus($0.cast(to: GtkWindow.self)) }
    }

    private func isIn(_ widget: Widget?, _ parent: Widget) -> Bool {
        widget.map { $0 == parent || gtk_widget_is_ancestor($0, parent) != 0 } ?? false
    }

    // MARK: - Tests

    private func offer(_ names: String..., to view: ChatGtkView) {
        view.store.route(.commandsAvailable(names.map { SlashCommand(name: $0, description: "About \($0)") }))
    }

    private func type(_ text: String, _ view: ChatGtkView) throws {
        let buffer = gtk_text_view_get_buffer(try XCTUnwrap(view.composer).field.cast(to: GtkTextView.self))!
        gtk_text_buffer_insert_interactive_at_cursor(buffer, text, -1, 1)
        pump()
    }

    private func names(_ view: ChatGtkView) -> [String] {
        isShown(view.commands.widget) ? view.commands.rows.compactMap { all(gtk_label_get_type(), in: $0).first.map(text) } : []
    }

    func testTypingLeavesFewer() throws {
        let view = present()
        offer("review", "test", "research", to: view)
        pump()
        XCTAssertEqual(names(view), [])
        try type("/", view)
        XCTAssertEqual(names(view), ["/review", "/test", "/research"])
        XCTAssertEqual(all(gtk_label_get_type(), in: view.commands.rows[0]).map(text), ["/review", "About review"])
        XCTAssertFalse(isShown(view.commands.moreLabel))
        XCTAssertFalse(view.commands.list.isCut)
        XCTAssertGreaterThan(gtk_widget_get_height(view.commands.widget), 60, "all have room")
        try type("re", view)
        XCTAssertEqual(names(view), ["/review", "/research"])
        try type(" ", view)
        XCTAssertEqual(names(view), [])
    }

    func testFiveAreShownAndTheOthersCounted() throws {
        let view = present()
        offer("a", "b", "c", "d", "e", "f", "g", to: view)
        try type("/", view)
        XCTAssertEqual(names(view), ["/a", "/b", "/c", "/d", "/e"])
        XCTAssertTrue(isShown(view.commands.moreLabel))
        XCTAssertEqual(text(view.commands.moreLabel), "2 more\u{2026} keep typing to narrow")
        XCTAssertEqual(gtk_widget_get_next_sibling(view.commands.rows[4]), view.commands.moreLabel)
    }

    func testAChosenCommandGoesIntoTheField() throws {
        let view = present()
        offer("review", "test", to: view)
        try type("/", view)
        // With the keyboard, as Shift+Tab gets there from the field.
        gtk_widget_grab_focus(view.commands.rows[1])
        gtk_widget_activate(view.commands.rows[1])
        pump(400)
        XCTAssertEqual(view.store.draft, "/test ")
        XCTAssertEqual(names(view), [])
        let field = try XCTUnwrap(view.composer).field
        XCTAssertEqual(focus, field)
        try type("all", view)
        XCTAssertEqual(view.store.draft, "/test all", "the cursor is at its end")
    }

    func testAFieldThatTakesNoTextTakesNoCommand() throws {
        let view = present()
        offer("review", to: view)
        try type("/", view)
        XCTAssertEqual(names(view), ["/review"])
        view.store.route(.permissionRequest(PermissionRequest(id: "p", toolCallID: nil, title: "May I?", options: [])))
        pump()
        XCTAssertEqual(names(view), [])
        view.store.respondToPermission("p", optionID: nil)
        pump()
        XCTAssertEqual(names(view), ["/review"])
    }

    func testAViewerHasNone() {
        let view = present(["readOnly": true])
        offer("review", to: view)
        view.store.draft = "/"
        pump()
        XCTAssertNil(gtk_widget_get_parent(view.commands.widget))
    }

    func testAViewerFreesItsUnusedMenu() {
        let slot = UnsafeMutablePointer<gpointer?>.allocate(capacity: 1)
        defer {
            if let alive = slot.pointee {
                g_object_remove_weak_pointer(UnsafeMutablePointer<GObject>(OpaquePointer(alive)), slot)
            }
            slot.deallocate()
        }
        do {
            let view = present(["readOnly": true])
            slot.pointee = UnsafeMutableRawPointer(view.commands.widget)
            g_object_add_weak_pointer(UnsafeMutablePointer<GObject>(OpaquePointer(view.commands.widget)), slot)
            gtk_window_destroy(window!.cast(to: GtkWindow.self))
            window = nil
            pump(50)
        }
        pump(50)
        XCTAssertNil(slot.pointee)
    }
}
