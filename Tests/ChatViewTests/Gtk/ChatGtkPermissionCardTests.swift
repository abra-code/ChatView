// Tests/ChatViewTests/Gtk/ChatGtkPermissionCardTests.swift
//
// The card that asks for a permission: when an option answers, where the keyboard goes, and what the card says about the
// call. They need a display, and skip themselves without one.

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
        handler(["protocol": "permission-test", "transport": [:] as [String: Any]] as [String: Any])
        return ChatObservation {}
    }
}

private final class RecordingTransport: ChatTransport, @unchecked Sendable {
    @MainActor static var answers: [String] = []

    let events = AsyncStream<ChatEvent> { _ in }
    func start() async {}
    func stop() async {}
    func send(_ command: ChatCommand) async {
        if case .permissionResponse(let request, let option) = command {
            await MainActor.run { Self.answers.append("\(request):\(option ?? "none")") }
        }
    }
}

@MainActor
final class ChatGtkPermissionCardTests: XCTestCase {
    private typealias Widget = UnsafeMutablePointer<GtkWidget>

    private var window: Widget?
    private let host = Host()

    override func setUp() async throws {
        try XCTSkipUnless(gtkDisplay(), "needs a display")
        RecordingTransport.answers = []
        ChatTransportRegistry.shared.register("permission-test") { _, _ in RecordingTransport() }
    }

    override func tearDown() async throws {
        if let window {
            gtk_window_destroy(window.cast(to: GtkWindow.self))
            pump(20)
        }
        window = nil
    }

    // MARK: - Help

    private func pump(_ milliseconds: Int = 60) {
        let end = g_get_monotonic_time() + gint64(milliseconds) * 1000
        while g_get_monotonic_time() < end {
            if g_main_context_iteration(nil, 0) == 0 {
                g_usleep(500)
            }
        }
    }

    /// What the transport was told. The tasks of the store run on Swift's main queue, which pump() does not turn.
    private func answers() async throws -> [String] {
        for _ in 0..<3 {
            pump(5)
            try await Task.sleep(for: .milliseconds(5))
        }
        return RecordingTransport.answers
    }

    /// The state of the windows' focus is set by hand, as it is the desktop's to give.
    private func setWindowFocus(_ hasFocus: Bool) {
        if hasFocus {
            gtk_widget_unset_state_flags(window, GTK_STATE_FLAG_BACKDROP)
        } else {
            gtk_widget_set_state_flags(window, GTK_STATE_FLAG_BACKDROP, 0)
        }
    }

    private func present(_ values: [String: Any] = [:], height: Int32 = 600) async throws -> ChatGtkView {
        let view = ChatGtkView(configuration: ChatConfiguration(dictionary: values, logger: SilentLogger()), logger: SilentLogger(),
                               contentSource: host)
        let window = gtk_window_new()!
        gtk_window_set_default_size(window.cast(to: GtkWindow.self), 500, height)
        gtk_window_set_child(window.cast(to: GtkWindow.self), Widget(view.widget))
        gtk_window_present(window.cast(to: GtkWindow.self))
        self.window = window
        pump(300)
        _ = try await answers()
        setWindowFocus(true)
        return view
    }

    private func option(_ id: String, _ kind: PermissionRequest.Option.Kind, _ name: String? = nil) -> PermissionRequest.Option {
        PermissionRequest.Option(id: id, name: name ?? id, kind: kind)
    }

    private func ask(_ view: ChatGtkView, _ id: String = "p", call: String? = nil, title: String = "Run it?",
                     options: [PermissionRequest.Option]? = nil) {
        view.store.route(.permissionRequest(PermissionRequest(id: id, toolCallID: call, title: title,
                                                              options: options ?? [option("yes", .allowOnce), option("no", .rejectOnce)])))
        pump(40)
    }

    private func startCall(_ view: ChatGtkView, _ id: String = "t", input: String? = "ls", diff: ToolCallDiff? = nil) {
        view.store.route(.toolCall(ToolCallModel(id: id, title: "Run a command", kind: .execute, status: .pending, contentText: "",
                                                 diff: diff, rawInput: input)))
        pump(40)
    }

    private func card(_ view: ChatGtkView) throws -> ChatGtkPermissionCard {
        try XCTUnwrap(view.permission)
    }

    private func notice(_ view: ChatGtkView) throws -> String {
        String(cString: gtk_label_get_text(OpaquePointer(try card(view).noticeLabel)))
    }

    private let wait = 750

    // MARK: - Answering

