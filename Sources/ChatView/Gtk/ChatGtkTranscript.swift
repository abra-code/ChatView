// Sources/ChatView/Gtk/ChatGtkTranscript.swift
//
// The scrolling transcript: one row for each item, and the rule for following its end.
//
// Every row is built. A GtkListView makes only those near the visible part, but it guesses the height of the others,
// and with rows of very different heights its scroll bar and its end are far off. 2,000 rows are on screen in about a
// second.
//
// Following: a change of the content or of the window changes the adjustment's bounds ("changed"), and a scroll
// changes its value ("value-changed"). While the end is followed, a change of the bounds moves to the new end inside
// the same layout. The viewport has placed the rows by then and forgets that it has to do so again, so the rows are
// placed once more after the layout and before the drawing: no frame shows the old place. A scroll up of any size ends
// the following, and one down that comes near the end starts it again. A part that the reader unfolds while the end is
// followed stays in view from its beginning, even when the end is then out of view and no longer followed. That counts for
// the unfolding only, and not for what grows after it.
//
// When something comes or goes above what a reader sees who does not follow the end, such as earlier messages, the rows in
// view stay where they are.

#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif
import CChatViewGtk

@MainActor
final class ChatGtkTranscript {
    /// The scrolled rows, with the "Jump to latest" button over them (a GtkOverlay).
    let widget: UnsafeMutablePointer<GtkWidget>

    /// How the rows look. A new look makes every row anew, and one of the other alignment leaves none until the next
    /// entries.
    var look: ChatGtkRowLook {
        didSet {
            guard look != oldValue else {
                return
            }
            // Entries of the other alignment would only be replaced by the next ones.
            let entries = look.isDual == oldValue.isDual ? rows.map(\.entry) : []
            show(entries: [])
            space()
            show(entries: entries)
            if waitingRow != nil {
                isWaiting = false
                isWaiting = true
            }
        }
    }

    var allowsLink: @MainActor (URL) -> Bool = { _ in true }
    var openLink: (@MainActor (URL) -> Void)?
    var allowsLocalImage: (@MainActor (URL) -> Bool)?
    var remoteImageRule: (@MainActor (URL) -> ChatConfiguration.RemoteImages?)?

    /// Told each time the following starts or ends.
    var onFollowingChanged: @MainActor (Bool) -> Void = { _ in }

    /// Whether the end is followed. It is at first.
    private(set) var isFollowing = true

    /// Told, also in the middle of a layout, when what is in view may be something else.
    var onViewChanged: @MainActor () -> Void = {}

    /// Gets the id of a message or a file that is to be sent again.
    var onResend: @MainActor (String) -> Void = { _ in }
    /// Gets the id of a file whose transfer is to end.
    var onCancel: @MainActor (String) -> Void = { _ in }
    /// Gets the id of what a reaction is for, and the emoji.
    var onReact: @MainActor (String, String) -> Void = { _, _ in }
    /// Gets the id of a message that is quoted, for `showItem`.
    var onOpenQuote: @MainActor (String) -> Void = { _ in }
    /// Told of a right click and the like on what somebody has sent: its id, and where the menu is to point, in the
    /// coordinates of `widget`. That is a point for a click, and else all of it. Says whether there is a menu.
    var onMenu: @MainActor (String, GdkRectangle, Bool) -> Bool = { _, _, _ in false }

    private(set) var rows: [ChatGtkRow] = []

    /// The search whose matches are marked.
    var find = ChatFindState() {
        didSet { mark() }
    }

    /// The style sheet's, around the column.
    private static let padding = 12.0

    /// The calls that permission requests are about, by their ids.
    private(set) var requests: [String: ChatGtkToolCard.Request] = [:]

