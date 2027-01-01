// Tests/ChatViewTests/Gtk/ChatGtkViewTests.swift
//
// The GTK view in a window: which rows it makes, how they follow the store, how the end is followed, and when the
// session starts and stops. They need a display, and skip themselves without one.

import CChatViewGtk
import FoundationEssentials
import Glibc
import RichText
import XCTest
@_spi(ChatViewHost) @testable import ChatView

@MainActor
private var displayOpened: Bool?

/// Asked once for the whole run: after a failed gtk_init_check, GTK aborts on the next one.
@MainActor
func gtkDisplay() -> Bool {
    if let known = displayOpened {
        return known
    }
    let opened = gtk_init_check() != 0
    displayOpened = opened
    return opened
}

private struct SilentLogger: ChatLogger {
    func log(_ message: String, _ level: ChatLogLevel) {}
}

/// The host's channels.
@MainActor
private final class Host: ChatContentSource {
    private var content: [Int: (Any?) -> Void] = [:]
    private var next = 0
    var transcript: Any?
    var config: Any?
    private var append: ((Any?) -> Void)?

    func observeChatContent(_ handler: @escaping (Any?) -> Void) -> ChatObservation {
        next += 1
        content[next] = handler
        handler(transcript)
        return ChatObservation {}
    }

    func observeChatConfig(_ handler: @escaping (Any?) -> Void) -> ChatObservation {
        handler(config)
        return ChatObservation {}
    }

    func observeChatAppend(_ handler: @escaping (Any?) -> Void) -> ChatObservation {
        append = handler
        return ChatObservation {}
    }

    func replace(_ json: String) {
        transcript = json
        for handler in content.values {
            handler(json)
        }
    }

    func append(_ json: String) {
        append?(json)
    }

    /// Lets go of what the store gave it.
    func forget() {
        content = [:]
        append = nil
    }
}

/// A transport that says how often it was started and stopped.
private final class CountingTransport: ChatTransport, @unchecked Sendable {
    @MainActor static var made = 0
    @MainActor static var stopped = 0

    let events = AsyncStream<ChatEvent> { _ in }
    func start() async {}
    func send(_ command: ChatCommand) async {}
    func stop() async {
        await MainActor.run { Self.stopped += 1 }
    }
}

@MainActor
final class ChatGtkViewTests: XCTestCase {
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

    /// Runs the main loop, for layout and drawing.
    private func pump(_ milliseconds: Int = 120) {
        let end = g_get_monotonic_time() + gint64(milliseconds) * 1000
        while g_get_monotonic_time() < end {
            if g_main_context_iteration(nil, 0) == 0 {
                g_usleep(500)
            }
        }
    }

    private func present(_ view: ChatGtkView, width: Int32 = 500, height: Int32 = 400) -> Widget {
        let window = gtk_window_new()!
        gtk_window_set_default_size(window.cast(to: GtkWindow.self), width, height)
        gtk_window_set_child(window.cast(to: GtkWindow.self), Widget(view.widget))
        gtk_window_present(window.cast(to: GtkWindow.self))
        windows.append(window)
        pump(250)
        return window
    }

    private func message(_ id: String, _ text: String, role: ChatRole = .agent, isStreaming: Bool = false) -> ChatItem {
        .message(ChatMessage(id: id, role: role, text: text, isStreaming: isStreaming))
    }

    private func json(_ items: [ChatItem]) throws -> String {
        let list = try items.map { String(decoding: try JSONEncoder().encode($0), as: UTF8.self) }
        return "{\"version\": 2, \"items\": [\(list.joined(separator: ","))]}"
    }

    private func long(_ count: Int) -> [ChatItem] {
        (0..<count).map { message("m\($0)", "Message \($0), with some text in it.") }
    }

    private func configuration(_ values: [String: Any] = [:]) -> ChatConfiguration {
        ChatConfiguration(dictionary: values.merging(["readOnly": true]) { mine, _ in mine }, logger: SilentLogger())
    }

    private func view(_ host: Host, _ values: [String: Any] = [:]) -> ChatGtkView {
        ChatGtkView(configuration: configuration(values), logger: SilentLogger(), contentSource: host)
    }

