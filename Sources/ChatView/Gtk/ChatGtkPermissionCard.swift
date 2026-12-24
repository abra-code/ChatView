// Sources/ChatView/Gtk/ChatGtkPermissionCard.swift
//
// The question of an agent that waits for a permission, between the transcript and the composer: the oldest request,
// with a button for each option the agent offers.
//
// The card is made not to be answered by accident, or without knowing what it is about:
//   - It says so when what would be allowed is not all to be seen: cut, folded, scrolled away, or not there at all.
//   - The options do nothing in the first moment, nor when the call has just changed, nor while another window has the
//     focus and just after. A double click would allow the next request too, and one meant for something else would land
//     on a card that has just come in under the pointer.
//   - The keyboard never comes to an option by itself: the card of the next request is another one.

#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif
import CChatViewGtk

@MainActor
final class ChatGtkPermissionCard {
    typealias Widget = UnsafeMutablePointer<GtkWidget>

    /// What the user is asked about. Output that streams is no part of it.
    struct Asked: Equatable {
        let request: PermissionRequest
        let title, contentText, rawInput: String?
        let kind: ToolCallModel.Kind?
        let diff: ToolCallDiff?

        init(_ request: PermissionRequest, _ call: ToolCallModel?) {
            self.request = request
            title = call?.title
            contentText = call.map(ToolDetailText.body)
            rawInput = call?.rawInput
            kind = call?.kind
            diff = call?.diff
        }
    }

    let widget: Widget
    private(set) var asked: Asked
    private(set) var options: [Widget] = []
    let noticeLabel: Widget
    let showButton: Widget
    let question: ChatGtkBoundedHeight
    let choices: ChatGtkBoundedHeight

    /// Told when a part of the card is cut or no longer is.
    var onChange: @MainActor () -> Void = {}
    var onShow: @MainActor () -> Void = {}
    /// Gets the id of the option, none for "Dismiss", and what was asked when it was on screen.
    var onAnswer: @MainActor (String?, Asked) -> Void = { _, _ in }
    /// Takes the keyboard from the card.
    var parkFocus: @MainActor () -> Void = {}

    /// How long the options do nothing, in milliseconds.
    static let settling: guint = 600
    private(set) var isSettled = false
    private var timer: guint = 0
    /// The limit has been set once the card was laid out.
    private var hasLimit = false

    private let title: Widget

    init(_ asked: Asked) {
        self.asked = asked
        widget = gtk_box_new(GTK_ORIENTATION_VERTICAL, 8)!
        widget.setRole(GTK_ACCESSIBLE_ROLE_GROUP)
        widget.setAccessibleLabel("Permission")
        gtk_widget_add_css_class(widget, ChatGtkStyle.permission)

        let line = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 6)!
        let icon = gtk_image_new_from_icon_name(Self.iconName)!
        icon.setRole(GTK_ACCESSIBLE_ROLE_PRESENTATION)
        gtk_widget_set_valign(icon, GTK_ALIGN_START)
        gtk_box_append(line.cast(to: GtkBox.self), icon)
        title = Self.label(classes: [ChatGtkStyle.toolTitle])
        gtk_widget_set_hexpand(title, 1)
        gtk_box_append(line.cast(to: GtkBox.self), title)
        question = ChatGtkBoundedHeight(line, name: "Question")

