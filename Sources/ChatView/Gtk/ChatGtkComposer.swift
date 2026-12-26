// Sources/ChatView/Gtk/ChatGtkComposer.swift
//
// The composer: the field for the user's message with Send, or Stop while an answer is on its way, a button for the
// host's file picker if it has one, and above them a line that says when there is no connection.
//
// The field grows with its text from one line (three with submitOn "modifier-return") to eight and then scrolls. Its
// text is the store's draft, so it outlives the widget.
//
// Return: an input method gets the key first, and one that is composing keeps it, so a Return that ends a composition
// never sends. Shift+Return makes a new line. Control+Return sends, and with "modifier-return" only that does; it is the
// button's key there, so during an answer, when there is no Send, it does nothing.
//
// A click on Send ends a composition and sends its text too.
//
// In a chat between people the text can be for something else than a new message: an answer to one, or another text for one. A
// bar over the field says so. While a message is edited the draft from before is kept, and it comes back at the end.
//
// Escape stops the answer, as it stops loading in GNOME's applications (Control and a period opens the emoji chooser
// in a GtkTextView). Without an answer it ends a reply or an edit, and else it is left to the window, which may close a
// dialog with it.

#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif
import CChatViewGtk

@MainActor
final class ChatGtkComposer {
    /// What it shows of the store.
    struct State: Equatable {
        var draft = ""
        var connection: String?
        /// An answer is on its way.
        var isAnswering = false
        /// There is nobody to send to.
        var isOff = true
        /// The answer waits for a permission: no message goes out, but Stop works.
        var isAsking = false

        /// The field takes no text.
        var isPaused: Bool { isOff || isAsking }

        init() {}

        @MainActor
        init(_ store: ChatStore, _ configuration: ChatConfiguration) {
            draft = store.draft
            connection = store.connectionBannerText
            isAnswering = store.isStreaming || store.awaitingReply
            isOff = !configuration.inputEnabled || !store.isConfigured || !store.isConnectionReady
            isAsking = !store.pendingPermissions.isEmpty
        }
    }

    /// What the text is for, when it is not for a new message.
    enum Task: Equatable {
        case reply(ChatReplyTarget)
        /// The id of the message.
        case edit(String)
    }

    enum ReturnKey {
        case send
        case newLine
        case nothing
    }

    typealias Widget = UnsafeMutablePointer<GtkWidget>

    let widget: Widget
    let field: Widget
    let sendButton: Widget
    let stopButton: Widget
    let attachButton: Widget
    let connectionLine: Widget
    let bar = ChatGtkComposerBar()
    let placeholder: Widget
    private let scrolled: Widget
    /// As high as a line, and never seen. It tells when the font changes, for which a widget has no signal.
    private let ruler: Widget
    private let store: ChatStore
    private let buffer: UnsafeMutablePointer<GtkTextBuffer>

    var configuration: ChatConfiguration {
        didSet {
            applyConfiguration()
        }
    }

    /// Takes the keyboard while the field is disabled, so that Escape still comes to the chat.
    var parkFocus: @MainActor () -> Void = {}
    /// Whether the keyboard is still where `parkFocus` put it, or nowhere.
    var isFocusParked: @MainActor () -> Bool = { false }

    /// What was last shown. It is brought up to date on an idle, and a key can come before that.
    private var state = State()
    /// The store as it is now, for what a key or a click does.
    private var live: State { State(store, configuration) }
    /// The text an input method is composing. It is not in the buffer yet.
    private var preedit = ""
    var isComposing: Bool { !preedit.isEmpty }
    /// The composed text when Send was clicked, until the input method has put it in the buffer or the time is up.
    private var composedToSend: String?
    private var sendTimer: guint = 0
    private var isApplying = false
    /// The keyboard was in the composer when it was disabled, and comes back.
    private var expectsFocus = false
    private var lastEscape: gint64?
    private(set) var task: Task?
    /// What the user was writing when the edit began.
    private var draftBefore: String?

    /// The field's inner margins, an entry's in libadwaita.
    private static let inset = (horizontal: Int32(9), vertical: Int32(8))
    private static let mostLines: Int32 = 8
    /// How long a click on Send waits for the input method, in milliseconds. It is another process on Wayland.
    private static let commitTime: guint = 150