    /// How far the end is below what is seen.
    private func below(_ view: ChatGtkView) -> Double {
        let adjustment = view.transcript.adjustment
        return gtk_adjustment_get_upper(adjustment) - gtk_adjustment_get_page_size(adjustment) - gtk_adjustment_get_value(adjustment)
    }

    /// How far the rows are from where the scroll bar says.
    private func misplacement(_ view: ChatGtkView) -> Double {
        var bounds = graphene_rect_t()
        let column = view.transcript.rows.first.flatMap { gtk_widget_get_parent($0.widget) }
        guard gtk_widget_compute_bounds(column, view.transcript.widget, &bounds) != 0 else {
            return .infinity
        }
        return abs(Double(bounds.origin.y) + gtk_adjustment_get_value(view.transcript.adjustment))
    }

    /// The rows' widgets as GTK has them.
    private func children(_ transcript: ChatGtkTranscript) -> [Widget] {
        var result: [Widget] = []
        var child = transcript.rows.first.flatMap { gtk_widget_get_first_child(gtk_widget_get_parent($0.widget)) }
        while let current = child {
            result.append(current)
            child = gtk_widget_get_next_sibling(current)
        }
        return result
    }

    private func labels(in widget: Widget) -> [String] {
        if g_type_check_instance_is_a(UnsafeMutableRawPointer(widget).assumingMemoryBound(to: GTypeInstance.self), gtk_label_get_type()) != 0 {
            return [String(cString: gtk_label_get_text(OpaquePointer(widget)))]
        }
        var result: [String] = []
        var child = gtk_widget_get_first_child(widget)
        while let current = child {
            result += labels(in: current)
            child = gtk_widget_get_next_sibling(current)
        }
        return result
    }

    // MARK: - Rows

    func testARowForEachKind() {
        let look = ChatGtkRowLook(configuration(["appearance": ["showRoleLabels": true]]))
        let transcript = ChatGtkTranscript(look: look)
        g_object_ref_sink(UnsafeMutableRawPointer(transcript.widget))
        defer { g_object_unref(UnsafeMutableRawPointer(transcript.widget)) }
        transcript.show([
            message("1", "Hello", role: .local),
            message("2", "", isStreaming: true),
            .system(id: "3", text: "A notice"),
            .error(id: "4", text: "It failed"),
            .thought(ChatMessage(id: "5", role: .agent, text: "hm", isStreaming: false)),
        ])
        XCTAssertEqual(transcript.rows.map { labels(in: $0.widget) },
                       [["You"], ["Agent", "\u{2026}"], ["A notice"], ["It failed"], ["Thoughts"]])
        XCTAssertEqual(children(transcript), transcript.rows.map(\.widget))

        // The answer gets its text, and the place of the dots is taken.
        transcript.show([message("2", "Yes", isStreaming: true)])
        XCTAssertEqual(transcript.rows.map { labels(in: $0.widget) }, [["Agent"]])
        XCTAssertEqual(children(transcript).count, 1)

        // A restore brings it back with no text yet: the old text goes, and the dots come back.
        let row = transcript.rows[0].widget
        transcript.show([message("2", "", isStreaming: true)])
        XCTAssertEqual(transcript.rows[0].widget, row)
        XCTAssertNil(transcript.rows[0].card?.body)
        XCTAssertEqual(labels(in: row), ["Agent", "\u{2026}"])
        transcript.show([message("2", "Yes", isStreaming: true)])
        XCTAssertNotNil(transcript.rows[0].card?.body, "the same text as before shows again")
        XCTAssertEqual(labels(in: row), ["Agent"])
    }

