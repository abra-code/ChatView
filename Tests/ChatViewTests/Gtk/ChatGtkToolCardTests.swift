// Tests/ChatViewTests/Gtk/ChatGtkToolCardTests.swift
//
// The folded rows of the GTK view: thoughts and tool calls. They need a display, and skip themselves without one.

import CChatViewGtk
import FoundationEssentials
import RichText
import XCTest
@_spi(ChatViewHost) @testable import ChatView

private struct SilentLogger: ChatLogger {
    func log(_ message: String, _ level: ChatLogLevel) {}
}

@MainActor
final class ChatGtkToolCardTests: XCTestCase {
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

    private func present(_ surfaces: [String: Any] = [:]) -> ChatGtkTranscript {
        let configuration = ChatConfiguration(dictionary: ["surfaces": surfaces], logger: SilentLogger())
        let transcript = ChatGtkTranscript(look: ChatGtkRowLook(configuration))
        let window = gtk_window_new()!
        gtk_window_set_default_size(window.cast(to: GtkWindow.self), 500, 400)
        gtk_window_set_child(window.cast(to: GtkWindow.self), transcript.widget)
        gtk_window_present(window.cast(to: GtkWindow.self))
        self.window = window
        pump(250)
        return transcript
    }

    private func call(_ title: String = "Run it", kind: ToolCallModel.Kind = .execute, status: ToolCallModel.Status = .completed,
                      text: String = "", diff: ToolCallDiff? = nil, input: String? = nil, output: String? = nil) -> ChatItem {
        .toolCall(ToolCallModel(id: "t", title: title, kind: kind, status: status, contentText: text, diff: diff,
                                rawInput: input, rawOutput: output))
    }

    private func thought(_ text: String, isStreaming: Bool = false) -> ChatItem {
        .thought(ChatMessage(id: "h", role: .agent, text: text, isStreaming: isStreaming))
    }

    private func isA(_ widget: Widget, _ type: GType) -> Bool {
        g_type_check_instance_is_a(UnsafeMutableRawPointer(widget).assumingMemoryBound(to: GTypeInstance.self), type) != 0
    }

    private func all(_ type: GType, in widget: Widget) -> [Widget] {
        var result = isA(widget, type) ? [widget] : []
        var child = gtk_widget_get_first_child(widget)
        while let current = child {
            result += all(type, in: current)
            child = gtk_widget_get_next_sibling(current)
        }
        return result
    }

    /// The labels and the texts, in their order.
    private func texts(_ transcript: ChatGtkTranscript, _ index: Int = 0) -> [String] {
        all(gtk_widget_get_type(), in: transcript.rows[index].widget).compactMap { widget in
            if isA(widget, gtk_label_get_type()) {
                return String(cString: gtk_label_get_text(OpaquePointer(widget)))
            }
            guard isA(widget, gtk_text_view_get_type()) else {
                return nil
            }
            let buffer = gtk_text_view_get_buffer(widget.cast(to: GtkTextView.self))!
            var start = GtkTextIter()
            var end = GtkTextIter()
            gtk_text_buffer_get_bounds(buffer, &start, &end)
            let text = gtk_text_buffer_get_text(buffer, &start, &end, 0)!
            defer { g_free(text) }
            // RichText ends a code block with a line that is only space.
            return String(cString: text).trimmingSpace()
        }
    }

    private func top(_ row: ChatGtkRow, _ transcript: ChatGtkTranscript) -> Double {
        var bounds = graphene_rect_t()
        XCTAssertNotEqual(gtk_widget_compute_bounds(row.widget, transcript.widget, &bounds), 0)
        return Double(bounds.origin.y)
    }

    /// The rows are drawn where the scroll bar says.
    private func assertTheRowsAreInPlace(_ transcript: ChatGtkTranscript, line: UInt = #line) {
        var bounds = graphene_rect_t()
        XCTAssertNotEqual(gtk_widget_compute_bounds(gtk_widget_get_parent(transcript.rows[0].widget), transcript.widget, &bounds), 0, line: line)
        XCTAssertEqual(-Double(bounds.origin.y), gtk_adjustment_get_value(transcript.adjustment), accuracy: 1, line: line)
    }

    // MARK: - Tool calls

