// Tests/ChatViewTests/Gtk/ChatGtkComposerTests.swift
//
// The composer in a window: what sends and what does not, when it is disabled, where the keyboard goes, and how high
// the field is. They need a display, and skip themselves without one.

import CChatViewGtk
import FoundationEssentials
import XCTest
@_spi(ChatViewHost) @testable import ChatView

private struct SilentLogger: ChatLogger {
    func log(_ message: String, _ level: ChatLogLevel) {}
}

@MainActor
private final class Host: ChatContentSource {
    var config: Any? = ["protocol": "composer-test", "transport": [:] as [String: Any]] as [String: Any]

    func observeChatContent(_ handler: @escaping (Any?) -> Void) -> ChatObservation {
        handler(nil)
        return ChatObservation {}
    }

    func observeChatConfig(_ handler: @escaping (Any?) -> Void) -> ChatObservation {
        handler(config)
        return ChatObservation {}
    }
}

/// Keeps what it is told.
private final class RecordingTransport: ChatTransport, @unchecked Sendable {
    @MainActor static var commands: [String] = []
    @MainActor static var reportsConnection = false

    let events = AsyncStream<ChatEvent> { _ in }
    let capabilities: ChatTransportCapabilities

    @MainActor init() {
        var capabilities = ChatTransportCapabilities()
        capabilities.typing = true
        capabilities.reportsConnectionState = Self.reportsConnection
        self.capabilities = capabilities
    }

    func start() async {}
    func stop() async {}
    func send(_ command: ChatCommand) async {
        let name = switch command {
        case .prompt(let text): "prompt \(text)"
        case .cancel: "cancel"
        case .setTyping(let isTyping): "typing \(isTyping)"
        default: "other"
        }
        await MainActor.run { Self.commands.append(name) }
    }
}

@MainActor
final class ChatGtkComposerTests: XCTestCase {
    private typealias Widget = UnsafeMutablePointer<GtkWidget>

    private var windows: [Widget] = []
    private let host = Host()