    func testOnlyWhatChangedIsMadeAnew() {
        let transcript = ChatGtkTranscript(look: ChatGtkRowLook(configuration()))
        g_object_ref_sink(UnsafeMutableRawPointer(transcript.widget))
        defer { g_object_unref(UnsafeMutableRawPointer(transcript.widget)) }
        func ids() -> [String] { transcript.rows.map(\.item.id) }

        transcript.show([message("a", "1"), message("b", "2"), message("c", "3"), .system(id: "d", text: "4")])
        let first = Dictionary(uniqueKeysWithValues: transcript.rows.map { ($0.item.id, $0.widget) })

        // One changes, one goes, one comes in between, two change places.
        transcript.show([message("c", "3"), message("a", "1 and more"), message("e", "5"), .system(id: "d", text: "four")])
        XCTAssertEqual(ids(), ["c", "a", "e", "d"])
        XCTAssertEqual(children(transcript), transcript.rows.map(\.widget))
        XCTAssertEqual(transcript.rows.map(\.item), [message("c", "3"), message("a", "1 and more"), message("e", "5"), .system(id: "d", text: "four")])
        for (index, id) in [(0, "c"), (1, "a"), (3, "d")] {
            XCTAssertEqual(transcript.rows[index].widget, first[id], id)
        }
        XCTAssertEqual(labels(in: transcript.rows[3].widget), ["four"])

        // The same id with another kind, an error in a caption's place, another role, and one id twice.
        transcript.show([.system(id: "c", text: "now a notice"), .error(id: "d", text: "bad"), message("a", "x", role: .local), message("a", "y")])
        XCTAssertEqual(ids(), ["c", "d", "a", "a"])
        XCTAssertEqual(children(transcript), transcript.rows.map(\.widget))
        XCTAssertEqual(labels(in: transcript.rows[0].widget), ["now a notice"])
        transcript.show([message("a", "y"), message("a", "z")])
        XCTAssertEqual(children(transcript), transcript.rows.map(\.widget))
        transcript.show([])
        XCTAssertTrue(transcript.rows.isEmpty)
    }

    func testANewLookMakesTheRowsAnew() throws {
        let host = Host()
        host.transcript = try json([message("a", "Hello", role: .local)])
        let view = view(host, ["appearance": ["showRoleLabels": false]])
        _ = present(view)
        XCTAssertEqual(labels(in: view.transcript.rows[0].widget), [])
        let labeled = configuration(["appearance": ["showRoleLabels": true], "roles": ["local": ["label": "Me", "tint": "blue"]]])
        view.configuration = labeled
        XCTAssertEqual(labels(in: view.transcript.rows[0].widget), ["Me"])
        let row = view.transcript.rows[0].widget
        view.configuration = labeled
        XCTAssertEqual(view.transcript.rows[0].widget, row, "the same look changes nothing")
    }

    func testALinkOpensOnlyWhenAllowed() throws {
        let host = Host()
        host.transcript = try json([message("a", "[a link](https://example.com/x)")])
        let view = view(host)
        var asked: [String] = []
        view.allowsLink = { url in
            asked.append(url.absoluteString)
            return false
        }
        _ = present(view)
        let card = try XCTUnwrap(view.transcript.rows[0].card)
        let body = try XCTUnwrap(card.body)
        body.openLink(URL(string: "https://example.com/x")!, body)
        XCTAssertEqual(asked, ["https://example.com/x"])
    }

    func testTheHostOpensAnAllowedLinkWhenItSaysHow() throws {
        let host = Host()
        host.transcript = try json([message("a", "[a link](https://example.com/x)")])
        let view = view(host)
        var allowed = false
        var opened: [String] = []
        view.allowsLink = { _ in allowed }
        view.openLink = { opened.append($0.absoluteString) }
        _ = present(view)
        let card = try XCTUnwrap(view.transcript.rows[0].card)
        let body = try XCTUnwrap(card.body)
        body.openLink(URL(string: "https://example.com/refused")!, body)
        XCTAssertEqual(opened, [], "a link that may not open does not reach the host")
        allowed = true
        body.openLink(URL(string: "https://example.com/x")!, body)
        XCTAssertEqual(opened, ["https://example.com/x"])
    }

    func testWhatAScreenReaderIsTold() throws {
        let transcript = ChatGtkTranscript(look: ChatGtkRowLook(configuration(["appearance": ["showRoleLabels": true]])))
        g_object_ref_sink(UnsafeMutableRawPointer(transcript.widget))
        defer { g_object_unref(UnsafeMutableRawPointer(transcript.widget)) }
        transcript.show([message("1", "Hello"), .error(id: "2", text: "It failed")])
        let message = transcript.rows[0].widget
        XCTAssertEqual(gtk_accessible_get_accessible_role(OpaquePointer(message)), GTK_ACCESSIBLE_ROLE_ARTICLE)
        XCTAssertNotEqual(gtk_test_accessible_has_property(OpaquePointer(message), GTK_ACCESSIBLE_PROPERTY_LABEL), 0)
        let title = try XCTUnwrap(gtk_widget_get_first_child(message))
        XCTAssertEqual(gtk_accessible_get_accessible_role(OpaquePointer(title)), GTK_ACCESSIBLE_ROLE_PRESENTATION, "the role is said once")
        let icon = try XCTUnwrap(gtk_widget_get_first_child(transcript.rows[1].widget))
        XCTAssertEqual(gtk_accessible_get_accessible_role(OpaquePointer(icon)), GTK_ACCESSIBLE_ROLE_IMG)
        XCTAssertNotEqual(gtk_test_accessible_has_property(OpaquePointer(icon), GTK_ACCESSIBLE_PROPERTY_LABEL), 0)
    }