    func testACallIsOneLineUntilItIsUnfolded() throws {
        let transcript = present()
        transcript.show([call("List the files", text: "Some *text*", input: "{\"path\": \".\"}", output: "a\nb")])
        XCTAssertEqual(texts(transcript), ["List the files"])
        let disclosure = try XCTUnwrap(transcript.rows[0].toolCard?.disclosure)
        gtk_widget_activate(disclosure.widget)
        XCTAssertTrue(disclosure.isOpen)
        XCTAssertEqual(texts(transcript), ["List the files", "Some text", "Input", "{\"path\": \".\"}", "Output", "a\nb"])
        gtk_widget_activate(disclosure.widget)
        XCTAssertEqual(texts(transcript), ["List the files"])
    }

    func testACallWithNothingInItDoesNotUnfoldUntilThereIs() throws {
        let transcript = present()
        transcript.show([call(status: .pending)])
        let row = transcript.rows[0].widget
        XCTAssertNil(transcript.rows[0].toolCard?.disclosure)
        transcript.show([call(status: .inProgress, input: "ls")])
        XCTAssertEqual(transcript.rows[0].widget, row, "the same row")
        XCTAssertEqual(texts(transcript), ["Run it"], "folded")
        let disclosure = try XCTUnwrap(transcript.rows[0].toolCard?.disclosure)
        disclosure.isOpen = true
        transcript.show([call(status: .inProgress)])
        XCTAssertNil(transcript.rows[0].toolCard?.disclosure, "no arrow without details")
        XCTAssertTrue(all(gtk_expander_get_type(), in: row).isEmpty)
        XCTAssertEqual(texts(transcript), ["Run it"])
        transcript.show([call(output: "ok")])
        XCTAssertEqual(texts(transcript), ["Run it", "Output", "ok"], "unfolded as before")
    }

    func testTheStateIsShownAndSaid() throws {
        let transcript = present()
        var pictures: [String] = []
        for status in [ToolCallModel.Status.pending, .inProgress, .completed, .failed] {
            transcript.show([call(status: status, input: "ls")])
            let row = transcript.rows[0].widget
            let spinners = all(gtk_spinner_get_type(), in: row).count
            let images = all(gtk_image_get_type(), in: row).compactMap { gtk_image_get_icon_name(OpaquePointer($0)).map { String(cString: $0) } }
            XCTAssertEqual(spinners, status == .inProgress ? 1 : 0)
            XCTAssertEqual(images.count, status == .inProgress ? 1 : 2)
            pictures.append(images.dropFirst().first ?? "spinner")
        }
        XCTAssertEqual(Set(pictures).count, 4)
        let expander = try XCTUnwrap(transcript.rows[0].toolCard?.disclosure?.widget)
        XCTAssertNotEqual(gtk_test_accessible_has_property(OpaquePointer(expander), GTK_ACCESSIBLE_PROPERTY_LABEL), 0)
        XCTAssertEqual(gtk_test_accessible_has_relation(OpaquePointer(expander), GTK_ACCESSIBLE_RELATION_LABELLED_BY), 0,
                       "it would come before the label, which has the state too")
    }

    func testEachKindHasAnIcon() {
        let theme = gtk_icon_theme_get_for_display(gdk_display_get_default())
        for kind in [ToolCallModel.Kind.read, .edit, .delete, .move, .search, .execute, .think, .fetch, .other] {
            XCTAssertNotEqual(gtk_icon_theme_has_icon(theme, ChatGtkToolCard.iconName(kind)), 0, "\(kind)")
        }
        for name in ["document-open-recent-symbolic", "object-select-symbolic", "dialog-error-symbolic"] {
            XCTAssertNotEqual(gtk_icon_theme_has_icon(theme, name), 0, name)
        }
    }

    func testNothingHidesInACall() throws {
        let transcript = present()
        transcript.show([call("rm \u{202E}x\nand more", text: "a\u{200B}b", input: "c\u{202E}d", output: "e\u{7}f")])
        try XCTUnwrap(transcript.rows[0].toolCard?.disclosure).isOpen = true
        XCTAssertEqual(texts(transcript), ["rm <U+202E>x and more", "a<U+200B>b", "Input", "c<U+202E>d", "Output", "e<U+0007>f"])
    }

    func testALongTitleTakesTwoLines() {
        let transcript = present()
        transcript.show([call("One")])
        pump()
        let one = gtk_widget_get_height(transcript.rows[0].widget)
        transcript.show([call(String(repeating: "many words\n", count: 200))])
        pump()
        let many = gtk_widget_get_height(transcript.rows[0].widget)
        XCTAssertGreaterThan(many, one)
        XCTAssertLessThan(many, one * 3)
    }