    /// A row at the end that says an answer is awaited.
    var isWaiting: Bool {
        get { waitingRow != nil }
        set {
            if newValue, waitingRow == nil {
                let row = ChatGtkRoleCard.waiting(look: look)
                gtk_widget_set_margin_top(row, look.isDual ? 8 : 0)
                gtk_box_append(column, row)
                waitingRow = row
            } else if !newValue, let row = waitingRow {
                gtk_box_remove(column, row)
                waitingRow = nil
            }
        }
    }
    private(set) var waitingRow: UnsafeMutablePointer<GtkWidget>?

    /// A row at the beginning that says earlier messages are on their way.
    var isLoadingEarlier: Bool {
        get { loadingRow != nil }
        set {
            guard newValue != isLoadingEarlier else {
                return
            }
            // It shows to a reader who is at the very beginning, and pushes the rows down there.
            if !newValue || gtk_adjustment_get_value(adjustment) > 0 {
                keepPlace()
            } else {
                kept = nil
            }
            if let row = loadingRow {
                gtk_box_remove(column, row)
                loadingRow = nil
            } else {
                let row = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 6)!
                gtk_widget_set_halign(row, GTK_ALIGN_CENTER)
                gtk_widget_add_css_class(row, ChatGtkStyle.loading)
                let spinner = gtk_spinner_new()!
                spinner.setRole(GTK_ACCESSIBLE_ROLE_PRESENTATION)
                gtk_spinner_start(OpaquePointer(spinner))
                gtk_box_append(row.cast(to: GtkBox.self), spinner)
                gtk_box_append(row.cast(to: GtkBox.self), ChatGtkStyle.label("Loading earlier messages\u{2026}", classes: [ChatGtkStyle.caption, ChatGtkStyle.secondary]))
                gtk_box_prepend(column, row)
                loadingRow = row
            }
        }
    }
    private(set) var loadingRow: UnsafeMutablePointer<GtkWidget>?

    /// The names of those who are typing, below the last row. A person can have none.
    var typing: [String?] = [] {
        didSet {
            guard typing != oldValue else {
                return
            }
            if typing.isEmpty {
                if let typingRow {
                    gtk_box_remove(column, typingRow.widget)
                }
                typingRow = nil
                return
            }
            let row = typingRow ?? {
                let made = ChatGtkTypingRow()
                gtk_box_insert_child_after(column, made.widget, rows.last?.widget ?? loadingRow)
                typingRow = made
                return made
            }()
            row.show(typing)
        }
    }
    private(set) var typingRow: ChatGtkTypingRow?

    /// Whether a reader who has left the end is at the beginning, or will be soon.
    var isNearTop: Bool {
        !isFollowing && gtk_adjustment_get_value(adjustment) <= 200
    }

    let adjustment: UnsafeMutablePointer<GtkAdjustment>
    let jumpButton: UnsafeMutablePointer<GtkWidget>
    private let scrolled: UnsafeMutablePointer<GtkWidget>
    private let column: UnsafeMutablePointer<GtkBox>
    /// The place at the last signal, to tell which way a scroll went.
    private var lastValue = 0.0
    /// The bounds at the last "changed", to tell a scroll from a move that new bounds caused.
    private var lastUpper = 0.0
    private var lastPage = 0.0
    /// The place has changed inside a layout.
    private var mustPlaceRows = false
    private var frameClock: (clock: OpaquePointer, handler: gulong)?

    /// A row that unfolds, until its layout has settled or the reader scrolls.
    private struct Unfolding {
        let row: ChatGtkRow
        let start = g_get_monotonic_time()
        /// The bounds and the row's height before it unfolds. What else grows meanwhile does not count.
        let upper: Double
        let height: Double
        var lastHeight: Double
    }
    private var unfolding: Unfolding?

    /// A row that stays where the reader sees it while the content above it changes, until its layout has settled or the
    /// reader scrolls.
    private struct Kept {
        let row: ChatGtkRow
        /// From the place of the scroll bar down to the row.
        let offset: Double
        let start = g_get_monotonic_time()
        var isOver: Bool { g_get_monotonic_time() - start > 1_000_000 }
    }
    private var kept: Kept?
    private var isMarked = false

    /// A match that is brought into view, until the layout of its row has settled or the reader scrolls. The time begins when
    /// there is a layout.
    private struct Sought {
        let row: ChatGtkRow
        let field: ChatSearchField
        var start: gint64?
    }
    private var sought: Sought?

    /// Coming this near to the end, going down, starts the following again.
    private static let nearEnd = 24.0

    init(look: ChatGtkRowLook) {
        self.look = look
        ChatGtkStyle.install()
        let columnWidget = gtk_box_new(GTK_ORIENTATION_VERTICAL, 0)!
        column = columnWidget.cast(to: GtkBox.self)
        gtk_widget_add_css_class(columnWidget, ChatGtkStyle.transcript)
        columnWidget.setRole(GTK_ACCESSIBLE_ROLE_LOG)

        scrolled = gtk_scrolled_window_new()!
        // While it has the focus, Page Up, Page Down, Home, End, and Control with an arrow scroll.
        gtk_widget_set_focusable(scrolled, 1)
        gtk_scrolled_window_set_policy(OpaquePointer(scrolled), GTK_POLICY_NEVER, GTK_POLICY_AUTOMATIC)
        gtk_scrolled_window_set_min_content_height(OpaquePointer(scrolled), 96)
        gtk_scrolled_window_set_child(OpaquePointer(scrolled), columnWidget)
        gtk_widget_set_hexpand(scrolled, 1)
        gtk_widget_set_vexpand(scrolled, 1)
        adjustment = gtk_scrolled_window_get_vadjustment(OpaquePointer(scrolled))!

        jumpButton = gtk_button_new_from_icon_name("go-bottom-symbolic")!
        gtk_widget_add_css_class(jumpButton, "circular")
        gtk_widget_add_css_class(jumpButton, "osd")
        gtk_widget_set_halign(jumpButton, GTK_ALIGN_END)
        gtk_widget_set_valign(jumpButton, GTK_ALIGN_END)
        gtk_widget_set_margin_end(jumpButton, 18)
        gtk_widget_set_margin_bottom(jumpButton, 12)
        // A click leaves the keyboard where it is.
        gtk_widget_set_focus_on_click(jumpButton, 0)
        gtk_widget_set_tooltip_text(jumpButton, "Jump to latest")
        jumpButton.setAccessibleLabel("Jump to latest")
        gtk_widget_set_visible(jumpButton, 0)

        widget = gtk_overlay_new()!
        gtk_overlay_set_child(OpaquePointer(widget), scrolled)
        gtk_overlay_add_overlay(OpaquePointer(widget), jumpButton)

        ChatGtkSignals.on(UnsafeMutableRawPointer(adjustment), "changed") { [weak self] in
            self?.boundsChanged()
        }
        ChatGtkSignals.on(UnsafeMutableRawPointer(adjustment), "value-changed") { [weak self] in
            self?.valueChanged()
        }
        ChatGtkSignals.on(UnsafeMutableRawPointer(scrolled), "realize") { [weak self] in
            self?.followFrames()
        }
        ChatGtkSignals.on(UnsafeMutableRawPointer(scrolled), "unrealize") { [weak self] in
            self?.leaveFrames()
        }
        let click = gtk_gesture_click_new()!
        gtk_gesture_single_set_button(click, 0)   // each of them
        gtk_event_controller_set_propagation_phase(click, GTK_PHASE_CAPTURE)
        for signal in ["pressed", "released"] {
            ChatGtkSignals.onClick(UnsafeMutableRawPointer(click), signal) { [weak self] in
                self?.keepPlaceForClick()
            }
        }
        gtk_widget_add_controller(scrolled, click)
        openMenus()
        ChatGtkSignals.on(UnsafeMutableRawPointer(jumpButton), "clicked") { [weak self] in
            self?.follow()
        }
        space()
    }

    // MARK: - Menus

    /// Ahead of a text, which has a menu of its own.
    private func openMenus() {
        let click = gtk_gesture_click_new()!
        gtk_gesture_single_set_button(click, guint(GDK_BUTTON_SECONDARY))
        let press = gtk_gesture_long_press_new()!
        gtk_gesture_single_set_touch_only(press, 1)
        for gesture in [click, press] {
            gtk_event_controller_set_propagation_phase(gesture, GTK_PHASE_CAPTURE)
            let isClick = gesture == click
            let open: @MainActor () -> Void = { [weak self] in
                var (x, y) = (0.0, 0.0)
                // A finger has a sequence of its own. The pointer has none.
                gtk_gesture_get_point(gesture, gtk_gesture_get_last_updated_sequence(gesture), &x, &y)
                if self?.openMenu(atX: x, y, isPoint: isClick) == true {
                    gtk_gesture_set_state(gesture, GTK_EVENT_SEQUENCE_CLAIMED)
                }
            }
            if isClick {
                ChatGtkSignals.onClick(UnsafeMutableRawPointer(gesture), "pressed", open)
            } else {
                ChatGtkSignals.onLongPress(UnsafeMutableRawPointer(gesture), open)
            }
            gtk_widget_add_controller(scrolled, gesture)
        }
        let keys = gtk_event_controller_key_new()!
        gtk_event_controller_set_propagation_phase(keys, GTK_PHASE_CAPTURE)
        ChatGtkSignals.onKey(UnsafeMutableRawPointer(keys)) { [weak self] key, modifiers in
            let isShifted = modifiers.rawValue & GDK_SHIFT_MASK.rawValue != 0
            guard key == guint(GDK_KEY_Menu) || (key == guint(GDK_KEY_F10) && isShifted) else {
                return false
            }
            return self?.openMenuOfFocus() ?? false
        }
        gtk_widget_add_controller(scrolled, keys)
    }

    /// The place is that of a finger or the pointer in `scrolled`.
    func openMenu(atX x: Double, _ y: Double, isPoint: Bool) -> Bool {
        guard let picked = gtk_widget_pick(scrolled, x, y, GTK_PICK_DEFAULT), let row = row(with: picked, isInBox: true) else {
            return false
        }
        guard isPoint else {
            return openMenu(of: row)
        }
        return onMenu(row.item.id, GdkRectangle(x: Int32(x), y: Int32(y), width: 1, height: 1), true)
    }

    func openMenuOfFocus() -> Bool {
        guard let root = gtk_widget_get_root(scrolled), let focused = gtk_root_get_focus(root),
              let row = row(with: focused, isInBox: false) else {
            return false
        }
        return openMenu(of: row)
    }

    /// Points to the part of the bubble that is in view.
    private func openMenu(of row: ChatGtkRow) -> Bool {
        var bounds = graphene_rect_t()
        guard let box = row.bubble?.box, gtk_widget_compute_bounds(box, widget, &bounds) != 0 else {
            return false
        }
        let height = Double(gtk_widget_get_height(widget))
        let top = min(max(0, Double(bounds.origin.y)), height - 1)
        let bottom = min(max(top + 1, Double(bounds.origin.y + bounds.size.height)), height)
        return onMenu(row.item.id, GdkRectangle(x: Int32(bounds.origin.x), y: Int32(top), width: Int32(bounds.size.width),
                                                height: Int32(bottom - top)), false)
    }

    private func row(with part: UnsafeMutablePointer<GtkWidget>, isInBox: Bool) -> ChatGtkRow? {
        rows.first { row in
            guard let bubble = row.bubble else {
                return false
            }
            let whole = isInBox ? bubble.box : row.widget
            return part == whole || gtk_widget_is_ancestor(part, whole) != 0
        }
    }

    /// Between the rows. In a chat between people each has its own distance.
    private func space() {
        gtk_box_set_spacing(column, look.isDual ? 0 : 12)
    }

    /// Whether the transcript itself, not something in it, has the keyboard.
    var hasFocus: Bool {
        gtk_widget_is_focus(scrolled) != 0
    }

    func takeFocus() {
        gtk_widget_grab_focus(scrolled)
    }

    /// The viewport, which moves the rows.
    private var viewport: UnsafeMutablePointer<GtkWidget> {
        gtk_widget_get_parent(UnsafeMutableRawPointer(column).assumingMemoryBound(to: GtkWidget.self))
    }

    /// GTK scrolls to the beginning of a widget that takes the focus, which helps with the Tab key. What is clicked is in
    /// sight already, and must not move under the pointer.
    func keepPlaceForClick() {
        gtk_viewport_set_scroll_to_focus(OpaquePointer(viewport), 0)
        ChatGtkSignals.whenIdle(priority: G_PRIORITY_DEFAULT_IDLE) { [weak self] in
            if let self {
                gtk_viewport_set_scroll_to_focus(OpaquePointer(viewport), 1)
            }
        }
    }

    // MARK: - Rows

    /// Shows the items. A row whose item is the same is left alone, one with the same id and kind takes the new item,
    /// and only the others are made or removed.
    func show(_ items: [ChatItem]) {
        show(entries: items.map { ChatGtkEntry(item: $0) })
    }

    func show(entries: [ChatGtkEntry]) {
        var start = 0
        while start < rows.count, start < entries.count, rows[start].entry == entries[start] {
            start += 1
        }
        var oldEnd = rows.count
        var newEnd = entries.count
        while oldEnd > start, newEnd > start, rows[oldEnd - 1].entry == entries[newEnd - 1] {
            oldEnd -= 1
            newEnd -= 1
        }
        guard oldEnd > start || newEnd > start else {
            return
        }

        if start < rows.count, let place = place(of: rows[start]), place.top <= gtk_adjustment_get_value(adjustment) {
            keepPlace()
        }

        var reusable: [String: ChatGtkRow] = [:]
        for row in rows[start..<oldEnd] {
            // Should two rows have one id, the second is made anew.
            if reusable[row.item.id] == nil {
                reusable[row.item.id] = row
            } else {
                remove(row)
            }
        }
        var shown: [ChatGtkRow] = []
        var previous = start > 0 ? rows[start - 1].widget : loadingRow
        for entry in entries[start..<newEnd] {
            let item = entry.item
            let row: ChatGtkRow
            if let known = reusable[item.id], known.update(entry) {
                reusable[item.id] = nil
                row = known
                if gtk_widget_get_prev_sibling(row.widget) != previous {
                    gtk_box_reorder_child_after(column, row.widget, previous)
                }
            } else {
                var look = look
                look.pictures.allowsLocalImage = { [weak self] url in
                    self?.allowsLocalImage?(url) ?? true
                }
                look.pictures.remoteImageRule = { [weak self] url in
                    self?.remoteImageRule?(url)
                }
                // Whether RichText opens the link its own way: not one that may not open, and not one that the host's
                // openLink has opened.
                row = ChatGtkRow(entry, look: look) { [weak self] url in
                    guard let self, self.allowsLink(url) else { return false }
                    guard let openLink = self.openLink else { return true }
                    openLink(url)
                    return false
                }
                row.toolCard?.onToggle = { [weak self] in self?.onViewChanged() }
                row.toolCard?.setRequest(requests[item.id] ?? .init())
                row.bubble?.onResend = { [weak self] id in self?.onResend(id) }
                row.bubble?.onCancel = { [weak self] id in self?.onCancel(id) }
                row.bubble?.onReact = { [weak self] id, emoji in self?.onReact(id, emoji) }
                row.bubble?.onOpenQuote = { [weak self] id in self?.onOpenQuote(id) }
                row.onOpen = { [weak self, weak row] in
                    if let self, let row {
                        keepTopInView(of: row)
                    }
                }
                gtk_box_insert_child_after(column, row.widget, previous)
            }
            shown.append(row)
            previous = row.widget
        }
        for row in reusable.values {
            remove(row)
        }
        rows.replaceSubrange(start..<oldEnd, with: shown)
        mark(shown)
    }

    func setRequests(_ new: [String: ChatGtkToolCard.Request]) {
        guard new != requests else {
            return
        }
        requests = new
        for row in rows {
            row.toolCard?.setRequest(new[row.item.id] ?? .init())
        }
    }

    private func remove(_ row: ChatGtkRow) {
        // GTK gives the focus of a removed widget to the first one it finds, the first message, and scrolls there.
        if gtk_widget_get_focus_child(row.widget) != nil {
            takeFocus()
        }
        // Its widget goes now, and the next layout would ask for its place.
        if unfolding?.row === row {
            unfolding = nil
        }
        if kept?.row === row {
            kept = nil
        }
        if sought?.row === row {
            sought = nil
        }
        gtk_box_remove(column, row.widget)
    }

    // MARK: - One call

    private func callRow(_ id: String) -> ChatGtkRow? {
        rows.last { $0.item.id == id && $0.toolCard != nil }
    }

    /// Whether the card of a call is unfolded, and whether all of its row is in view.
    func place(ofCall id: String) -> (isOpen: Bool, isInView: Bool) {
        guard let row = callRow(id), let card = row.toolCard, let place = place(of: row) else {
            return (false, false)
        }
        // In the scrolled content, the column's padding included.
        let start = place.top + Self.padding - gtk_adjustment_get_value(adjustment)
        return (card.isOpen, start >= -1 && start + place.height <= gtk_adjustment_get_page_size(adjustment) + 1)
    }

    /// Unfolds a call and brings it into view from its beginning.
    func showCall(_ id: String) {
        guard let row = callRow(id), let height = place(of: row)?.height else {
            return
        }
        unfolding = Unfolding(row: row, upper: gtk_adjustment_get_upper(adjustment), height: height, lastHeight: height)
        kept = nil
        row.toolCard?.open()
        // Now, and again with each layout of what has unfolded.
        boundsChanged()
    }

    /// Puts a message on the clipboard, or the part of it that is selected.
    func copy(_ message: ChatMessage) {
        if let text = rows.first(where: { $0.item.id == message.id })?.bubble?.markdown?.body.map({ UnsafeMutablePointer<GtkWidget>($0.widget) }),
           gtk_text_buffer_get_has_selection(gtk_text_view_get_buffer(text.cast(to: GtkTextView.self))) != 0 {
            gtk_widget_activate_action_variant(text, "clipboard.copy", nil)
        } else {
            gdk_clipboard_set_text(gtk_widget_get_clipboard(widget), message.text)
        }
    }

    /// Brings an item into view, in the middle, and marks it. Says whether there is one.
    @discardableResult
    func showItem(_ id: String) -> Bool {
        guard let row = rows.first(where: { $0.item.id == id }), let place = place(of: row) else {
            return false
        }
        row.bubble?.highlight()
        let page = gtk_adjustment_get_page_size(adjustment)
        let top = place.top + Self.padding
        let shown = gtk_adjustment_get_value(adjustment)
        guard top < shown || top + place.height > shown + page else {
            return true
        }
        let end = max(0, gtk_adjustment_get_upper(adjustment) - page)
        (unfolding, kept) = (nil, nil)
        lastValue = min(max(0, top - max(0, page - place.height) / 2), end)
        gtk_adjustment_set_value(adjustment, lastValue)
        // Else the next message would take the reader back to the end.
        setFollowing(end - lastValue <= Self.nearEnd)
        return true
    }

    // MARK: - Find

    /// All rows for a new search, or only `changed` ones: the others are marked for this search already. A streamed piece
    /// changes one row, and 2,000 rows with many matches cost milliseconds.
    private func mark(_ changed: [ChatGtkRow]? = nil) {
        guard !find.hits.isEmpty || isMarked else {
            return
        }
        if changed == nil {
            isMarked = !find.hits.isEmpty
        }
        for row in changed ?? rows {
            row.found = find.found(in: row.item.id)
        }
    }

    /// Unfolds what has the match the reader is on, and brings the match into view.
    func showFound() {
        guard let hit = find.current, let row = rows.first(where: { $0.item.id == hit.itemID }) else {
            sought = nil
            return
        }
        row.openFound(in: hit.field)
        (unfolding, kept) = (nil, nil)
        sought = Sought(row: row, field: hit.field)
        // Now, and again with each layout of what has unfolded.
        placeSought()
    }

    /// A match in view stays where it is, and else it comes to the middle.
    private func placeSought() {
        guard let now = sought else {
            return
        }
        let time = g_get_monotonic_time()
        guard now.start.map({ time - $0 < 1_000_000 }) ?? true else {
            sought = nil
            return
        }
        let place = now.row.place(of: now.field)
        var from = graphene_point_t(x: 0, y: Float(place.top))
        var to = graphene_point_t()
        let page = gtk_adjustment_get_page_size(adjustment)
        guard page > 0, gtk_widget_get_height(place.widget) > 0,
              gtk_widget_compute_point(place.widget, gtk_widget_get_parent(now.row.widget), &from, &to) != 0 else {
            return
        }
        sought?.start = now.start ?? time
        let top = Double(to.y) + Self.padding
        let value = gtk_adjustment_get_value(adjustment)
        let end = max(0, gtk_adjustment_get_upper(adjustment) - page)
        var new = value
        if top < value + Self.padding || top + place.height > value + page - Self.padding {
            new = min(max(0, top - max(0, page - place.height) / 2), end)
        }
        // Else the next message would take the reader back to the end. A match that stays in sight changes nothing later, when
        // an answer grows.
        if now.start == nil || new != value {
            setFollowing(end - new <= Self.nearEnd)
        }
        lastValue = new
        if new != value {
            gtk_adjustment_set_value(adjustment, new)
            mustPlaceRows = true
        }
    }

    // MARK: - Following the end

    /// Goes to the end and stays there.
    func follow() {
        unfolding = nil
        kept = nil
        setFollowing(true)
        goToEnd()
    }

    /// For a row that is about to become higher.
    private func keepTopInView(of row: ChatGtkRow) {
        if isFollowing, let height = place(of: row)?.height {
            unfolding = Unfolding(row: row, upper: gtk_adjustment_get_upper(adjustment), height: height, lastHeight: height)
        }
    }

    /// For a change above what the reader sees. The first row in view stays.
    private func keepPlace() {
        // What has unfolded and settled is in its place, and only a layout would end it: by the rule of placeUnfolding.
        if let now = unfolding {
            let age = g_get_monotonic_time() - now.start
            let height = place(of: now.row)?.height
            if height == nil || age >= 1_000_000 || age >= 250_000 && height == now.lastHeight {
                unfolding = nil
            }
        }
        guard !isFollowing, unfolding == nil, kept?.isOver ?? true else {
            return
        }
        kept = nil
        let value = gtk_adjustment_get_value(adjustment)
        for row in rows {
            if let place = place(of: row), place.top + place.height > value {
                kept = Kept(row: row, offset: place.top - value)
                return
            }
        }
    }

    private func placeKept(_ now: Kept) {
        guard !now.isOver, let place = place(of: now.row) else {
            kept = nil
            return
        }
        let value = place.top - now.offset
        if value != gtk_adjustment_get_value(adjustment) {
            lastValue = value
            gtk_adjustment_set_value(adjustment, value)
            mustPlaceRows = true
        }
    }

    private func goToEnd() {
        let end = gtk_adjustment_get_upper(adjustment) - gtk_adjustment_get_page_size(adjustment)
        lastValue = max(end, gtk_adjustment_get_lower(adjustment))
        gtk_adjustment_set_value(adjustment, lastValue)
        mustPlaceRows = true
    }

    /// GDK repeats the layout while something asks for it, and draws after that. GTK's own part comes first.
    private func followFrames() {
        guard frameClock == nil, let clock = gtk_widget_get_frame_clock(scrolled) else {
            return
        }
        // G_CONNECT_AFTER by its value: GLib 2.88 declares the flags so that Swift has no name for the constant.
        frameClock = (clock, ChatGtkSignals.on(UnsafeMutableRawPointer(clock), "layout", flags: GConnectFlags(rawValue: 1)) { [weak self] in
            guard let self, mustPlaceRows else {
                return
            }
            mustPlaceRows = false
            gtk_widget_queue_allocate(viewport)
        })
    }

    private func leaveFrames() {
        if let (clock, handler) = frameClock {
            g_signal_handler_disconnect(UnsafeMutableRawPointer(clock), handler)
            frameClock = nil
        }
    }

    private func boundsChanged() {
        lastUpper = gtk_adjustment_get_upper(adjustment)
        lastPage = gtk_adjustment_get_page_size(adjustment)
        // A transcript that fits has its end in sight.
        if lastUpper <= lastPage {
            setFollowing(true)
        }
        if let unfolding {
            placeUnfolding(unfolding)
        }
        placeSought()
        if isFollowing {
            kept = nil
            goToEnd()
        } else {
            if let kept {
                placeKept(kept)
            }
            lastValue = gtk_adjustment_get_value(adjustment)
        }
        onViewChanged()
    }

    /// Keeps the beginning of a row that unfolds in view, or the end when that is nearer. In each layout: the height of a
    /// text goes up and down before it is right.
    private func placeUnfolding(_ now: Unfolding) {
        let age = g_get_monotonic_time() - now.start
        guard let place = place(of: now.row), age < 1_000_000, age < 250_000 || place.height != now.lastHeight else {
            unfolding = nil
            return
        }
        unfolding?.lastHeight = place.height
        let end = now.upper + place.height - now.height - lastPage
        setFollowing(end <= place.top)
        if !isFollowing {
            lastValue = place.top
            gtk_adjustment_set_value(adjustment, place.top)
            mustPlaceRows = true
        }
    }

    /// Where a row is in the column's content, which begins below the column's padding: a scroll to its top leaves as much
    /// space above it.
    private func place(of row: ChatGtkRow) -> (top: Double, height: Double)? {
        var bounds = graphene_rect_t()
        guard let parent = gtk_widget_get_parent(row.widget), gtk_widget_compute_bounds(row.widget, parent, &bounds) != 0 else {
            return nil
        }
        return (Double(bounds.origin.y), Double(bounds.size.height))
    }

    private func valueChanged() {
        // A shorter content moves the place, and says so before it reports the new bounds. That is not the reader.
        guard gtk_adjustment_get_upper(adjustment) == lastUpper, gtk_adjustment_get_page_size(adjustment) == lastPage else {
            return
        }
        let value = gtk_adjustment_get_value(adjustment)
        let moved = value - lastValue
        lastValue = value
        if moved != 0 {
            unfolding = nil
            kept = nil
            sought = nil
        }
        if moved < 0 {
            setFollowing(false)
        } else if moved > 0 {
            if lastUpper - lastPage - value <= Self.nearEnd {
                setFollowing(true)
            }
        }
        onViewChanged()
    }

    private func setFollowing(_ following: Bool) {
        guard following != isFollowing else {
            return
        }
        isFollowing = following
        gtk_widget_set_visible(jumpButton, following ? 0 : 1)
        onFollowingChanged(following)
    }
}