    /// Without libadwaita, on the window's color of GTK's own theme, light and dark.
    func testAnErrorCanBeRead() throws {
        let settings = UnsafeMutableRawPointer(gtk_settings_get_default()!).assumingMemoryBound(to: GObject.self)
        func setDark(_ dark: Bool) {
            var value = GValue()
            g_value_init(&value, GType(5 << G_TYPE_FUNDAMENTAL_SHIFT))   // G_TYPE_BOOLEAN
            g_value_set_boolean(&value, dark ? 1 : 0)
            g_object_set_property(settings, "gtk-application-prefer-dark-theme", &value)
            g_value_unset(&value)
        }
        func luminance(_ color: GdkRGBA) -> Double {
            func linear(_ value: Float) -> Double {
                let value = Double(value)
                return value <= 0.04045 ? value / 12.92 : exp(log((value + 0.055) / 1.055) * 2.4)
            }
            return 0.2126 * linear(color.red) + 0.7152 * linear(color.green) + 0.0722 * linear(color.blue)
        }
        defer { setDark(false) }
        let host = Host()
        host.transcript = try json([.error(id: "1", text: "It failed")])
        let view = view(host)
        let window = present(view)
        var plainTexts: [Double] = []
        for dark in [false, true] {
            setDark(dark)
            pump(300)
            // The windows' colors in GTK's theme, #353535 and #f6f5f4.
            let gray: Float = dark ? 0.208 : 0.961
            var text = GdkRGBA()
            gtk_widget_get_color(view.transcript.rows[0].widget, &text)
            var plain = GdkRGBA()
            gtk_widget_get_color(window, &plain)
            plainTexts.append(luminance(plain))
            let (a, b) = (luminance(GdkRGBA(red: gray, green: gray, blue: gray, alpha: 1)), luminance(text))
            XCTAssertGreaterThan((max(a, b) + 0.05) / (min(a, b) + 0.05), 4.5, dark ? "dark" : "light")
            XCTAssertGreaterThan(text.red, text.green + 0.2, "still red")
        }
        XCTAssertGreaterThan(plainTexts[1], plainTexts[0] * 4, "the theme did change")
    }

    func testTheTextHasNoSpaceBelowIt() throws {
        let host = Host()
        host.transcript = try json([message("a", "One line"), message("b", "- One item"), message("c", "# One title"), message("d", "Two\n\nblocks")])
        let view = view(host)
        _ = present(view)
        func height(_ index: Int) throws -> Int32 {
            gtk_widget_get_height(Widget(try XCTUnwrap(view.transcript.rows[index].card?.body).widget))
        }
        // As high as a plain label with one line of text.
        let label = gtk_label_new("One line")!
        g_object_ref_sink(UnsafeMutableRawPointer(label))
        defer { g_object_unref(UnsafeMutableRawPointer(label)) }
        var line: Int32 = 0
        gtk_widget_measure(label, GTK_ORIENTATION_VERTICAL, -1, nil, &line, nil, nil)
        XCTAssertEqual(try height(0), line, accuracy: 2)
        XCTAssertEqual(try height(1), line, accuracy: 2)
        XCTAssertGreaterThan(try height(3), 2 * line + 4, "the space between two blocks stays")
    }

    // MARK: - Following the end

    func testTheEndIsFollowed() throws {
        let host = Host()
        host.transcript = try json(long(60))
        let view = view(host)
        _ = present(view)
        XCTAssertEqual(view.transcript.rows.count, 60)
        XCTAssertGreaterThan(gtk_adjustment_get_upper(view.transcript.adjustment), 2000)
        XCTAssertEqual(below(view), 0, accuracy: 1, "a conversation opens at its end")

        host.append(try JSONEncoder().string(message("new", String(repeating: "One more message. ", count: 40))))
        pump()
        XCTAssertEqual(view.transcript.rows.last?.item.id, "new")
        XCTAssertEqual(below(view), 0, accuracy: 1)
        XCTAssertEqual(gtk_widget_get_visible(view.transcript.jumpButton), 0)
    }