    func testAnOptionDoesNothingAtFirst() async throws {
        let view = try await present()
        XCTAssertNil(view.permission)
        ask(view)
        let options = try card(view).options
        XCTAssertEqual(options.count, 2)
        click(options[0])
        pump(400)
        click(options[0])
        let early = try await answers()
        XCTAssertEqual(early, [])
        pump(400)
        click(options[0])
        let late = try await answers()
        XCTAssertEqual(late, ["p:yes"])
        pump()
        XCTAssertNil(view.permission)
    }

    func testTheSecondPressOfADoubleClickDoesNotAnswerTheNextRequest() async throws {
        let view = try await present()
        ask(view, "p")
        ask(view, "q")
        pump(wait)
        let first = try card(view)
        click(first.options[0])
        click(first.options[0])   // before the next card is there
        pump(40)
        let second = try card(view)
        XCTAssertFalse(first === second)
        click(second.options[0])
        let answered = try await answers()
        XCTAssertEqual(answered, ["p:yes"])
        pump(wait)
        click(second.options[1])
        let all = try await answers()
        XCTAssertEqual(all, ["p:yes", "q:no"])
    }

    func testAChangeOfWhatIsAskedStartsTheWaitAgainAndOutputDoesNot() async throws {
        let view = try await present()
        startCall(view)
        ask(view, call: "t")
        pump(wait)
        XCTAssertTrue(try card(view).isSettled)
        view.store.route(.toolCallUpdate(ToolCallUpdate(id: "t", rawOutput: "some")))
        pump()
        XCTAssertTrue(try card(view).isSettled)
        let asked = try card(view)
        view.store.route(.toolCallUpdate(ToolCallUpdate(id: "t", rawInput: "rm -rf /")))
        click(asked.options[0])   // the card is not drawn anew yet
        let answered = try await answers()
        XCTAssertEqual(answered, [])
        pump()
        XCTAssertFalse(try card(view).isSettled)
        XCTAssertTrue(try card(view) === asked)
        pump(wait)
        XCTAssertTrue(asked.isSettled)
    }

    func testItWaitsWhileAnotherWindowHasTheFocusAndAfter() async throws {
        let view = try await present()
        setWindowFocus(false)
        ask(view)
        let asked = try card(view)
        pump(wait)
        XCTAssertFalse(asked.isSettled, "the wait does not go on without the focus")
        setWindowFocus(true)
        click(asked.options[0])
        let first = try await answers()
        XCTAssertEqual(first, [], "the press that brings the window back")
        pump(wait)
        XCTAssertTrue(asked.isSettled)
        setWindowFocus(false)
        XCTAssertFalse(asked.isSettled)
        click(asked.options[0])
        let second = try await answers()
        XCTAssertEqual(second, [])
    }

    func testAPressDuringTheWaitDoesNotAnswerWhenItEnds() async throws {
        let view = try await present()
        ask(view)
        let asked = try card(view)
        gtk_widget_set_state_flags(asked.options[0], GTK_STATE_FLAG_ACTIVE, 0)
        pump(wait)
        XCTAssertFalse(asked.isSettled)
        gtk_widget_unset_state_flags(asked.options[0], GTK_STATE_FLAG_ACTIVE)
        pump(wait)
        XCTAssertTrue(asked.isSettled)
    }

    func testAPageThatComesBackWaitsAgain() async throws {
        let view = try await present()
        ask(view)
        pump(wait)
        let asked = try card(view)
        gtk_widget_set_visible(Widget(view.widget), 0)
        pump()
        XCTAssertFalse(asked.isSettled)
        gtk_widget_set_visible(Widget(view.widget), 1)
        pump()
        XCTAssertFalse(asked.isSettled)
        pump(wait)
        XCTAssertTrue(asked.isSettled)
    }

    func testARequestWithoutOptionsCanBeDismissed() async throws {
        let view = try await present()
        ask(view, options: [])
        pump(wait)
        click(try XCTUnwrap(try card(view).options.first))
        let answered = try await answers()
        XCTAssertEqual(answered, ["p:none"])
    }

    // MARK: - The keyboard

    func testTheKeyboardNeverComesToAnOptionByItself() async throws {
        let view = try await present()
        let composer = try XCTUnwrap(view.composer)
        gtk_widget_grab_focus(composer.field)
        ask(view, "p")
        ask(view, "q")
        func focusIsInCard() -> Bool { view.permission.map { gtk_widget_get_focus_child($0.widget) != nil } ?? false }
        XCTAssertFalse(focusIsInCard())
        XCTAssertTrue(view.transcript.hasFocus)

        // The user goes there, and answers.
        gtk_widget_grab_focus(try card(view).options[0])
        XCTAssertTrue(focusIsInCard())
        pump(wait)
        gtk_widget_activate(try card(view).options[0])
        pump(400)   // GTK lets go of a button that a key pressed after a moment
        let first = try await answers()
        XCTAssertEqual(first, ["p:yes"])
        pump()
        XCTAssertEqual(try card(view).asked.request.id, "q")
        XCTAssertFalse(focusIsInCard())
        XCTAssertTrue(view.transcript.hasFocus)

        pump(wait)
        click(try card(view).options[1])
        pump()
        XCTAssertNil(view.permission)
        XCTAssertNotEqual(gtk_widget_is_focus(composer.field), 0, "and it comes back to the field")
    }