    func testALongOutputIsCut() throws {
        let transcript = present()
        transcript.show([call(output: String(repeating: "x", count: ToolDetailText.cap + 10))])
        try XCTUnwrap(transcript.rows[0].toolCard?.disclosure).isOpen = true
        let output = try XCTUnwrap(texts(transcript).last)
        XCTAssertTrue(output.hasSuffix("(truncated, 10 more characters)"), String(output.suffix(60)))
        XCTAssertLessThan(output.count, ToolDetailText.cap + 60)
    }

    func testTheOutputIsNotShownTwice() throws {
        let transcript = present()
        transcript.show([call(text: "# same", output: "# same")])
        try XCTUnwrap(transcript.rows[0].toolCard?.disclosure).isOpen = true
        XCTAssertEqual(texts(transcript), ["Run it", "Output", "# same"])
    }

    func testTheChangesOfAFileAreShown() throws {
        let transcript = present()
        let item = call("Edit", kind: .edit, diff: ToolCallDiff(path: "/tmp/a.txt", oldText: "a", newText: "b"))
        transcript.show([item])
        try XCTUnwrap(transcript.rows[0].toolCard?.disclosure).isOpen = true
        // Each line has its numbers, its marker and its text.
        XCTAssertEqual(texts(transcript), ["Edit", "/tmp/a.txt", "1", "", "-", "a", "", "1", "+", "b"])
        // An agent can send the call again with more of the new text.
        let details = try XCTUnwrap(transcript.rows[0].toolCard?.disclosure).widget
        let path = try XCTUnwrap(all(gtk_label_get_type(), in: details).first { String(cString: gtk_label_get_text(OpaquePointer($0))) == "/tmp/a.txt" })
        transcript.show([call("Edit", kind: .edit, diff: ToolCallDiff(path: "/tmp/a.txt", oldText: "a", newText: "a\u{202E}"))])
        XCTAssertEqual(texts(transcript).suffix(4), ["", "1", "+", "a<U+202E>"], "a character without a look is shown by its number")
        XCTAssertNotNil(all(gtk_label_get_type(), in: details).first { $0 == path }, "the part takes the change")
        let hidden = ChatGtkTranscript(look: ChatGtkRowLook(ChatConfiguration(dictionary: ["surfaces": ["diffs": "hidden"]], logger: SilentLogger())))
        g_object_ref_sink(UnsafeMutableRawPointer(hidden.widget))
        defer { g_object_unref(UnsafeMutableRawPointer(hidden.widget)) }
        hidden.show([item])
        XCTAssertNil(hidden.rows[0].toolCard?.disclosure)
    }

    /// What the reader has selected in the input stays while the output grows.
    func testOnlyThePartThatChangesIsMadeAnew() throws {
        let transcript = present()
        transcript.show([call(status: .inProgress, input: "in")])
        try XCTUnwrap(transcript.rows[0].toolCard?.disclosure).isOpen = true
        func views() -> [Widget] { all(gtk_text_view_get_type(), in: transcript.rows[0].widget) }
        let input = try XCTUnwrap(views().first)
        g_object_ref(UnsafeMutableRawPointer(input))
        defer { g_object_unref(UnsafeMutableRawPointer(input)) }
        for index in 1...30 {
            transcript.show([call(status: .inProgress, input: "in", output: String(repeating: "line\n", count: index) + "\(index)")])
        }
        transcript.show([call(input: "in", output: "all")])
        XCTAssertEqual(texts(transcript), ["Run it", "Input", "in", "Output", "all"], "the last one does not wait")
        XCTAssertEqual(views().first, input)
        XCTAssertEqual(views().count, 2)
        pump(400)
        XCTAssertEqual(texts(transcript).last, "all", "and nothing older comes after it")

        // A text comes before the input.
        transcript.show([call(text: "Text", input: "in", output: "all")])
        XCTAssertEqual(texts(transcript), ["Run it", "Text", "Input", "in", "Output", "all"])
    }

    func testTheKeyboardStaysInTheTranscriptWhenACallLosesItsDetails() throws {
        let transcript = present()
        transcript.show(long(20) + [call(output: "ok")])
        let expander = try XCTUnwrap(transcript.rows[20].toolCard?.disclosure).widget
        gtk_widget_activate(expander)
        pump()
        let text = try XCTUnwrap(all(gtk_text_view_get_type(), in: expander).first)
        XCTAssertNotEqual(gtk_widget_grab_focus(text), 0)
        transcript.show(long(20) + [call()])
        XCTAssertTrue(transcript.hasFocus, "from a text in it")
        transcript.show(long(20) + [call(output: "ok")])
        XCTAssertNotEqual(gtk_widget_grab_focus(try XCTUnwrap(transcript.rows[20].toolCard?.disclosure).widget), 0)
        transcript.show(long(20) + [call()])
        XCTAssertTrue(transcript.hasFocus, "from its line")
    }