    func testAReaderIsLeftAlone() throws {
        let host = Host()
        host.transcript = try json(long(60))
        let view = view(host)
        _ = present(view)
        let adjustment = view.transcript.adjustment

        // A small step up is enough, though the end is still near.
        gtk_adjustment_set_value(adjustment, gtk_adjustment_get_value(adjustment) - 10)
        XCTAssertFalse(view.transcript.isFollowing)
        let place = gtk_adjustment_get_value(adjustment)
        host.append(try JSONEncoder().string(message("new", String(repeating: "One more message. ", count: 40))))
        pump()
        XCTAssertEqual(gtk_adjustment_get_value(adjustment), place, accuracy: 0.5)
        XCTAssertEqual(gtk_widget_get_visible(view.transcript.jumpButton), 1)

        // Down, but not to the end: still reading.
        gtk_adjustment_set_value(adjustment, place + 5)
        XCTAssertFalse(view.transcript.isFollowing)

        // The button.
        click(view.transcript.jumpButton)
        pump(30)
        XCTAssertTrue(view.transcript.isFollowing)
        XCTAssertEqual(below(view), 0, accuracy: 1)
        XCTAssertEqual(gtk_widget_get_visible(view.transcript.jumpButton), 0)

        // Up and back down by hand.
        gtk_adjustment_set_value(adjustment, 300)
        XCTAssertFalse(view.transcript.isFollowing)
        gtk_adjustment_set_value(adjustment, gtk_adjustment_get_upper(adjustment))
        XCTAssertTrue(view.transcript.isFollowing)
    }

    func testAShorterConversationIsNotTheReader() throws {
        let transcript = ChatGtkTranscript(look: ChatGtkRowLook(configuration()))
        let window = gtk_window_new()!
        gtk_window_set_default_size(window.cast(to: GtkWindow.self), 500, 400)
        gtk_window_set_child(window.cast(to: GtkWindow.self), transcript.widget)
        gtk_window_present(window.cast(to: GtkWindow.self))
        windows.append(window)
        transcript.show(long(60))
        pump(250)

        // Followed and shorter: at the end. Then the reader is up and it gets shorter below: no following.
        transcript.show(long(40))
        pump()
        XCTAssertTrue(transcript.isFollowing)
        gtk_adjustment_set_value(transcript.adjustment, 400)
        transcript.show(long(20))
        pump()
        XCTAssertFalse(transcript.isFollowing)
        // All of it in sight.
        transcript.show(long(2))
        pump()
        XCTAssertTrue(transcript.isFollowing)
        transcript.show(long(60))
        pump()
        XCTAssertEqual(gtk_adjustment_get_upper(transcript.adjustment) - gtk_adjustment_get_page_size(transcript.adjustment)
                       - gtk_adjustment_get_value(transcript.adjustment), 0, accuracy: 1)
    }

    /// No drawn frame of a growing answer shows anything but its end.
    func testNoFrameLagsBehindAStream() async throws {
        let host = Host()
        host.transcript = try json(long(60))
        let view = view(host)
        let window = present(view)
        var frames = 0
        var behind: [Double] = []
        var misplaced: [Double] = []
        let clock = UnsafeMutableRawPointer(gtk_widget_get_frame_clock(window)!)
        ChatGtkSignals.on(clock, "after-paint") { [weak self, weak view] in
            guard let self, let view else { return }
            frames += 1
            behind.append(below(view))
            misplaced.append(misplacement(view))
        }
        var text = ""
        let before = gtk_adjustment_get_upper(view.transcript.adjustment)
        view.store.route(.messageStart(itemID: "s", role: .agent))
        for index in 0..<40 {
            text = "Part \(index) of an answer that goes on for a while. "
            view.store.route(.messageDelta(itemID: "s", text: text))
            pump(20)
            // The store applies the text in a task, and pump() runs GLib's loop only.
            try await Task.sleep(for: .milliseconds(1))
        }
        try await settle()
        XCTAssertGreaterThan(gtk_adjustment_get_upper(view.transcript.adjustment), before + 100, "the answer grew")
        XCTAssertGreaterThan(frames, 5)
        XCTAssertLessThanOrEqual(behind.max() ?? .infinity, 1)
        XCTAssertLessThanOrEqual(misplaced.max() ?? .infinity, 1, "the rows are drawn where the scroll bar says")
        XCTAssertEqual(view.transcript.rows.filter { $0.item.id == "s" }.count, 1)
    }