    // MARK: - What it says

    func testAScreenReaderIsToldOfTheCardAndOfWhatAnOptionDoes() async throws {
        let view = try await present()
        ask(view, title: "Run \u{202E}x?", options: [option("a", .allowOnce, "OK"), option("b", .allowAlways, "ok"), option("c", .rejectAlways, " ")])
        let asked = try card(view)
        XCTAssertEqual(gtk_accessible_get_accessible_role(OpaquePointer(asked.widget)), GTK_ACCESSIBLE_ROLE_GROUP)
        XCTAssertNotEqual(gtk_test_accessible_has_property(OpaquePointer(asked.widget), GTK_ACCESSIBLE_PROPERTY_LABEL), 0)
        for button in asked.options {
            XCTAssertNotEqual(gtk_test_accessible_has_property(OpaquePointer(button), GTK_ACCESSIBLE_PROPERTY_DESCRIPTION), 0)
        }
        XCTAssertEqual(labels(asked.widget).filter { $0 != "Show" && $0 != (try? notice(view)) },
                       ["Run <U+202E>x?", "OK - Allows it this time", "ok - Allows it always", "Rejects it always"])
        XCTAssertNotEqual(gtk_icon_theme_has_icon(gtk_icon_theme_get_for_display(gdk_display_get_default()), ChatGtkPermissionCard.iconName), 0)
    }

    private func labels(_ widget: Widget) -> [String] {
        if g_type_check_instance_is_a(UnsafeMutableRawPointer(widget).assumingMemoryBound(to: GTypeInstance.self), gtk_label_get_type()) != 0 {
            return [String(cString: gtk_label_get_text(OpaquePointer(widget)))]
        }
        var result: [String] = []
        var child = gtk_widget_get_first_child(widget)
        while let current = child {
            result += labels(current)
            child = gtk_widget_get_next_sibling(current)
        }
        return result
    }

    func testTheCallUnfoldsAndTheCardSaysWhatIsNotInView() async throws {
        let view = try await present()
        startCall(view)
        XCTAssertEqual(view.transcript.place(ofCall: "t").isOpen, false)
        ask(view, call: "t")
        pump(200)
        let tool = try XCTUnwrap(view.transcript.rows.last?.toolCard)
        XCTAssertTrue(tool.isOpen)
        XCTAssertEqual(try notice(view), "")
        XCTAssertEqual(gtk_widget_get_visible(try card(view).showButton), 0)

        // The user folds it, and it stays so until they ask for it.
        tool.disclosure?.isOpen = false
        pump(200)
        XCTAssertEqual(try notice(view), "Not all of what this would allow is in view.")
        XCTAssertNotEqual(gtk_widget_get_visible(try card(view).showButton), 0)
        view.store.route(.toolCallUpdate(ToolCallUpdate(id: "t", rawOutput: "more")))
        pump(200)
        XCTAssertFalse(tool.isOpen)
        click(try card(view).showButton)
        pump(200)
        XCTAssertTrue(tool.isOpen)
        XCTAssertEqual(try notice(view), "")
    }

    func testShowBringsALongCallIntoViewFromItsBeginning() async throws {
        let view = try await present()
        let input = (1...400).map { "line \($0) of a long command" }.joined(separator: "\n")
        XCTAssertGreaterThan(input.count, ToolDetailText.cap)
        startCall(view, input: input)
        ask(view, call: "t")
        for index in 0..<10 {
            view.store.route(.messageStart(itemID: "m\(index)", role: .agent))
            view.store.route(.messageDelta(itemID: "m\(index)", text: "Something else"))
            view.store.route(.messageEnd(itemID: "m\(index)", stopReason: nil))
        }
        pump(400)
        XCTAssertEqual(try notice(view), "Not all of what this would allow is in view.")
        let row = try XCTUnwrap(view.transcript.rows.first { $0.toolCard != nil })
        XCTAssertGreaterThan(gtk_widget_get_height(row.widget), 400 * 12, "at length")
        gtk_widget_grab_focus(try card(view).showButton)
        click(try card(view).showButton)
        pump(300)
        var bounds = graphene_rect_t()
        XCTAssertNotEqual(gtk_widget_compute_bounds(row.widget, view.transcript.widget, &bounds), 0)
        XCTAssertEqual(Double(bounds.origin.y), 12, accuracy: 1.5)
        XCTAssertTrue(view.transcript.hasFocus, "so the arrow keys scroll it")
        XCTAssertFalse(view.transcript.isFollowing)
        XCTAssertNotEqual(gtk_widget_get_visible(try card(view).showButton), 0, "its end is still out of view")
    }