        let notice = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 8)!
        noticeLabel = Self.label(classes: [ChatGtkStyle.caption, ChatGtkStyle.secondary])
        // In one line where there is room.
        gtk_label_set_natural_wrap_mode(OpaquePointer(noticeLabel), GTK_NATURAL_WRAP_NONE)
        gtk_box_append(notice.cast(to: GtkBox.self), noticeLabel)
        showButton = gtk_button_new_with_label("Show")!
        gtk_widget_add_css_class(showButton, ChatGtkStyle.caption)
        gtk_widget_set_valign(showButton, GTK_ALIGN_CENTER)
        gtk_widget_set_focus_on_click(showButton, 0)
        gtk_box_append(notice.cast(to: GtkBox.self), showButton)
        gtk_widget_set_visible(noticeLabel, 0)
        gtk_widget_set_visible(showButton, 0)

        flow = gtk_flow_box_new()!
        flow.setRole(GTK_ACCESSIBLE_ROLE_GROUP)
        gtk_flow_box_set_selection_mode(OpaquePointer(flow), GTK_SELECTION_NONE)
        gtk_flow_box_set_column_spacing(OpaquePointer(flow), 8)
        gtk_flow_box_set_row_spacing(OpaquePointer(flow), 8)
        gtk_widget_set_halign(flow, GTK_ALIGN_START)
        gtk_widget_set_valign(flow, GTK_ALIGN_START)
        choices = ChatGtkBoundedHeight(flow, name: "Options")

        for part in [question.widget, notice, choices.widget] {
            gtk_box_append(widget.cast(to: GtkBox.self), part)
        }
        for part in [question, choices] {
            part.onChange = { [weak self] in self?.onChange() }
        }
        ChatGtkSignals.on(UnsafeMutableRawPointer(showButton), "clicked") { [weak self] in
            self?.onShow()
        }
        ChatGtkSignals.on(UnsafeMutableRawPointer(widget), "map") { [weak self] in
            guard let self else {
                return
            }
            gtk_accessible_announce(OpaquePointer(widget), ChatVisibleText.visible(self.asked.request.title),
                                    GTK_ACCESSIBLE_ANNOUNCEMENT_PRIORITY_HIGH)
            settle()
        }
        ChatGtkSignals.on(UnsafeMutableRawPointer(widget), "unmap") { [weak self] in
            self?.settle()
        }
        // All widgets of a window without the focus are in the backdrop state.
        ChatGtkSignals.onFlags(UnsafeMutableRawPointer(widget), "state-flags-changed") { [weak self] old in
            if let self, (old.rawValue ^ gtk_widget_get_state_flags(widget).rawValue) & GTK_STATE_FLAG_BACKDROP.rawValue != 0 {
                settle()
            }
        }
        fill()
    }

    isolated deinit {
        stopTimer()
    }

    static let iconName = "changes-prevent-symbolic"   // a lock
    private let flow: Widget

    private static func label(classes: [String]) -> Widget {
        let label = gtk_label_new(nil)!
        gtk_label_set_xalign(OpaquePointer(label), 0)
        gtk_label_set_wrap(OpaquePointer(label), 1)
        gtk_label_set_wrap_mode(OpaquePointer(label), PANGO_WRAP_WORD_CHAR)
        for name in classes {
            gtk_widget_add_css_class(label, name)
        }
        return label
    }

    // MARK: - What it shows

    /// Takes what is asked now, for the same request. A change starts the wait anew.
    func update(_ new: Asked) {
        guard new != asked else {
            return
        }
        let hasOtherRequest = new.request != asked.request
        asked = new
        settle()
        if hasOtherRequest {
            fill()
        }
    }

    private func fill() {
        gtk_label_set_text(OpaquePointer(title), ChatVisibleText.visible(asked.request.title))
        let request = asked.request
        var choices = zip(request.options, ChatPermissionText.labels(of: request.options)).map { option, name in
            Choice(id: option.id, name: name, effect: option.kind.effect, allows: option.kind.allows)
        }
        if choices.isEmpty {
            // The agent waits all the same.
            choices = [Choice(id: nil, name: "Dismiss", effect: "Gives no answer", allows: false)]
        }
        keepFocus()
        gtk_flow_box_remove_all(OpaquePointer(flow))
        gtk_flow_box_set_max_children_per_line(OpaquePointer(flow), guint(choices.count))
        options = choices.map { choice in
            let label = Self.label(classes: [])
            gtk_label_set_text(OpaquePointer(label), choice.name)
            let button = gtk_button_new()!
            gtk_button_set_child(button.cast(to: GtkButton.self), label)
            if choice.allows {
                gtk_widget_add_css_class(button, "suggested-action")
            }
            gtk_widget_set_valign(button, GTK_ALIGN_START)
            gtk_widget_set_focus_on_click(button, 0)
            gtk_widget_set_tooltip_text(button, choice.effect)
            button.setAccessibleDescription(choice.effect)
            ChatGtkSignals.on(UnsafeMutableRawPointer(button), "clicked") { [weak self] in
                if let self, isSettled {
                    onAnswer(choice.id, asked)
                }
            }
            gtk_flow_box_append(OpaquePointer(flow), button)
            // The box has a widget around each, which the keyboard would stop at too.
            gtk_widget_set_focusable(gtk_widget_get_parent(button), 0)
            return button
        }
    }

    private struct Choice {
        let id: String?
        let name, effect: String
        let allows: Bool
    }

    /// Gives the keyboard away, before the card or a part of it goes.
    func keepFocus() {
        if gtk_widget_get_focus_child(widget) != nil {
            parkFocus()
        }
    }

    /// `limit` is the height the question and the options may take, each.
    func show(_ call: ChatPermissionText.Call?, limit: Int32) {
        // The notice can make a window at its least height higher, and with it the limit. That must not take the notice away.
        // Until the card has been laid out it is taken as it is, as each request has a card of its own, and the view may
        // have had no height yet.
        if !hasLimit || limit < question.limit || limit >= question.limit + 40 {
            question.limit = limit
            choices.limit = limit
        }
        hasLimit = gtk_widget_get_height(widget) > 0
        question.refresh()
        choices.refresh()
        let notice = ChatPermissionText.notice(isQuestionCut: question.isCut, areOptionsCut: choices.isCut, call: call)
        gtk_label_set_text(OpaquePointer(noticeLabel), notice)
        gtk_widget_set_visible(noticeLabel, notice.isEmpty ? 0 : 1)
        if call?.canBeShown != true, gtk_widget_is_focus(showButton) != 0 {
            keepFocus()
        }
        gtk_widget_set_visible(showButton, call?.canBeShown == true ? 1 : 0)
    }

    // MARK: - The wait

    /// Begins the wait, or only ends it where nobody can see the card or another window has the focus.
    private func settle() {
        stopTimer()
        isSettled = false
        guard gtk_widget_get_mapped(widget) != 0,
              gtk_widget_get_state_flags(widget).rawValue & GTK_STATE_FLAG_BACKDROP.rawValue == 0 else {
            return
        }
        // The first step comes after the frame that shows the card: drawing is ahead of it, and a busy program draws
        // later.
        timer = ChatGtkSignals.after(milliseconds: 20, priority: G_PRIORITY_DEFAULT_IDLE) { [weak self] in
            self?.waitOn()
        }
    }

    private func waitOn() {
        timer = ChatGtkSignals.after(milliseconds: Self.settling) { [weak self] in
            guard let self else {
                return
            }
            timer = 0
            // An option that was pressed during the wait does nothing when it is let go of either.
            if options.contains(where: { gtk_widget_get_state_flags($0).rawValue & GTK_STATE_FLAG_ACTIVE.rawValue != 0 }) {
                waitOn()
            } else {
                isSettled = true
            }
        }
    }

    private func stopTimer() {
        if timer != 0 {
            g_source_remove(timer)
            timer = 0
        }
    }
}