    override func setUp() async throws {
        try XCTSkipUnless(gtkDisplay(), "needs a display")
        RecordingTransport.commands = []
        RecordingTransport.reportsConnection = false
        ChatTransportRegistry.shared.register("composer-test") { _, _ in
            MainActor.assumeIsolated { RecordingTransport() }
        }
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

    private func pump(_ milliseconds: Int = 60) {
        let end = g_get_monotonic_time() + gint64(milliseconds) * 1000
        while g_get_monotonic_time() < end {
            if g_main_context_iteration(nil, 0) == 0 {
                g_usleep(500)
            }
        }
    }

    /// The tasks of the store run on Swift's main queue, which pump() does not turn.
    private func settle() async throws {
        for _ in 0..<3 {
            pump(15)
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    private func configuration(_ values: [String: Any] = [:]) -> ChatConfiguration {
        ChatConfiguration(dictionary: values, logger: SilentLogger())
    }

    private func present(_ values: [String: Any] = [:], width: Int32 = 500, height: Int32 = 500) throws -> (view: ChatGtkView, composer: ChatGtkComposer) {
        let view = ChatGtkView(configuration: configuration(values), logger: SilentLogger(), contentSource: host)
        let window = gtk_window_new()!
        gtk_window_set_default_size(window.cast(to: GtkWindow.self), width, height)
        gtk_window_set_child(window.cast(to: GtkWindow.self), Widget(view.widget))
        gtk_window_present(window.cast(to: GtkWindow.self))
        windows.append(window)
        pump(250)
        return (view, try XCTUnwrap(view.composer))
    }

    /// As typing does it: the text goes in at the cursor, as an edit of the user's.
    private func type(_ text: String, _ composer: ChatGtkComposer) {
        gtk_text_buffer_insert_interactive_at_cursor(buffer(composer), text, -1, 1)
    }

    private func buffer(_ composer: ChatGtkComposer) -> UnsafeMutablePointer<GtkTextBuffer> {
        gtk_text_view_get_buffer(composer.field.cast(to: GtkTextView.self))
    }

    private func text(_ composer: ChatGtkComposer) -> String {
        var start = GtkTextIter()
        var end = GtkTextIter()
        gtk_text_buffer_get_bounds(buffer(composer), &start, &end)
        let characters = gtk_text_buffer_get_text(buffer(composer), &start, &end, 0)!
        defer { g_free(characters) }
        return String(cString: characters)
    }

    private func isEnabled(_ widget: Widget) -> Bool { gtk_widget_is_sensitive(widget) != 0 }
    private func isShown(_ widget: Widget) -> Bool { gtk_widget_get_visible(widget) != 0 }
    private func hasFocus(_ widget: Widget) -> Bool { gtk_widget_is_focus(widget) != 0 }
    private let plain = GdkModifierType(rawValue: 0)

    private var prompts: [String] {
        RecordingTransport.commands.filter { $0.hasPrefix("prompt") }
    }

    private func ask(_ view: ChatGtkView) {
        view.store.route(.permissionRequest(PermissionRequest(id: "p", toolCallID: nil, title: "Run it?", options: [])))
    }

    // MARK: - Sending

    func testAMessageIsSentWithoutTheSpaceAroundIt() async throws {
        let (view, composer) = try present()
        XCTAssertTrue(isEnabled(composer.field))
        XCTAssertFalse(isEnabled(composer.sendButton), "nothing to send")
        XCTAssertTrue(isShown(composer.placeholder))

        type("  \n ", composer)
        XCTAssertFalse(isEnabled(composer.sendButton))
        XCTAssertFalse(isShown(composer.placeholder))
        composer.returnPressed(plain, event: nil)
        XCTAssertEqual(text(composer), "  \n ", "a text of spaces is not sent, and stays")

        type("Hello ", composer)
        XCTAssertTrue(isEnabled(composer.sendButton))
        composer.returnPressed(plain, event: nil)
        XCTAssertEqual(text(composer), "", "at once, before the next key")
        composer.returnPressed(plain, event: nil)
        XCTAssertTrue(isShown(composer.placeholder))
        try await settle()
        XCTAssertEqual(prompts, ["prompt Hello"])
        XCTAssertEqual(view.transcript.rows.count, 1)
        XCTAssertEqual(gtk_text_buffer_get_can_undo(buffer(composer)), 0, "undo does not bring it back")

        // The button, once the answer is over.
        view.store.route(.messageStart(itemID: "a", role: .agent))
        view.store.route(.messageEnd(itemID: "a", stopReason: "end_turn"))
        pump()
        type("Again", composer)
        click(composer.sendButton)
        try await settle()
        XCTAssertEqual(prompts, ["prompt Hello", "prompt Again"])
        XCTAssertEqual(text(composer), "")
    }

    func testWhichReturnSends() {
        typealias Composer = ChatGtkComposer
        for policy in [ChatConfiguration.SubmitPolicy.return, .shiftReturnNewline] {
            for isAnswering in [false, true] {
                XCTAssertEqual(Composer.returnKey(plain, policy, isAnswering: isAnswering), .send)
                XCTAssertEqual(Composer.returnKey(GDK_CONTROL_MASK, policy, isAnswering: isAnswering), .send)
                XCTAssertEqual(Composer.returnKey(GDK_SHIFT_MASK, policy, isAnswering: isAnswering), .newLine)
            }
        }
        XCTAssertEqual(Composer.returnKey(plain, .modifierReturn, isAnswering: false), .newLine)
        XCTAssertEqual(Composer.returnKey(GDK_SHIFT_MASK, .modifierReturn, isAnswering: false), .newLine)
        XCTAssertEqual(Composer.returnKey(GDK_CONTROL_MASK, .modifierReturn, isAnswering: false), .send)
        XCTAssertEqual(Composer.returnKey(GDK_CONTROL_MASK, .modifierReturn, isAnswering: true), .nothing)
        // Caps Lock and Num Lock are no reason.
        XCTAssertEqual(Composer.returnKey(GDK_LOCK_MASK, .return, isAnswering: false), .send)
    }

    func testANewLineReplacesTheSelection() throws {
        let (_, composer) = try present()
        type("one two", composer)
        var start = GtkTextIter()
        var end = GtkTextIter()
        gtk_text_buffer_get_iter_at_offset(buffer(composer), &start, 3)
        gtk_text_buffer_get_iter_at_offset(buffer(composer), &end, 4)
        gtk_text_buffer_select_range(buffer(composer), &start, &end)
        composer.returnPressed(GDK_SHIFT_MASK, event: nil)
        XCTAssertEqual(text(composer), "one\ntwo")
        XCTAssertEqual(composer.configuration.submitOn, .return)
    }

    func testAReturnInACompositionNeverSends() async throws {
        let (_, composer) = try present()
        type("ka", composer)
        emitPreedit("k", composer)
        XCTAssertTrue(composer.isComposing)
        composer.returnPressed(plain, event: nil)
        XCTAssertEqual(text(composer), "ka")
        emitPreedit("", composer)
        composer.returnPressed(plain, event: nil)
        try await settle()
        XCTAssertEqual(prompts, ["prompt ka"])
    }

    func testSendEndsACompositionAndSendsItsText() async throws {
        let (view, composer) = try present()
        func end() {
            view.store.route(.messageEnd(itemID: "x", stopReason: "end_turn"))
            pump()
        }
        // The input method drops it, and it is the whole message.
        emitPreedit("ni", composer)
        XCTAssertTrue(isEnabled(composer.sendButton))
        click(composer.sendButton)
        emitPreedit("", composer)
        XCTAssertTrue(isEnabled(composer.sendButton))
        XCTAssertEqual(text(composer), "")
        pump(300)
        try await settle()
        XCTAssertEqual(prompts, ["prompt ni"])
        XCTAssertEqual(text(composer), "")
        end()

        // It puts it there a little later, in its own form.
        type("one ", composer)
        emitPreedit("ka", composer)
        click(composer.sendButton)
        pump(30)
        emitPreedit("", composer)
        type("KA", composer)
        pump(300)
        try await settle()
        XCTAssertEqual(prompts, ["prompt ni", "prompt one KA"])
        XCTAssertEqual(text(composer), "")
        end()

        // Return or a second click does not wait, and nothing is sent twice.
        for again in 0..<2 {
            emitPreedit("x\(again)", composer)
            click(composer.sendButton)
            emitPreedit("", composer)
            again == 0 ? click(composer.sendButton) : composer.returnPressed(plain, event: nil)
            XCTAssertEqual(view.store.items.count, 3 + again)
            pump(300)
            XCTAssertEqual(view.store.items.count, 3 + again)
            end()
        }

        // When it cannot go out any more, it stays as a draft.
        emitPreedit("y", composer)
        click(composer.sendButton)
        emitPreedit("", composer)
        ask(view)
        pump(300)
        XCTAssertEqual(text(composer), "y")
        XCTAssertEqual(view.store.items.count, 4)
    }

    func testThePlaceholderMakesRoomForAComposition() throws {
        let (_, composer) = try present(["input": ["placeholder": "Ask"]])
        XCTAssertEqual(String(cString: gtk_label_get_text(OpaquePointer(composer.placeholder))), "Ask")
        emitPreedit("k", composer)
        XCTAssertFalse(isShown(composer.placeholder))
        emitPreedit("", composer)
        XCTAssertTrue(isShown(composer.placeholder))
    }

    // MARK: - During an answer

    func testStopTakesThePlaceOfSend() async throws {
        let (view, composer) = try present()
        type("Hello", composer)
        composer.returnPressed(plain, event: nil)
        pump()
        XCTAssertTrue(isShown(composer.stopButton), "from the message on")
        XCTAssertFalse(isShown(composer.sendButton))
        XCTAssertTrue(isEnabled(composer.field))
        view.store.route(.messageStart(itemID: "a", role: .agent))
        pump()
        click(composer.stopButton)
        try await settle()
        XCTAssertEqual(RecordingTransport.commands.filter { $0 == "cancel" }.count, 1)
        gtk_widget_grab_focus(composer.stopButton)
        view.store.route(.messageEnd(itemID: "a", stopReason: "cancelled"))
        pump()
        XCTAssertFalse(isShown(composer.stopButton))
        XCTAssertTrue(isShown(composer.sendButton))
        XCTAssertTrue(hasFocus(composer.field), "the keyboard does not go with the button")
    }

    func testAClickOnStopAfterTheAnswerDoesNothing() async throws {
        let (view, composer) = try present()
        view.store.route(.messageStart(itemID: "a", role: .agent))
        pump()
        view.store.route(.messageEnd(itemID: "a", stopReason: "end_turn"))
        XCTAssertTrue(isShown(composer.stopButton), "until the next turn")
        click(composer.stopButton)
        try await settle()
        XCTAssertEqual(RecordingTransport.commands, [])
    }

    func testEscapeStopsOnceAndIsTheWindowsOtherwise() async throws {
        let (view, composer) = try present()
        XCTAssertFalse(composer.escapePressed(at: 0))
        view.store.route(.messageStart(itemID: "a", role: .agent))
        pump()
        XCTAssertTrue(composer.escapePressed(at: 1_000_000))
        // The key is held: first after half a second, then often.
        XCTAssertTrue(composer.escapePressed(at: 1_500_000))
        view.store.route(.messageEnd(itemID: "a", stopReason: "cancelled"))
        pump()
        XCTAssertTrue(composer.escapePressed(at: 1_530_000), "still the same press")
        XCTAssertFalse(composer.escapePressed(at: 3_000_000))
        try await settle()
        XCTAssertEqual(RecordingTransport.commands.filter { $0 == "cancel" }.count, 1)
    }

    /// The composer is brought up to date on an idle, and a key that waits in the queue comes before it.
    func testAKeyRightAfterAChangeGoesByTheStore() async throws {
        RecordingTransport.reportsConnection = true
        let (view, composer) = try present()
        view.store.route(.connectionStateChanged(.connected))
        pump()
        type("Hello", composer)
        composer.returnPressed(plain, event: nil)
        XCTAssertTrue(composer.escapePressed(), "Escape stops an answer before its first event")
        try await settle()
        XCTAssertEqual(RecordingTransport.commands.filter { $0 == "cancel" }.count, 1)

        view.store.route(.messageEnd(itemID: "x", stopReason: "cancelled"))
        pump()
        type("A draft", composer)
        view.store.route(.connectionStateChanged(.offline))
        composer.returnPressed(plain, event: nil)
        try await settle()
        XCTAssertEqual(prompts, ["prompt Hello"], "nothing goes out without a connection")
        XCTAssertEqual(text(composer), "A draft")
    }

    func testARowWaitsForAnAnswerThatTakesLong() async throws {
        let (view, composer) = try present(["appearance": ["showRoleLabels": true], "roles": ["agent": ["label": "Agent"]]])
        XCTAssertEqual(view.waitingDelay, 2000)
        view.waitingDelay = 100
        let transcript = view.transcript
        type("Hello", composer)
        composer.returnPressed(plain, event: nil)
        pump(50)
        XCTAssertFalse(transcript.isWaiting, "most answers begin sooner")
        pump(200)
        let row = try XCTUnwrap(transcript.waitingRow)
        XCTAssertNil(gtk_widget_get_next_sibling(row))
        XCTAssertEqual(gtk_widget_get_prev_sibling(row), transcript.rows.last?.widget)
        XCTAssertTrue(transcript.isFollowing)
        view.store.route(.system(text: "The model is loaded"))
        pump()
        XCTAssertNil(gtk_widget_get_next_sibling(row), "it stays the last")
        view.configuration = configuration(["appearance": ["showRoleLabels": true], "roles": ["agent": ["label": "Robot"]]])
        let title = try XCTUnwrap(gtk_widget_get_first_child(transcript.waitingRow))
        XCTAssertEqual(String(cString: gtk_label_get_text(OpaquePointer(title))), "Robot", "with the new look")

        view.store.route(.messageStart(itemID: "a", role: .agent))
        pump()
        XCTAssertFalse(transcript.isWaiting)
        view.store.route(.messageEnd(itemID: "a", stopReason: "end_turn"))
        type("Again", composer)
        composer.returnPressed(plain, event: nil)
        pump(50)
        view.store.route(.error(message: "No", recoverable: true))
        pump(200)
        XCTAssertFalse(transcript.isWaiting, "and not after an answer that failed at once")
    }

    // MARK: - Files

    func testTheAttachButtonAsksTheHost() throws {
        var events: [ChatHostEvent] = []
        var attach = configuration()
        attach.attachEnabled = true
        let (plainView, hidden) = try present()
        XCTAssertFalse(isShown(hidden.attachButton), "a host without an action has none")
        plainView.configuration = attach
        XCTAssertTrue(isShown(hidden.attachButton))

        let view = ChatGtkView(configuration: attach, logger: SilentLogger(), contentSource: host) { events.append($0) }
        gtk_window_set_child(windows[0].cast(to: GtkWindow.self), Widget(view.widget))
        pump(250)
        let composer = try XCTUnwrap(view.composer)
        func count() -> Int { events.filter { if case .attach = $0 { true } else { false } }.count }
        XCTAssertTrue(isEnabled(composer.attachButton))
        click(composer.attachButton)
        XCTAssertEqual(count(), 1)
        ask(view)
        click(composer.attachButton)
        XCTAssertEqual(count(), 1, "not while a permission is asked for")
        pump()
        XCTAssertFalse(isEnabled(composer.attachButton))
    }

    // MARK: - Disabled

    func testItIsDisabledWithoutATransportAndWhenTheDocumentSaysSo() throws {
        host.config = nil
        XCTAssertFalse(isEnabled(try present().composer.field))
        host.config = ["protocol": "composer-test"] as [String: Any]
        let (view, composer) = try present(["input": ["enabled": false]])
        XCTAssertFalse(isEnabled(composer.field))
        view.configuration = configuration(["input": ["placeholder": "Now"]])
        pump()
        XCTAssertTrue(isEnabled(composer.field))
        XCTAssertEqual(String(cString: gtk_label_get_text(OpaquePointer(composer.placeholder))), "Now")
        XCTAssertNil(ChatGtkView(configuration: configuration(["readOnly": true]), logger: SilentLogger()).composer)
    }

    func testAPermissionPausesItAndOnlyStopWorks() async throws {
        let (view, composer) = try present()
        type("A draft", composer)
        gtk_widget_grab_focus(composer.field)
        view.store.route(.messageStart(itemID: "a", role: .agent))
        ask(view)
        pump()
        XCTAssertFalse(isEnabled(composer.field))
        XCTAssertTrue(isEnabled(composer.stopButton))
        XCTAssertFalse(hasFocus(composer.stopButton), "the space of the next word must not press it")
        XCTAssertTrue(view.transcript.hasFocus, "Escape still comes to the chat")
        composer.returnPressed(plain, event: nil)
        XCTAssertTrue(composer.escapePressed())
        try await settle()
        XCTAssertEqual(RecordingTransport.commands.filter { !$0.hasPrefix("typing") }, ["cancel"])

        view.store.route(.permissionResolved(requestID: "p"))
        pump()
        XCTAssertTrue(isEnabled(composer.field))
        XCTAssertTrue(hasFocus(composer.field), "and the keyboard comes back")
        XCTAssertEqual(text(composer), "A draft")
    }

    func testTheKeyboardStaysInTheFieldAfterSendIsPressedWithAKey() throws {
        let (_, composer) = try present()
        type("Hello", composer)
        gtk_widget_grab_focus(composer.sendButton)
        click(composer.sendButton)
        XCTAssertTrue(hasFocus(composer.field), "not nowhere, where Escape does not come to the chat")
        pump()
        XCTAssertTrue(hasFocus(composer.field), "and not on Stop")
    }

    func testTheKeyboardStaysWhereTheUserTookIt() throws {
        let (view, composer) = try present()
        gtk_widget_grab_focus(composer.field)
        view.store.route(.messageStart(itemID: "a", role: .agent))
        ask(view)
        pump()
        gtk_widget_grab_focus(composer.stopButton)
        view.store.route(.permissionResolved(requestID: "p"))
        pump()
        XCTAssertTrue(hasFocus(composer.stopButton))
    }

    func testALineTellsOfTheConnection() throws {
        RecordingTransport.reportsConnection = true
        let (view, composer) = try present()
        func line() -> String? {
            isShown(composer.connectionLine) ? String(cString: gtk_label_get_text(OpaquePointer(composer.connectionLine))) : nil
        }
        XCTAssertEqual(line(), "Connecting...")
        XCTAssertFalse(isEnabled(composer.field))
        view.store.route(.connectionStateChanged(.connected))
        pump()
        XCTAssertNil(line())
        XCTAssertTrue(isEnabled(composer.field))
        type("A draft", composer)
        view.store.route(.connectionStateChanged(.offline))
        pump()
        XCTAssertEqual(line(), "Offline")
        XCTAssertFalse(isEnabled(composer.sendButton))
        XCTAssertEqual(text(composer), "A draft")
    }

    // MARK: - The draft and typing

    func testTheDraftOutlivesAMove() async throws {
        let (view, composer) = try present()
        type("A draft", composer)
        let window = windows[0].cast(to: GtkWindow.self)
        gtk_window_set_child(window, nil)
        try await settle()
        gtk_window_set_child(window, Widget(view.widget))
        try await settle()
        XCTAssertEqual(text(composer), "A draft")
        XCTAssertEqual(view.store.draft, "A draft")
        XCTAssertTrue(isEnabled(composer.sendButton))
        view.store.draft = "Another"
        pump()
        XCTAssertEqual(text(composer), "Another")
    }

    func testTheOtherSideIsToldOfTyping() async throws {
        let (_, composer) = try present()
        type("H", composer)
        type("i", composer)
        try await settle()
        XCTAssertEqual(RecordingTransport.commands, ["typing true"])
        gtk_text_buffer_set_text(buffer(composer), "", -1)
        try await settle()
        XCTAssertEqual(RecordingTransport.commands.last, "typing false")
    }

    // MARK: - Size

    func testTheFieldGrowsToEightLines() throws {
        let (view, composer) = try present()
        func height() -> Int32 { gtk_widget_get_height(gtk_widget_get_parent(composer.field)) }
        let one = height()
        XCTAssertEqual(one, 34, accuracy: 6)
        XCTAssertEqual(gtk_widget_get_height(composer.sendButton), one, accuracy: 6)
        type("1\n2", composer)
        pump(200)
        let line = height() - one
        XCTAssertGreaterThan(line, 12)
        type(String(repeating: "\n3", count: 5), composer)
        pump(200)
        XCTAssertEqual(height(), one + 6 * line, accuracy: 2)
        type(String(repeating: "\n4", count: 20), composer)
        pump(200)
        XCTAssertEqual(height(), one + 7 * line, accuracy: 2)
        gtk_text_buffer_set_text(buffer(composer), "", -1)
        pump(200)
        XCTAssertEqual(height(), one, accuracy: 1)

        // A long line wraps, and the transcript stays at its end.
        for index in 0..<40 {
            view.store.route(.messageStart(itemID: "m\(index)", role: .agent))
            view.store.route(.messageEnd(itemID: "m\(index)", stopReason: "end_turn"))
        }
        type(String(repeating: "word ", count: 60), composer)
        pump(200)
        XCTAssertGreaterThan(height(), one + 2 * line)
        XCTAssertTrue(view.transcript.isFollowing)
        let adjustment = view.transcript.adjustment
        XCTAssertEqual(gtk_adjustment_get_upper(adjustment) - gtk_adjustment_get_page_size(adjustment) - gtk_adjustment_get_value(adjustment), 0, accuracy: 1)
    }

    func testAClickAnywhereInTheFieldIsTheFields() throws {
        let (_, composer) = try present(["input": ["placeholder": "Ask anything"]])
        let overlay = try XCTUnwrap(gtk_widget_get_parent(composer.placeholder))
        let (width, height) = (gtk_widget_get_width(overlay), gtk_widget_get_height(overlay))
        for x in [5, 15, width / 2, width - 5] {
            let hit = gtk_widget_pick(overlay, Double(x), Double(height / 2), GTK_PICK_DEFAULT)
            XCTAssertEqual(hit, composer.field, "at \(x): \(hit.map { String(cString: gtk_widget_get_name($0)) } ?? "nothing")")
        }
    }

    func testAPromptHasThreeLines() throws {
        let one = try present().composer
        let three = try present(["input": ["submitOn": "modifier-return"]]).composer
        func height(_ composer: ChatGtkComposer) -> Int32 { gtk_widget_get_height(gtk_widget_get_parent(composer.field)) }
        let line = (height(three) - height(one)) / 2
        XCTAssertGreaterThan(line, 12)
        three.configuration = configuration()
        pump(200)
        XCTAssertEqual(height(three), height(one), accuracy: 1)
    }

    func testTheFieldFollowsTheFont() throws {
        let (_, composer) = try present()
        type("1\n2\n3\n4\n5\n6\n7\n8\n9\n10", composer)
        pump(200)
        func height() -> Int32 { gtk_widget_get_height(gtk_widget_get_parent(composer.field)) }
        let before = height()

        // The scale of the text, as GNOME's setting changes it.
        let settings = UnsafeMutableRawPointer(gtk_settings_get_default()!).assumingMemoryBound(to: GObject.self)
        var dpi = GValue()
        g_value_init(&dpi, GType(6 << G_TYPE_FUNDAMENTAL_SHIFT))   // G_TYPE_INT
        g_object_get_property(settings, "gtk-xft-dpi", &dpi)
        let normal = g_value_get_int(&dpi)
        defer {
            g_value_set_int(&dpi, normal)
            g_object_set_property(settings, "gtk-xft-dpi", &dpi)
            g_value_unset(&dpi)
        }
        g_value_set_int(&dpi, normal * 3 / 2)
        g_object_set_property(settings, "gtk-xft-dpi", &dpi)
        pump(300)
        XCTAssertGreaterThan(Double(height() - 16), Double(before - 16) * 1.3)
        g_value_set_int(&dpi, normal)
        g_object_set_property(settings, "gtk-xft-dpi", &dpi)
        pump(300)
        XCTAssertEqual(height(), before, accuracy: 1)

        // A font of the program's.
        let provider = gtk_css_provider_new()!
        gtk_css_provider_load_from_string(provider, ".chatview-composer { font-size: 200%; }")
        let display = gdk_display_get_default()!
        gtk_style_context_add_provider_for_display(display, OpaquePointer(provider), 700)
        pump(300)
        XCTAssertGreaterThan(Double(height() - 16), Double(before - 16) * 1.7)
        gtk_style_context_remove_provider_for_display(display, OpaquePointer(provider))
        g_object_unref(UnsafeMutableRawPointer(provider))
        pump(300)
        XCTAssertEqual(height(), before, accuracy: 1)
    }

    // MARK: - Signals

    private func emitPreedit(_ text: String, _ composer: ChatGtkComposer) {
        var values = [GValue(), GValue()]
        g_value_init(&values[0], gtk_text_view_get_type())
        g_value_set_object(&values[0], UnsafeMutableRawPointer(composer.field))
        g_value_init(&values[1], GType(16 << G_TYPE_FUNDAMENTAL_SHIFT))   // G_TYPE_STRING
        g_value_set_string(&values[1], text)
        g_signal_emitv(&values, g_signal_lookup("preedit-changed", gtk_text_view_get_type()), 0, nil)
        g_value_unset(&values[0])
        g_value_unset(&values[1])
    }
}