    func testTheCardSaysWhatIsLeftOutOrMissing() async throws {
        let view = try await present()
        ask(view, "p")
        XCTAssertEqual(try notice(view), "This chat has no details of what this would allow.")
        XCTAssertEqual(gtk_widget_get_visible(try card(view).showButton), 0)
        pump(wait)
        click(try card(view).options[0])
        pump()

        // The diff says that nothing changes, and does not say that the line endings do.
        startCall(view, diff: ToolCallDiff(path: "a.txt", oldText: "a\nb", newText: "a\r\nb"))
        ask(view, "q", call: "t")
        pump(200)
        XCTAssertEqual(try notice(view), "What this would allow is not shown in full.")
    }

    func testTheChangesOfAFileAreShownWholeUnlessTheHostHidesThem() async throws {
        let diff = ToolCallDiff(path: "a.txt", oldText: "a", newText: "b")
        let view = try await present()
        startCall(view, diff: diff)
        ask(view, call: "t")
        pump(200)
        XCTAssertEqual(try notice(view), "")
        view.configuration = ChatConfiguration(dictionary: ["surfaces": ["diffs": "hidden"]], logger: SilentLogger())
        pump(200)
        XCTAssertEqual(try notice(view), "What this would allow is not shown in full.")
    }

    func testALongQuestionAndManyOptionsLeaveRoomForTheRest() async throws {
        let view = try await present()
        let options = (0..<40).map { option("\($0)", .allowOnce, "An option with the number \($0)") }
        ask(view, title: String(repeating: "A long question. ", count: 200), options: options)
        pump(300)
        let asked = try card(view)
        XCTAssertTrue(asked.question.isCut)
        XCTAssertTrue(asked.choices.isCut)
        let limit = gtk_widget_get_height(Widget(view.widget)) / 5
        XCTAssertLessThanOrEqual(gtk_widget_get_height(asked.question.widget), limit)
        XCTAssertLessThanOrEqual(gtk_widget_get_height(asked.choices.widget), limit)
        XCTAssertGreaterThan(gtk_widget_get_height(view.transcript.widget), 95)
        XCTAssertTrue(try notice(view).hasPrefix("The question is longer than what is in view. Not all of the options are in view."))
        XCTAssertLessThanOrEqual(gtk_widget_get_width(asked.widget), 500, "the window does not get wider")
    }

    /// Also in a window at its least height, which the card makes higher.
    func testTheLayoutComesToAnEnd() async throws {
        for height: Int32 in [100, 600] {
            let view = try await present(height: height)
            let clock = try XCTUnwrap(gtk_widget_get_frame_clock(Widget(view.widget)))
            var layouts = 0
            ChatGtkSignals.on(UnsafeMutableRawPointer(clock), "layout") { layouts += 1 }
            let long = String(repeating: "A long question. ", count: 20)
            for (id, call, count, title) in [("a", nil, 2, "Run it?"), ("b", "t", 3, "Run it?"), ("c", nil, 6, long), ("d", "t", 40, long)] {
                if call != nil {
                    startCall(view)
                }
                ask(view, id, call: call, title: title, options: (0..<count).map { option("\($0)", .allowOnce, "An option with the number \($0)") })
                pump(wait)
                layouts = 0
                pump(300)
                XCTAssertLessThan(layouts, 3, "\(count) options at \(height)")
                let asked = try card(view)
                XCTAssertGreaterThan(gtk_widget_get_height(asked.question.widget), 15)
                XCTAssertGreaterThan(gtk_widget_get_height(asked.choices.widget), 30)
                click(asked.options[0])
                pump()
            }
            gtk_window_destroy(window!.cast(to: GtkWindow.self))
            window = nil
        }
    }

    /// A fifth of the view from the start, also in a view lower than 500, where it is less than 40 above the least.
    func testTheLimitIsAFifthOfTheView() async throws {
        let view = try await present(height: 450)
        ask(view)
        pump(200)
        let height = gtk_widget_get_height(Widget(view.widget))
        XCTAssertLessThan(height, 500)
        XCTAssertEqual(try card(view).question.limit, max(60, height / 5))
        XCTAssertEqual(try card(view).choices.limit, max(60, height / 5))
    }

    func testAShortQuestionIsNotCut() async throws {
        let view = try await present()
        ask(view)
        pump(200)
        XCTAssertFalse(try card(view).question.isCut)
        XCTAssertFalse(try card(view).choices.isCut)
    }
}