    init(store: ChatStore, configuration: ChatConfiguration) {
        self.store = store
        self.configuration = configuration

        field = gtk_text_view_new()!
        let text = field.cast(to: GtkTextView.self)
        buffer = gtk_text_view_get_buffer(text)!
        gtk_text_view_set_wrap_mode(text, GTK_WRAP_WORD_CHAR)
        gtk_text_view_set_accepts_tab(text, 0)   // Tab goes on to the button
        gtk_text_view_set_left_margin(text, Self.inset.horizontal)
        gtk_text_view_set_right_margin(text, Self.inset.horizontal)
        gtk_text_view_set_top_margin(text, Self.inset.vertical)
        gtk_text_view_set_bottom_margin(text, Self.inset.vertical)

        scrolled = gtk_scrolled_window_new()!
        // No scroll bar: one that may show makes the field at least as high as itself, more than a line.
        gtk_scrolled_window_set_policy(OpaquePointer(scrolled), GTK_POLICY_NEVER, GTK_POLICY_EXTERNAL)
        gtk_scrolled_window_set_propagate_natural_height(OpaquePointer(scrolled), 1)
        gtk_scrolled_window_set_child(OpaquePointer(scrolled), field)
        gtk_widget_add_css_class(scrolled, ChatGtkStyle.field)

        placeholder = gtk_label_new(nil)!
        // The field has it for a screen reader.
        placeholder.setRole(GTK_ACCESSIBLE_ROLE_PRESENTATION)
        gtk_label_set_ellipsize(OpaquePointer(placeholder), PANGO_ELLIPSIZE_END)
        gtk_label_set_xalign(OpaquePointer(placeholder), 0)
        gtk_widget_set_valign(placeholder, GTK_ALIGN_START)
        gtk_widget_set_margin_start(placeholder, Self.inset.horizontal)
        gtk_widget_set_margin_end(placeholder, Self.inset.horizontal)
        gtk_widget_set_margin_top(placeholder, Self.inset.vertical)
        gtk_widget_set_can_target(placeholder, 0)
        gtk_widget_add_css_class(placeholder, ChatGtkStyle.secondary)

        let overlay = gtk_overlay_new()!
        gtk_widget_set_hexpand(overlay, 1)
        gtk_overlay_set_child(OpaquePointer(overlay), scrolled)
        gtk_overlay_add_overlay(OpaquePointer(overlay), placeholder)

        ruler = gtk_viewport_new(nil, nil)!
        let letter = gtk_label_new("X")!
        letter.setRole(GTK_ACCESSIBLE_ROLE_PRESENTATION)
        gtk_viewport_set_child(OpaquePointer(ruler), letter)
        gtk_widget_set_halign(ruler, GTK_ALIGN_START)
        gtk_widget_set_valign(ruler, GTK_ALIGN_START)
        gtk_widget_set_can_target(ruler, 0)
        gtk_widget_set_opacity(ruler, 0)
        gtk_overlay_add_overlay(OpaquePointer(overlay), ruler)

        sendButton = Self.button("go-up-symbolic", "Send")
        gtk_widget_add_css_class(sendButton, "suggested-action")
        stopButton = Self.button("media-playback-stop-symbolic", "Stop")
        gtk_widget_set_visible(stopButton, 0)

        attachButton = Self.button("mail-attachment-symbolic", "Attach")
        gtk_widget_add_css_class(attachButton, "flat")

        let entry = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 6)!
        gtk_box_append(entry.cast(to: GtkBox.self), attachButton)
        gtk_box_append(entry.cast(to: GtkBox.self), overlay)
        gtk_box_append(entry.cast(to: GtkBox.self), stopButton)
        gtk_box_append(entry.cast(to: GtkBox.self), sendButton)

        connectionLine = gtk_label_new(nil)!
        gtk_label_set_wrap(OpaquePointer(connectionLine), 1)
        gtk_widget_add_css_class(connectionLine, ChatGtkStyle.caption)
        gtk_widget_add_css_class(connectionLine, ChatGtkStyle.secondary)
        gtk_widget_set_visible(connectionLine, 0)

        widget = gtk_box_new(GTK_ORIENTATION_VERTICAL, 6)!
        gtk_widget_add_css_class(widget, ChatGtkStyle.composer)
        gtk_box_append(widget.cast(to: GtkBox.self), connectionLine)
        gtk_box_append(widget.cast(to: GtkBox.self), bar.widget)
        gtk_box_append(widget.cast(to: GtkBox.self), entry)
        bar.onCancel = { [weak self] in self?.endTask() }