    /// Work that takes long is followed by a pause, after which only the latest runs.
    func testTheLongerItTakesTheLessOftenItRuns() {
        let pace = ChatGtkPace()
        var ran: [(name: Int, at: gint64)] = []
        func work(_ name: Int) -> @MainActor () -> Void {
            {
                ran.append((name, g_get_monotonic_time()))
                let end = g_get_monotonic_time() + 30_000
                while g_get_monotonic_time() < end {}
            }
        }
        pace.run(work(1))
        pace.run(work(2))
        pace.run(work(3))
        XCTAssertEqual(ran.map(\.name), [1], "the first runs at once")
        pump(250)
        XCTAssertEqual(ran.map(\.name), [1, 3])
        // From start to start: 30 ms of work and a pause of 60, less what the thread did not get of its processor.
        XCTAssertGreaterThan(ran[1].at - ran[0].at, 60_000)
        pace.run(work(4))
        pace.run(work(5))
        pace.cancel()
        pump(250)
        XCTAssertEqual(ran.map(\.name).last, 4, "what is canceled does not run")
    }

    func testTheLastTextOfAnAnswerIsShownAtOnce() throws {
        let paragraph = "A paragraph with **bold** text and `code`, which goes on for a while.\n\n"
        let card = ChatGtkMessageCard(ChatMessage(id: "a", role: .agent, text: "", isStreaming: true),
                                      look: ChatGtkRowLook(configuration())) { _ in true }
        g_object_ref_sink(UnsafeMutableRawPointer(card.widget))
        defer { g_object_unref(UnsafeMutableRawPointer(card.widget)) }
        func show(_ count: Int, isStreaming: Bool) {
            _ = card.update(ChatMessage(id: "a", role: .agent, text: String(repeating: paragraph, count: count), isStreaming: isStreaming))
        }
        // 30 KB each time: the second has to wait, and comes though nothing follows it.
        show(400, isStreaming: true)
        let first = card.shownText?.count
        show(410, isStreaming: true)
        XCTAssertEqual(card.shownText?.count, first)
        pump(1200)
        XCTAssertEqual(card.shownText?.count, 410 * paragraph.count)

        show(420, isStreaming: true)
        show(430, isStreaming: true)
        show(440, isStreaming: false)
        XCTAssertEqual(card.shownText?.count, 440 * paragraph.count)
        pump(1200)
        XCTAssertEqual(card.shownText?.count, 440 * paragraph.count, "nothing older comes after it")
    }

    func testAnotherConversationStartsAtItsEnd() throws {
        let host = Host()
        host.transcript = try json(long(60))
        let view = view(host)
        _ = present(view)
        gtk_adjustment_set_value(view.transcript.adjustment, 100)
        XCTAssertFalse(view.transcript.isFollowing)
        host.replace(try json((0..<50).map { message("other\($0)", "Another conversation, line \($0).") }))
        pump(200)
        XCTAssertEqual(view.transcript.rows.first?.item.id, "other0")
        XCTAssertTrue(view.transcript.isFollowing)
        XCTAssertEqual(below(view), 0, accuracy: 1)
    }

    /// GTK scrolls to a widget that takes the focus. Text that is in sight already must not move under the pointer, and the
    /// Tab key still brings what it comes to into view.
    func testAClickIntoAMessageDoesNotScroll() throws {
        let host = Host()
        host.transcript = try json(long(20) + [message("tall", (0..<60).map { "Line \($0) of a long answer." }.joined(separator: "\n\n"))])
        let view = view(host)
        _ = present(view)
        XCTAssertEqual(below(view), 0, accuracy: 1)
        let body = try XCTUnwrap(view.transcript.rows.last?.card?.body)
        view.transcript.keepPlaceForClick()
        gtk_widget_grab_focus(Widget(body.widget))
        pump(400)
        XCTAssertEqual(below(view), 0, accuracy: 1)
        XCTAssertTrue(view.transcript.isFollowing)
        gtk_widget_grab_focus(Widget(try XCTUnwrap(view.transcript.rows.first?.card?.body).widget))
        pump(400)
        XCTAssertLessThan(gtk_adjustment_get_value(view.transcript.adjustment), 100)
    }

