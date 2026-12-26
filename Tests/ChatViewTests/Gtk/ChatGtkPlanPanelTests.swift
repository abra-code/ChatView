// Tests/ChatViewTests/Gtk/ChatGtkPlanPanelTests.swift
//
// The plan of an agent over the transcript. They need a display, and skip themselves without one.

import CChatViewGtk
import FoundationEssentials
import XCTest
@_spi(ChatViewHost) @testable import ChatView

private struct SilentLogger: ChatLogger {
    func log(_ message: String, _ level: ChatLogLevel) {}
}

@MainActor
final class ChatGtkPlanPanelTests: XCTestCase {
    private typealias Widget = UnsafeMutablePointer<GtkWidget>

    private var window: Widget?

    override func setUp() async throws {
        try XCTSkipUnless(gtkDisplay(), "needs a display")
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

    private func configuration(_ plan: String?) -> ChatConfiguration {
        ChatConfiguration(dictionary: plan.map { ["surfaces": ["plan": $0]] } ?? [:], logger: SilentLogger())
    }

    private func present(_ plan: String? = nil, height: Int32 = 500) -> ChatGtkView {
        let view = ChatGtkView(configuration: configuration(plan), logger: SilentLogger())
        let window = gtk_window_new()!
        gtk_window_set_default_size(window.cast(to: GtkWindow.self), 400, height)
        gtk_window_set_child(window.cast(to: GtkWindow.self), Widget(view.widget))
        gtk_window_present(window.cast(to: GtkWindow.self))
        self.window = window
        pump(250)
        return view
    }

    private func steps(_ statuses: PlanEntry.Status...) -> [PlanEntry] {
        statuses.enumerated().map { PlanEntry(id: $0.offset, content: "Step \($0.offset)", priority: nil, status: $0.element) }
    }

    private func send(_ entries: [PlanEntry], to view: ChatGtkView) {
        view.store.route(.plan(entries))
        pump()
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

    private func texts(_ view: ChatGtkView) -> [String] {
        view.plan.map { all(gtk_label_get_type(), in: $0.widget).map { String(cString: gtk_label_get_text(OpaquePointer($0))) } } ?? []
    }

    /// The rows, by the text they begin with.
    private func row(_ text: String, _ view: ChatGtkView) throws -> Widget {
        let plan = try XCTUnwrap(view.plan)
        let label = try XCTUnwrap(all(gtk_label_get_type(), in: plan.widget).first { String(cString: gtk_label_get_text(OpaquePointer($0))) == text })
        return try XCTUnwrap(gtk_widget_get_parent(label))
    }

    // MARK: - Tests

    func testAPlanIsShownOverTheTranscriptWhileThereIsOne() throws {
        let view = present()
        XCTAssertNil(view.plan)
        send(steps(.completed, .inProgress, .pending), to: view)
        XCTAssertEqual(texts(view), ["Plan (1/3)", "Step 0", "Step 1", "Step 2"])
        let plan = try XCTUnwrap(view.plan)
        XCTAssertEqual(children(Widget(view.widget)).prefix(3), [view.findBar.widget, plan.widget, view.transcript.widget])
        XCTAssertGreaterThan(gtk_widget_get_height(plan.widget), 60, "all of its steps have room")
        XCTAssertFalse(try XCTUnwrap(plan.list).isCut)
        send([], to: view)
        XCTAssertNil(view.plan)
        XCTAssertEqual(children(Widget(view.widget)).prefix(2), [view.findBar.widget, view.transcript.widget])
    }

    func testEachStateHasItsSign() throws {
        let view = present()
        send(steps(.completed, .inProgress, .pending), to: view)
        XCTAssertEqual(all(gtk_image_get_type(), in: try row("Step 0", view)).count, 1)
        XCTAssertEqual(all(gtk_spinner_get_type(), in: try row("Step 1", view)).count, 1)
        let circle = try XCTUnwrap(children(try row("Step 2", view)).first)
        XCTAssertEqual(gtk_widget_get_width(circle), 10)
        XCTAssertEqual(gtk_widget_get_height(circle), 10)
        XCTAssertNotEqual(gtk_icon_theme_has_icon(gtk_icon_theme_get_for_display(gdk_display_get_default()), ChatGtkPlanPanel.iconName), 0)
    }

    func testAStepThatIsAsItWasKeepsItsRow() throws {
        let view = present()
        send(steps(.inProgress, .pending, .pending), to: view)
        let first = try row("Step 0", view), second = try row("Step 1", view)
        send(steps(.inProgress, .inProgress), to: view)
        XCTAssertEqual(texts(view), ["Plan (0/2)", "Step 0", "Step 1"])
        XCTAssertEqual(try row("Step 0", view), first)
        XCTAssertNotEqual(try row("Step 1", view), second)
    }

    func testTheConfigurationFoldsAndHidesIt() throws {
        let view = present("collapsed")
        send(steps(.pending), to: view)
        XCTAssertEqual(texts(view), ["Plan (0/1)"])
        let plan = try XCTUnwrap(view.plan)
        gtk_widget_activate(plan.disclosure.widget)
        pump()
        XCTAssertEqual(texts(view), ["Plan (0/1)", "Step 0"])
        send(steps(.completed), to: view)
        XCTAssertEqual(texts(view), ["Plan (1/1)", "Step 0"], "it stays unfolded")
        gtk_widget_activate(plan.disclosure.widget)
        send(steps(.completed, .pending), to: view)
        XCTAssertEqual(texts(view), ["Plan (1/2)"], "and folded")
        view.configuration = configuration("hidden")
        pump()
        XCTAssertNil(view.plan)
        view.configuration = configuration(nil)
        pump()
        XCTAssertEqual(texts(view), ["Plan (1/2)", "Step 0", "Step 1"])
    }

    func testALongPlanScrolls() throws {
        let view = present(height: 600)
        send((0..<40).map { PlanEntry(id: $0, content: "Step \($0)", priority: nil, status: .pending) }, to: view)
        pump(300)
        let list = try XCTUnwrap(view.plan?.list)
        let quarter = { Double(gtk_widget_get_height(Widget(view.widget))) / 4 }
        XCTAssertTrue(list.isCut)
        XCTAssertEqual(Double(gtk_widget_get_height(list.widget)), quarter(), accuracy: 2)
        XCTAssertNotEqual(gtk_widget_get_focusable(list.widget), 0, "the keyboard can scroll it")
        // The room for it follows the window.
        gtk_window_set_default_size(try XCTUnwrap(window).cast(to: GtkWindow.self), 400, 480)
        pump(400)
        XCTAssertEqual(Double(gtk_widget_get_height(list.widget)), quarter(), accuracy: 2)
    }

    func testTheKeyboardDoesNotGetLostWithIt() throws {
        let view = present(height: 600)
        let window = try XCTUnwrap(window)
        send((0..<40).map { PlanEntry(id: $0, content: "Step \($0)", priority: nil, status: .pending) }, to: view)
        pump(300)
        let plan = try XCTUnwrap(view.plan)
        gtk_widget_grab_focus(try XCTUnwrap(plan.list).widget)
        XCTAssertTrue(plan.hasFocus)
        gtk_widget_activate(plan.disclosure.widget)
        XCTAssertEqual(gtk_window_get_focus(window.cast(to: GtkWindow.self)), plan.disclosure.widget)
        send([], to: view)
        XCTAssertNil(view.plan)
        let focus = try XCTUnwrap(gtk_window_get_focus(window.cast(to: GtkWindow.self)))
        XCTAssertNotEqual(gtk_widget_is_ancestor(focus, Widget(view.widget)), 0)
        let composer = try XCTUnwrap(view.composer)
        XCTAssertTrue(view.transcript.hasFocus || gtk_widget_is_ancestor(focus, composer.widget) != 0)
    }
}