        connect()
        applyConfiguration()
        gtk_widget_set_sensitive(field, 0)
        gtk_widget_set_sensitive(attachButton, 0)
        updateSend()
    }

    private static func button(_ icon: String, _ title: String) -> Widget {
        let button = gtk_button_new_from_icon_name(icon)!
        gtk_widget_add_css_class(button, "circular")
        gtk_widget_set_valign(button, GTK_ALIGN_END)
        // A click leaves the keyboard in the field.
        gtk_widget_set_focus_on_click(button, 0)
        gtk_widget_set_tooltip_text(button, title)
        button.setAccessibleLabel(title)
        return button
    }

    private func connect() {
        ChatGtkSignals.on(UnsafeMutableRawPointer(buffer), "changed") { [weak self] in
            self?.textChanged()
        }
        ChatGtkSignals.onText(UnsafeMutableRawPointer(field), "preedit-changed") { [weak self] preedit in
            self?.preedit = preedit
            self?.updatePlaceholder()
            self?.updateSend()
        }
        ChatGtkSignals.on(UnsafeMutableRawPointer(field), "map") { [weak self] in
            self?.updateHeight()
        }
        ChatGtkSignals.on(UnsafeMutableRawPointer(gtk_scrollable_get_vadjustment(OpaquePointer(ruler))!), "changed") { [weak self] in
            // It comes in the middle of a layout.
            ChatGtkSignals.whenIdle(priority: G_PRIORITY_HIGH_IDLE) {
                self?.updateHeight()
            }
        }
        ChatGtkSignals.on(UnsafeMutableRawPointer(sendButton), "clicked") { [weak self] in
            self?.sendClicked()
        }
        ChatGtkSignals.on(UnsafeMutableRawPointer(stopButton), "clicked") { [weak self] in
            guard let self, live.isAnswering, !live.isOff else {
                return
            }
            store.stop()
        }
        ChatGtkSignals.on(UnsafeMutableRawPointer(attachButton), "clicked") { [weak self] in
            guard let self, !live.isOff, !live.isAsking else {
                return
            }
            store.triggerAttach()
        }
        let keys = gtk_event_controller_key_new()!
        // Ahead of the text view, which makes a new line of any Return.
        gtk_event_controller_set_propagation_phase(keys, GTK_PHASE_CAPTURE)
        let controller = UnsafeMutableRawPointer(keys)
        ChatGtkSignals.onKey(controller) { [weak self] key, modifiers in
            guard let self, Self.isReturn(key) else {
                return false
            }
            returnPressed(modifiers, event: gtk_event_controller_get_current_event(OpaquePointer(controller)))
            return true
        }
        gtk_widget_add_controller(field, keys)
        let focus = gtk_event_controller_focus_new()!
        ChatGtkSignals.on(UnsafeMutableRawPointer(focus), "leave") { [weak self] in
            self?.store.stopTypingSignal()
        }
        gtk_widget_add_controller(field, focus)
    }

    // MARK: - Keys

    private static func isReturn(_ key: guint) -> Bool {
        [GDK_KEY_Return, GDK_KEY_KP_Enter, GDK_KEY_ISO_Enter].contains(Int32(bitPattern: key))
    }

    static func returnKey(_ modifiers: GdkModifierType, _ policy: ChatConfiguration.SubmitPolicy, isAnswering: Bool) -> ReturnKey {
        func has(_ one: GdkModifierType) -> Bool { modifiers.rawValue & one.rawValue != 0 }
        if has(GDK_SHIFT_MASK) || has(GDK_ALT_MASK) {
            return .newLine
        }
        guard policy == .modifierReturn else {
            return .send
        }
        guard has(GDK_CONTROL_MASK) else {
            return .newLine
        }
        return isAnswering ? .nothing : .send
    }

    func returnPressed(_ modifiers: GdkModifierType, event: OpaquePointer?) {
        let wasComposing = isComposing
        if let event, gtk_text_view_im_context_filter_keypress(field.cast(to: GtkTextView.self), event) != 0 {
            return
        }
        // Not taken, but the text is not whole yet.
        guard !wasComposing else {
            return
        }
        switch Self.returnKey(modifiers, configuration.submitOn, isAnswering: live.isAnswering) {
        case .send:
            submit()
        case .newLine:
            gtk_text_buffer_begin_user_action(buffer)
            gtk_text_buffer_delete_selection(buffer, 1, 1)
            gtk_text_buffer_insert_interactive_at_cursor(buffer, "\n", 1, 1)
            gtk_text_buffer_end_user_action(buffer)
            gtk_text_view_scroll_mark_onscreen(field.cast(to: GtkTextView.self), gtk_text_buffer_get_insert(buffer))
        case .nothing:
            break
        }
    }

    /// Escape, wherever in the chat the keyboard is. Says whether it was for the chat.
    func escapePressed(at time: gint64 = g_get_monotonic_time()) -> Bool {
        // A held key comes again and again, also after the answer has stopped, and must not close the window then.
        let isHeld = lastEscape.map { time - $0 < 600_000 } ?? false
        let now = live
        let stops = now.isAnswering && !now.isOff
        guard isHeld || stops || task != nil else {
            return false
        }
        lastEscape = time
        if !isHeld {
            if stops {
                store.stop()
            } else {
                endTask()
            }
        }
        return true
    }

    // MARK: - Text

    private var text: String {
        var start = GtkTextIter()
        var end = GtkTextIter()
        gtk_text_buffer_get_bounds(buffer, &start, &end)
        guard let characters = gtk_text_buffer_get_text(buffer, &start, &end, 0) else {
            return ""
        }
        defer { g_free(characters) }
        return String(cString: characters)
    }

    private func textChanged() {
        updatePlaceholder()
        guard !isApplying else {
            return
        }
        let text = text
        store.draft = text
        state.draft = text
        if text.isEmpty {
            store.stopTypingSignal()
        } else {
            store.notifyComposerActivity()
        }
        updateSend()
        if composedToSend != nil {
            // The input method has put its text there. Not inside its own call.
            ChatGtkSignals.whenIdle(priority: G_PRIORITY_HIGH_IDLE) { [weak self] in
                guard let self, composedToSend != nil else {
                    return
                }
                composedToSend = ""
                submit()
            }
        }
    }

    /// An input method that is reset puts its text in the buffer at once, or a little later, or drops it. It is sent in
    /// each case, and once.
    private func sendClicked() {
        guard isComposing, composedToSend == nil else {
            submit()
            return
        }
        let (composed, before) = (preedit, text)
        gtk_text_view_reset_im_context(field.cast(to: GtkTextView.self))
        guard text == before else {
            submit()
            return
        }
        composedToSend = composed
        sendTimer = ChatGtkSignals.after(milliseconds: Self.commitTime) { [weak self] in
            self?.sendTimer = 0
            self?.submit()
        }
        updateSend()
    }

    /// Puts the text of a composition that Send has ended in the buffer, if the input method has not.
    private func takeComposed() {
        if sendTimer != 0 {
            g_source_remove(sendTimer)
            sendTimer = 0
        }
        guard let composed = composedToSend else {
            return
        }
        composedToSend = nil
        if !composed.isEmpty {
            gtk_text_buffer_insert_interactive_at_cursor(buffer, composed, -1, 1)
        }
    }

    private func submit() {
        takeComposed()
        let now = live
        guard !now.isOff, !now.isAsking else {
            return
        }
        guard !text.trimmingWhitespaceAndNewlines().isEmpty else {
            return
        }
        switch task {
        case .edit(let id):
            let new = text
            endTask()
            store.stopTypingSignal()
            // The same text again would only be marked as edited.
            if new.trimmingWhitespaceAndNewlines() != textNow(of: id)?.trimmingWhitespaceAndNewlines() {
                store.editMessage(itemID: id, newText: new)
            }
        case .reply(let target):
            setTask(nil)
            store.submitDraft(replyTo: target.id)
        case nil:
            store.submitDraft()
        }
        // At once, before the next key.
        setText(store.draft)
        updateSend()
    }

    // MARK: - Replying and editing

    /// The next message answers this one.
    func reply(to target: ChatReplyTarget) {
        endTask()
        setTask(.reply(target))
        takeFocus()
    }

    /// The field gets the text of a message, and Send changes the message.
    func edit(_ message: ChatMessage) {
        endTask()
        draftBefore = store.draft
        setTask(.edit(message.id))
        store.draft = message.text
        setText(message.text)
        updateSend()
        takeFocus()
    }

    private func textNow(of id: String) -> String? {
        let id = store.currentID(id)
        guard case .message(let message) = store.items.last(where: { $0.id == id }) else {
            return nil
        }
        return message.text
    }

    /// The user goes on with the text from before an edit. That of a reply stays, now as one of a new message.
    func endTask() {
        setTask(nil)
        if let draftBefore {
            self.draftBefore = nil
            store.draft = draftBefore
            setText(draftBefore)
            updateSend()
        }
    }

    private func setTask(_ new: Task?) {
        if new == nil, gtk_widget_is_focus(bar.cancel) != 0 {
            gtk_widget_grab_focus(field)
        }
        task = new
        bar.show(new)
        if new != nil, gtk_widget_get_mapped(widget) != 0 {
            gtk_accessible_announce(OpaquePointer(bar.title), String(cString: gtk_label_get_text(OpaquePointer(bar.title))),
                                    GTK_ACCESSIBLE_ANNOUNCEMENT_PRIORITY_MEDIUM)
        }
    }

    private func takeFocus() {
        guard !live.isPaused else {
            return
        }
        gtk_widget_grab_focus(field)
        gtk_text_view_scroll_mark_onscreen(field.cast(to: GtkTextView.self), gtk_text_buffer_get_insert(buffer))
    }

    /// Puts a text of the view's in the field, in place of the user's.
    func replaceText(_ text: String) {
        guard !live.isPaused else {
            return
        }
        store.draft = text
        setText(text)
        updateSend()
        gtk_widget_grab_focus(field)
    }

    private func setText(_ text: String) {
        state.draft = text
        guard self.text != text else {
            return
        }
        isApplying = true
        gtk_text_view_reset_im_context(field.cast(to: GtkTextView.self))
        // Undo does not bring back a message that was sent.
        gtk_text_buffer_begin_irreversible_action(buffer)
        gtk_text_buffer_set_text(buffer, text, -1)
        gtk_text_buffer_end_irreversible_action(buffer)
        isApplying = false
    }

    /// The keyboard goes from the permission card to where `parkFocus` puts it, and comes back to the field after.
    func willParkFocus() {
        expectsFocus = true
    }

    // MARK: - Showing

    func show(_ new: State) {
        let old = state
        setText(new.draft)
        state = new
        if new.connection != old.connection {
            gtk_label_set_text(OpaquePointer(connectionLine), new.connection ?? "")
            gtk_widget_set_visible(connectionLine, new.connection == nil ? 0 : 1)
            if let line = new.connection, gtk_widget_get_mapped(widget) != 0 {
                gtk_accessible_announce(OpaquePointer(connectionLine), line, GTK_ACCESSIBLE_ANNOUNCEMENT_PRIORITY_MEDIUM)
            }
        }

        let isPaused = new.isPaused
        let hadFocus = [field, sendButton, stopButton, attachButton, bar.cancel].contains { gtk_widget_is_focus($0) != 0 }
        if isPaused, hadFocus, gtk_widget_is_focus(stopButton) == 0 || new.isOff || !new.isAnswering {
            // Before GTK takes it from a widget that gets disabled and gives it to the next one.
            expectsFocus = true
            parkFocus()
        }
        gtk_widget_set_sensitive(field, isPaused ? 0 : 1)
        gtk_widget_set_sensitive(attachButton, isPaused ? 0 : 1)
        if !isPaused {
            let isGone = gtk_widget_is_focus(new.isAnswering ? sendButton : stopButton) != 0
            if isGone || (expectsFocus && isFocusParked()) {
                gtk_widget_grab_focus(field)
            }
            expectsFocus = false
        }
        gtk_widget_set_visible(stopButton, new.isAnswering ? 1 : 0)
        gtk_widget_set_sensitive(stopButton, new.isOff ? 0 : 1)
        gtk_widget_set_visible(sendButton, new.isAnswering ? 0 : 1)
        updateSend()
    }

    private func updateSend() {
        let isEmpty = (state.draft + preedit + (composedToSend ?? "")).trimmingWhitespaceAndNewlines().isEmpty
        if isEmpty, gtk_widget_is_focus(sendButton) != 0 {
            // Before the button is disabled: GTK takes the keyboard from it and gives it to nobody.
            gtk_widget_grab_focus(field)
        }
        gtk_widget_set_sensitive(sendButton, state.isOff || state.isAsking || isEmpty ? 0 : 1)
    }

    private func updatePlaceholder() {
        gtk_widget_set_visible(placeholder, gtk_text_buffer_get_char_count(buffer) == 0 && !isComposing ? 1 : 0)
    }

    private func applyConfiguration() {
        gtk_label_set_text(OpaquePointer(placeholder), configuration.placeholder)
        let name = configuration.placeholder.trimmingWhitespaceAndNewlines()
        field.setAccessibleLabel(name.isEmpty ? "Message" : name)
        gtk_widget_set_visible(attachButton, configuration.attachEnabled ? 1 : 0)
        updateHeight()
    }

    private func updateHeight() {
        let layout = gtk_widget_create_pango_layout(field, "X")!
        defer { g_object_unref(UnsafeMutableRawPointer(layout)) }
        var line: Int32 = 0
        pango_layout_get_pixel_size(layout, nil, &line)
        let least: Int32 = configuration.submitOn == .modifierReturn ? 3 : 1
        let window = OpaquePointer(scrolled)
        // The most first: GTK refuses a least above it.
        gtk_scrolled_window_set_min_content_height(window, -1)
        gtk_scrolled_window_set_max_content_height(window, Self.mostLines * line + 2 * Self.inset.vertical)
        gtk_scrolled_window_set_min_content_height(window, least * line + 2 * Self.inset.vertical)
    }
}