    // MARK: - Session

    func testTheSessionLastsAsLongAsTheViewIsInTheWindow() async throws {
        ChatTransportRegistry.shared.register("counting") { _, _ in
            CountingTransport.made += 1
            return CountingTransport()
        }
        CountingTransport.made = 0
        CountingTransport.stopped = 0
        let host = Host()
        host.config = ["protocol": "counting", "transport": [:] as [String: Any]] as [String: Any]
        let view = ChatGtkView(configuration: ChatConfiguration(dictionary: [:], logger: SilentLogger()),
                               logger: SilentLogger(), contentSource: host)
        XCTAssertEqual(CountingTransport.made, 0, "not before it shows")

        let stack = gtk_stack_new()!
        gtk_stack_add_named(OpaquePointer(stack), Widget(view.widget), "chat")
        gtk_stack_add_named(OpaquePointer(stack), gtk_label_new("other"), "other")
        let window = gtk_window_new()!
        windows.append(window)
        gtk_window_set_child(window.cast(to: GtkWindow.self), stack)
        gtk_window_present(window.cast(to: GtkWindow.self))
        pump()
        XCTAssertEqual(CountingTransport.made, 1)

        gtk_stack_set_visible_child_name(OpaquePointer(stack), "other")
        try await settle()
        XCTAssertEqual(CountingTransport.stopped, 0, "a hidden page keeps the session")
        gtk_stack_set_visible_child_name(OpaquePointer(stack), "chat")
        try await settle()

        // To another parent, in one turn.
        gtk_stack_remove(OpaquePointer(stack), Widget(view.widget))
        gtk_window_set_child(window.cast(to: GtkWindow.self), Widget(view.widget))
        try await settle()
        XCTAssertEqual(CountingTransport.stopped, 0, "a move keeps the session")
        XCTAssertEqual(CountingTransport.made, 1)

        gtk_window_set_child(window.cast(to: GtkWindow.self), nil)
        try await settle()
        XCTAssertEqual(CountingTransport.stopped, 1, "the widget left the window")

        gtk_window_set_child(window.cast(to: GtkWindow.self), Widget(view.widget))
        try await settle()
        XCTAssertEqual(CountingTransport.made, 2, "and came back")
    }

    /// The host puts it into its window in the middle of its own work, and must not be called back there.
    func testTheSessionStartsAfterTheHostsCall() throws {
        CountingTransport.made = 0
        ChatTransportRegistry.shared.register("counting") { _, _ in
            CountingTransport.made += 1
            return CountingTransport()
        }
        let window = gtk_window_new()!
        windows.append(window)
        let box = gtk_box_new(GTK_ORIENTATION_VERTICAL, 0)!
        gtk_window_set_child(window.cast(to: GtkWindow.self), box)
        gtk_window_set_default_size(window.cast(to: GtkWindow.self), 500, 400)
        gtk_window_present(window.cast(to: GtkWindow.self))
        pump(250)

        let host = Host()
        host.transcript = try json(long(60))
        host.config = ["protocol": "counting", "transport": [:] as [String: Any]] as [String: Any]
        let view = ChatGtkView(configuration: ChatConfiguration(dictionary: [:], logger: SilentLogger()),
                               logger: SilentLogger(), contentSource: host)
        var rowsInFrames: [Int] = []
        ChatGtkSignals.on(UnsafeMutableRawPointer(gtk_widget_get_frame_clock(window)!), "after-paint") { [weak view] in
            if let view {
                rowsInFrames.append(view.transcript.rows.count)
            }
        }
        gtk_box_append(box.cast(to: GtkBox.self), Widget(view.widget))
        XCTAssertNotEqual(gtk_widget_get_realized(Widget(view.widget)), 0)
        XCTAssertEqual(CountingTransport.made, 0)
        XCTAssertTrue(view.transcript.rows.isEmpty)
        pump()
        XCTAssertEqual(CountingTransport.made, 1)
        XCTAssertEqual(rowsInFrames.first, 60, "no frame without the rows")

        // In and out again in one turn: no session.
        let other = ChatGtkView(configuration: ChatConfiguration(dictionary: [:], logger: SilentLogger()),
                                logger: SilentLogger(), contentSource: host)
        gtk_box_append(box.cast(to: GtkBox.self), Widget(other.widget))
        gtk_box_remove(box.cast(to: GtkBox.self), Widget(other.widget))
        pump()
        XCTAssertEqual(CountingTransport.made, 1)
    }