/// As high as its content and no higher than `limit`: then the content scrolls. It is never lower either, so whether it is
/// cut does not follow from the room it gets. In a window at its least height the two would change each other for ever.
@MainActor
final class ChatGtkBoundedHeight {
    let widget: UnsafeMutablePointer<GtkWidget>
    private(set) var isCut = false
    var onChange: @MainActor () -> Void = {}
    private let content: UnsafeMutablePointer<GtkWidget>
    private var refreshPending = false
    private var room: Int32 = 0

    var limit: Int32 = 60 {
        didSet {
            if limit != oldValue {
                refresh()
            }
        }
    }

    init(_ content: UnsafeMutablePointer<GtkWidget>, name: String) {
        self.content = content
        widget = gtk_scrolled_window_new()!
        // A scroll bar that may show would make it at least as high as itself.
        gtk_scrolled_window_set_policy(OpaquePointer(widget), GTK_POLICY_NEVER, GTK_POLICY_EXTERNAL)
        gtk_scrolled_window_set_child(OpaquePointer(widget), content)
        widget.setAccessibleLabel(name)
        for adjustment in [gtk_scrolled_window_get_hadjustment(OpaquePointer(widget)), gtk_scrolled_window_get_vadjustment(OpaquePointer(widget))] {
            ChatGtkSignals.on(UnsafeMutableRawPointer(adjustment!), "changed") { [weak self] in
                self?.refresh()
            }
        }
    }

    /// Takes the height of the content anew. The bounds change in the middle of a layout, which cannot begin another.
    func refresh() {
        guard !refreshPending else {
            return
        }
        refreshPending = true
        ChatGtkSignals.whenIdle(priority: G_PRIORITY_HIGH_IDLE) { [weak self] in
            self?.refreshPending = false
            self?.measure()
        }
    }

    private func measure() {
        let width = gtk_widget_get_width(content)
        guard width > 0 else {
            return
        }
        var height: Int32 = 0
        gtk_widget_measure(content, GTK_ORIENTATION_VERTICAL, width, nil, &height, nil, nil)
        let newRoom = min(height, limit)
        if newRoom != room {
            room = newRoom
            gtk_widget_set_size_request(widget, -1, room)
        }
        if (height > limit) != isCut {
            isCut.toggle()
            gtk_scrolled_window_set_policy(OpaquePointer(widget), GTK_POLICY_NEVER, isCut ? GTK_POLICY_AUTOMATIC : GTK_POLICY_EXTERNAL)
            // The keyboard can scroll it then.
            gtk_widget_set_focusable(widget, isCut ? 1 : 0)
            onChange()
        }
    }
}
