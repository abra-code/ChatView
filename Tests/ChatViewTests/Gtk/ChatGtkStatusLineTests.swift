// Tests/ChatViewTests/Gtk/ChatGtkStatusLineTests.swift
//
// The line under the composer: the options, the usage and the state of the context. They need a display, and skip themselves without one.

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
        handler(["protocol": "status-test", "transport": [:] as [String: Any]] as [String: Any])
        return ChatObservation {}
    }
}

/// Keeps the options it is told to set.
private final class RecordingTransport: ChatTransport, @unchecked Sendable {
    @MainActor static var chosen: [String] = []

    let events = AsyncStream<ChatEvent> { _ in }
    func start() async {}
    func stop() async {}
    func send(_ command: ChatCommand) async {
        if case .setConfigOption(let id, let value) = command {
            await MainActor.run { Self.chosen.append("\(id)=\(value)") }
        }
    }
}

@MainActor
final class ChatGtkStatusLineTests: XCTestCase {
    private typealias Widget = UnsafeMutablePointer<GtkWidget>

    private var window: Widget?
    private let host = Host()

    override func setUp() async throws {
        try XCTSkipUnless(gtkDisplay(), "needs a display")
        RecordingTransport.chosen = []
        ChatTransportRegistry.shared.register("status-test") { _, _ in RecordingTransport() }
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

    private func option(_ id: String, _ current: String, _ choices: String...) -> SessionConfigOption {
        SessionConfigOption(id: id, name: id.capitalized, category: nil, currentValue: current,
                            options: choices.map { .init(value: $0, name: $0.uppercased(), description: nil) })
    }

    /// Each without its menu.
    private func texts(_ view: ChatGtkView) -> [String] {
        view.status.options.compactMap { all(gtk_label_get_type(), in: $0.widget).first.map(text) }
    }

    /// The items of an option's menu, which has to be open.
    private func items(_ option: ChatGtkSessionOption) throws -> [Widget] {
        let popover = try XCTUnwrap(gtk_menu_button_get_popover(OpaquePointer(option.widget)))
        return all(g_type_from_name("GtkModelButton"), in: UnsafeMutableRawPointer(popover).assumingMemoryBound(to: GtkWidget.self))
    }

    func testItIsThereWhenThereIsSomethingToSay() {
        let view = present()
        XCTAssertFalse(isShown(view.status.widget), "a context that is loaded is nothing to say")
        view.store.route(.usage(UsageInfo(used: 2350, size: 200_000, costAmount: nil, costCurrency: nil)))
        pump()
        XCTAssertTrue(isShown(view.status.widget))
        XCTAssertEqual(text(view.status.usageLabel), "2.4k / 200.0k tokens")
        XCTAssertTrue(isShown(view.status.context))
        XCTAssertEqual(text(view.status.contextLabel), "Context loaded")
        XCTAssertGreaterThan(gtk_widget_get_width(view.status.contextLabel), 40)
    }

    func testAViewerHasNoContext() {
        let view = present(["readOnly": true])
        view.store.route(.usage(UsageInfo(used: 1, size: nil, costAmount: nil, costCurrency: nil)))
        pump()
        XCTAssertTrue(isShown(view.status.widget))
        XCTAssertFalse(isShown(view.status.context))
    }

    func testAnOptionWithOneChoiceIsAText() {
        let view = present()
        view.store.route(.configOptionsChanged([option("model", "a", "a"), option("mode", "x", "x", "y")]))
        pump()
        XCTAssertEqual(texts(view), ["Model: A", "Mode: X"])
        XCTAssertEqual(view.status.options.map(\.isMenu), [false, true])
        XCTAssertFalse(isShown(view.status.usageLabel))
    }

    func testAChoiceShowsWhenTheAgentHasConfirmedIt() async throws {
        let view = present()
        view.store.route(.configOptionsChanged([option("mode", "x", "x", "y_z")]))
        pump()
        let mode = try XCTUnwrap(view.status.options.first)
        gtk_menu_button_popup(OpaquePointer(mode.widget))
        pump(300)
        let choices = try items(mode)
        XCTAssertEqual(choices.map { all(gtk_label_get_type(), in: $0).map(text).filter { !$0.isEmpty } }, [["X"], ["Y_Z"]])
        gtk_widget_activate(choices[1])
        for _ in 0..<5 {
            pump(60)
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(RecordingTransport.chosen, ["mode=y_z"])
        XCTAssertEqual(texts(view), ["Mode: X"], "not confirmed yet")
        view.store.route(.configOptionsChanged([option("mode", "y_z", "x", "y_z")]))
        pump()
        XCTAssertEqual(texts(view), ["Mode: Y_Z"])
        XCTAssertEqual(view.status.options.first?.widget, mode.widget)
    }

    func testOtherChoicesCloseTheMenu() throws {
        let view = present()
        view.store.route(.configOptionsChanged([option("mode", "x", "x", "y")]))
        pump()
        let mode = try XCTUnwrap(view.status.options.first)
        gtk_menu_button_popup(OpaquePointer(mode.widget))
        pump(300)
        XCTAssertNotEqual(gtk_menu_button_get_active(OpaquePointer(mode.widget)), 0)
        view.store.route(.configOptionsChanged([option("mode", "y", "x", "y")]))
        pump()
        XCTAssertNotEqual(gtk_menu_button_get_active(OpaquePointer(mode.widget)), 0, "the same choices")
        view.store.route(.configOptionsChanged([option("mode", "y", "w", "x", "y")]))
        pump(300)
        XCTAssertEqual(gtk_menu_button_get_active(OpaquePointer(mode.widget)), 0)
        gtk_menu_button_popup(OpaquePointer(mode.widget))
        pump(300)
        XCTAssertEqual(try items(mode).count, 3)
    }

    func testOptionsKeepTheirWidgetsAndTheirOrder() throws {
        let view = present()
        view.store.route(.configOptionsChanged([option("model", "a", "a", "b"), option("mode", "x", "x", "y")]))
        pump()
        let before = view.status.options.map(\.widget)
        view.store.route(.configOptionsChanged([option("mode", "x", "x", "y"), option("effort", "l", "l", "h"), option("model", "a", "a", "b")]))
        pump()
        XCTAssertEqual(texts(view), ["Mode: X", "Effort: L", "Model: A"])
        XCTAssertEqual([view.status.options[2].widget, view.status.options[0].widget], before)
        let parent = try XCTUnwrap(gtk_widget_get_parent(before[0]))
        XCTAssertEqual(children(parent), view.status.options.map(\.widget))
        // One that goes with the keyboard in it gives it to the field.
        gtk_widget_grab_focus(before[0])
        XCTAssertTrue(isIn(focus, before[0]))
        view.store.route(.configOptionsChanged([option("mode", "x", "x", "y")]))
        pump()
        XCTAssertEqual(texts(view), ["Mode: X"])
        XCTAssertTrue(isIn(focus, try XCTUnwrap(view.composer).widget))
    }

    func testLongTextsAreCutAndDoNotWidenTheView() {
        let view = present(width: 300)
        let long = String(repeating: "long ", count: 30)
        view.store.route(.configOptionsChanged([SessionConfigOption(id: "m", name: "Model", category: nil, currentValue: "a", options: [
            .init(value: "a", name: long, description: nil), .init(value: "b", name: "b", description: nil),
        ])]))
        view.store.route(.usage(UsageInfo(used: 123_456, size: 200_000, costAmount: 1.5, costCurrency: "USD")))
        pump(300)
        XCTAssertEqual(gtk_widget_get_width(Widget(view.widget)), 300)
    }
}