    func testNothingIsLeftOfAClosedWindow() async throws {
        CountingTransport.stopped = 0
        ChatTransportRegistry.shared.register("counting") { _, _ in CountingTransport() }
        let host = Host()
        host.transcript = try json(long(5))
        host.config = ["protocol": "counting", "transport": [:] as [String: Any]] as [String: Any]
        weak var weakView: ChatGtkView?
        weak var weakStore: ChatStore?
        do {
            let view = ChatGtkView(configuration: ChatConfiguration(dictionary: [:], logger: SilentLogger()),
                                   logger: SilentLogger(), contentSource: host)
            weakView = view
            weakStore = view.store
            _ = present(view)
        }
        XCTAssertNil(weakView, "the widget does not hold the view")
        gtk_window_destroy(windows.removeLast().cast(to: GtkWindow.self))
        try await settle()
        XCTAssertEqual(CountingTransport.stopped, 1, "the session stops though the view went first")
        host.forget()
        XCTAssertNil(weakStore)
    }

    private func settle() async throws {
        for _ in 0..<5 {
            pump(15)
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    // MARK: - Length

    func testALongConversation() async throws {
        let answer = "Here is what I found in **ChatStore.swift**:\n\n- the first item\n- the second with a [link](https://example.com)\n\n```swift\nlet value = 1\n```\n\nThe rest is as before."
        let items = (0..<2000).map { message("m\($0)", $0 % 2 == 0 ? "Message \($0)" : answer, role: $0 % 2 == 0 ? .local : .agent) }
        let host = Host()
        host.transcript = try json(items)
        let view = view(host)
        let start = g_get_monotonic_time()
        let window = gtk_window_new()!
        windows.append(window)
        gtk_window_set_default_size(window.cast(to: GtkWindow.self), 700, 800)
        gtk_window_set_child(window.cast(to: GtkWindow.self), Widget(view.widget))
        gtk_window_present(window.cast(to: GtkWindow.self))
        while view.transcript.rows.isEmpty || gtk_adjustment_get_upper(view.transcript.adjustment) < 100_000 {
            g_main_context_iteration(nil, 1)
        }
        let shown = g_get_monotonic_time()
        pump(1000)
        XCTAssertEqual(below(view), 0, accuracy: 1)
        var longest: gint64 = 0
        view.store.route(.messageStart(itemID: "s", role: .agent))
        for index in 0..<30 {
            view.store.route(.messageDelta(itemID: "s", text: "Part \(index) of an answer that goes on for a while. "))
            try await Task.sleep(for: .milliseconds(1))
            let end = g_get_monotonic_time() + 20_000
            while g_get_monotonic_time() < end {
                let turn = g_get_monotonic_time()
                if g_main_context_iteration(nil, 0) != 0 {
                    longest = max(longest, g_get_monotonic_time() - turn)
                }
            }
        }
        print("2,000 items: laid out after \((shown - start) / 1000) ms, longest turn while an answer streams \(longest / 1000) ms")
        // Far above what was measured, to catch only a cost that grows with the length.
        XCTAssertLessThan(longest, 100_000)
    }
}

private extension JSONEncoder {
    func string(_ item: ChatItem) throws -> String {
        String(decoding: try encode(item), as: UTF8.self)
    }
}

/// Emits the button's "clicked" (g_signal_emit is variadic, which Swift does not import).
@MainActor
func click(_ button: UnsafeMutablePointer<GtkWidget>) {
    var value = GValue()
    g_value_init(&value, gtk_button_get_type())
    g_value_set_object(&value, button)
    g_signal_emitv(&value, g_signal_lookup("clicked", gtk_button_get_type()), 0, nil)
    g_value_unset(&value)
}