    func testACompactCallHasNoCard() {
        let transcript = present(["toolCalls": "collapsed"])
        transcript.show([call()])
        XCTAssertEqual(gtk_widget_has_css_class(transcript.rows[0].widget, ChatGtkStyle.tool), 0)
    }

    // MARK: - Thoughts

    func testAThoughtIsFoldedUnlessTheConfigurationSaysOtherwise() throws {
        let transcript = present()
        transcript.show([thought("", isStreaming: true)])
        XCTAssertEqual(texts(transcript), ["Thinking\u{2026}"])
        let card = try XCTUnwrap(transcript.rows[0].thoughtCard)
        gtk_widget_activate(card.widget)
        XCTAssertEqual(texts(transcript), ["Thinking\u{2026}", "\u{2026}"])
        transcript.show([thought("Let me *see*", isStreaming: true)])
        XCTAssertEqual(texts(transcript), ["Thinking\u{2026}", "Let me see"])
        transcript.show([thought("Let me *see* it")])
        XCTAssertEqual(texts(transcript), ["Thoughts", "Let me see it"])
        // Unfolded, an expander without a name is named after all of its text.
        XCTAssertNotEqual(gtk_test_accessible_has_property(OpaquePointer(card.widget), GTK_ACCESSIBLE_PROPERTY_LABEL), 0)
        gtk_widget_activate(card.widget)
        XCTAssertNil(card.markdown)
        transcript.look = ChatGtkRowLook(ChatConfiguration(dictionary: ["surfaces": ["thoughts": "inline"]], logger: SilentLogger()))
        XCTAssertEqual(texts(transcript), ["Thoughts", "Let me see it"])
    }

    // MARK: - The place and the keyboard

    private func long(_ count: Int) -> [ChatItem] {
        (0..<count).map { .message(ChatMessage(id: "m\($0)", role: .agent, text: "Message \($0)", isStreaming: false)) }
    }

    func testAnUnfoldedCallStaysInViewFromItsBeginning() throws {
        let transcript = present()
        let output = (1...80).map { "line \($0)" }.joined(separator: "\n")
        transcript.show(long(20) + [call(output: output)])
        pump()
        XCTAssertTrue(transcript.isFollowing)
        let row = transcript.rows[20]
        gtk_widget_activate(try XCTUnwrap(row.toolCard?.disclosure).widget)
        pump(300)
        XCTAssertGreaterThan(gtk_widget_get_height(row.widget), 400, "higher than the window")
        XCTAssertEqual(top(row, transcript), 12, accuracy: 1)
        assertTheRowsAreInPlace(transcript)
        XCTAssertFalse(transcript.isFollowing)
        transcript.follow()
        pump()
        XCTAssertTrue(transcript.isFollowing)
        XCTAssertLessThan(top(row, transcript), 0)
    }

    func testAShortOneThatIsUnfoldedKeepsTheEndFollowed() throws {
        let transcript = present()
        transcript.show(long(20) + [call(output: "ok")])
        pump()
        gtk_widget_activate(try XCTUnwrap(transcript.rows[20].toolCard?.disclosure).widget)
        pump(300)
        XCTAssertTrue(transcript.isFollowing)
        XCTAssertGreaterThan(top(transcript.rows[20], transcript), 12)
        assertTheRowsAreInPlace(transcript)

        let text = (1...100).map { "line \($0)" }.joined(separator: "\n\n")
        transcript.show(transcript.rows.map(\.item) + [.message(ChatMessage(id: "end", role: .agent, text: text, isStreaming: false))])
        pump(300)
        XCTAssertTrue(transcript.isFollowing)
        assertTheRowsAreInPlace(transcript)
    }

    /// The unfolding counts, and not what grows during it or after it.
    func testTheEndIsFollowedOnAfterAnUnfolding() throws {
        let transcript = present()
        func items(_ lines: Int, output: Int = 1) -> [ChatItem] {
            func text(_ count: Int, _ separator: String) -> String { (0..<count).map { "line \($0)" }.joined(separator: separator) }
            return long(20) + [call(status: .inProgress, output: text(output, "\n")),
                               .message(ChatMessage(id: "end", role: .agent, text: text(lines, "\n\n"), isStreaming: true))]
        }
        transcript.show(items(1))
        pump()
        let disclosure = try XCTUnwrap(transcript.rows[20].toolCard?.disclosure)
        gtk_widget_activate(disclosure.widget)
        for lines in 2...40 {
            transcript.show(items(lines))
            pump(10)
        }
        pump(400)
        XCTAssertTrue(transcript.isFollowing, "a message grows at once")
        XCTAssertLessThan(top(transcript.rows[20], transcript), 0)
        assertTheRowsAreInPlace(transcript)

        gtk_widget_activate(disclosure.widget)
        transcript.show(items(1))
        pump(1200)
        gtk_widget_activate(disclosure.widget)
        pump(1200)
        XCTAssertTrue(transcript.isFollowing)
        transcript.show(items(1, output: 60))
        pump(1200)
        XCTAssertTrue(transcript.isFollowing, "its own output grows later")
        XCTAssertLessThan(top(transcript.rows[20], transcript), 0)
        assertTheRowsAreInPlace(transcript)
    }

    /// A row that goes while it unfolds is not asked for its place any more: its widget is gone.
    func testARowThatGoesWhileItUnfoldsIsLetGo() throws {
        let transcript = present()
        transcript.show(long(20) + [call(output: "ok")])
        pump()
        weak let row = transcript.rows[20]
        gtk_widget_activate(try XCTUnwrap(row?.toolCard?.disclosure).widget)
        transcript.show(long(20))
        XCTAssertNil(row)
        pump(400)
        XCTAssertTrue(transcript.isFollowing)
    }

    /// Nothing has moved since a call was unfolded. A change above it does not move what the reader sees.
    func testTheRowsStayInPlaceLongAfterAnUnfolding() throws {
        try assertTheRowsStayInPlace(afterAnUnfolding: 1500)
    }

    /// The same once the unfolded call has settled, but before the second that ends it anyway.
    func testTheRowsStayInPlaceOnceAnUnfoldingHasSettled() throws {
        try assertTheRowsStayInPlace(afterAnUnfolding: 500)
    }

    private func assertTheRowsStayInPlace(afterAnUnfolding milliseconds: Int, line: UInt = #line) throws {
        let transcript = present()
        let last = call(output: (1...80).map { "line \($0)" }.joined(separator: "\n"))
        transcript.show(long(20) + [last])
        pump()
        gtk_widget_activate(try XCTUnwrap(transcript.rows[20].toolCard?.disclosure, line: line).widget)
        pump(milliseconds)
        XCTAssertFalse(transcript.isFollowing, line: line)
        let before = top(transcript.rows[20], transcript)
        let longer = (1...10).map { "line \($0)" }.joined(separator: "\n\n")
        transcript.show([.message(ChatMessage(id: "m0", role: .agent, text: longer, isStreaming: false))] + long(20).dropFirst() + [last])
        pump(300)
        XCTAssertGreaterThan(gtk_widget_get_height(transcript.rows[0].widget), 150, "it has grown", line: line)
        XCTAssertEqual(top(transcript.rows[20], transcript), before, accuracy: 1, line: line)
        assertTheRowsAreInPlace(transcript, line: line)
    }

    /// While a request waits, each change shows before the user can answer. Without one an output may wait for its turn.
    func testTheDetailsAreShownAtOnceWhileARequestWaits() throws {
        let transcript = present()
        transcript.show([call(status: .inProgress, output: "0")])
        let card = try XCTUnwrap(transcript.rows[0].toolCard)
        card.setRequest(.init(isAtLength: true, isWaiting: true))
        for step in 1...20 {
            let lines = (0...step * 50).map { "line \($0)" }.joined(separator: "\n")
            transcript.show([call(status: .inProgress, output: lines)])
            XCTAssertEqual(texts(transcript).last, lines, "step \(step)")
        }
    }

    func testTheKeyboardStaysAtACallThatIsFolded() throws {
        let transcript = present()
        transcript.show(long(20) + [call(output: "ok")])
        let expander = try XCTUnwrap(transcript.rows[20].toolCard?.disclosure).widget
        gtk_widget_activate(expander)
        pump()
        let text = try XCTUnwrap(all(gtk_text_view_get_type(), in: expander).first)
        XCTAssertNotEqual(gtk_widget_grab_focus(text), 0)
        gtk_widget_activate(expander)
        XCTAssertNotEqual(gtk_widget_is_focus(expander), 0)
    }
}

private extension String {
    func trimmingSpace() -> String {
        var scalars = Substring(self).unicodeScalars
        while let last = scalars.last, last.properties.isWhitespace {
            scalars.removeLast()
        }
        return String(scalars)
    }
}
