// Sources/ChatView/Gtk/ChatGtkFindBar.swift
//
// The bar that searches the conversation: a field, "3 of 12", the buttons to the match before and after, and the options. It
// is a GtkSearchBar, so Escape in it closes it. As ChatFindBar in the SwiftUI view: the store has the search and the place in
// it. It is not RichText's bar, which searches one document.

import CChatViewGtk
import RichText

@MainActor
final class ChatGtkFindBar {
    typealias Widget = UnsafeMutablePointer<GtkWidget>

    let widget: Widget
    let field: Widget
    let count: Widget
    let previous: Widget
    let next: Widget
    let options: Widget
    private(set) var checks: [(button: Widget, choice: Choice)] = []

    /// Told when the bar goes with the keyboard in it.
    var parkFocus: @MainActor () -> Void = {}

    enum Choice {
        case option(WritableKeyPath<RichTextSearchOptions, Bool>)
        case scope(ChatSearchScope)
    }

    private let store: ChatStore
    private var isUpdating = false
    private var shownSummary = ""
    /// The last query that was shown or typed.
    private var knownQuery = ""

    private var bar: OpaquePointer { OpaquePointer(widget) }
    private var isOpen: Bool { gtk_search_bar_get_search_mode(bar) != 0 }

    init(store: ChatStore) {
        self.store = store
        widget = gtk_search_bar_new()!
        field = gtk_search_entry_new()!
        gtk_search_entry_set_placeholder_text(OpaquePointer(field), "Find in conversation")
        field.setAccessibleLabel("Find in conversation")
        gtk_widget_set_hexpand(field, 1)
        count = gtk_label_new(nil)!
        gtk_widget_add_css_class(count, ChatGtkStyle.secondary)
        gtk_widget_add_css_class(count, "numeric")
        previous = Self.button("go-up-symbolic", "Previous match")
        next = Self.button("go-down-symbolic", "Next match")
        options = gtk_menu_button_new()!
        gtk_menu_button_set_icon_name(OpaquePointer(options), "view-more-symbolic")
        gtk_widget_set_tooltip_text(options, "Find options")
        options.setAccessibleLabel("Find options")
        let row = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 6)!
        for part in [field, count, previous, next, options] {
            gtk_box_append(row.cast(to: GtkBox.self), part)
        }
        gtk_search_bar_set_child(bar, row)
        gtk_search_bar_connect_entry(bar, OpaquePointer(field))
        gtk_search_bar_set_show_close_button(bar, 1)
        addOptions()
        connect()
    }

    private static func button(_ icon: String, _ title: String) -> Widget {
        let button = gtk_button_new_from_icon_name(icon)!
        gtk_widget_set_focus_on_click(button, 0)
        gtk_widget_set_tooltip_text(button, title)
        button.setAccessibleLabel(title)
        return button
    }

    private func addOptions() {
        let list = gtk_box_new(GTK_ORIENTATION_VERTICAL, 4)!
        let titles: [(String, Choice)] = [("Match Case", .option(\.caseSensitive)), ("Whole Words", .option(\.wholeWord)),
                                          ("Match Diacritics", .option(\.diacriticSensitive)), ("Regular Expression", .option(\.regularExpression)),
                                          ("Include Thoughts", .scope(.thoughts)), ("Include Tool Calls", .scope(.toolCalls))]
        for (title, choice) in titles {
            let check = gtk_check_button_new_with_label(title)!
            gtk_box_append(list.cast(to: GtkBox.self), check)
            checks.append((check, choice))
            ChatGtkSignals.on(UnsafeMutableRawPointer(check), "toggled") { [weak self] in
                self?.toggled(check, choice)
            }
        }
        let popover = gtk_popover_new()!
        gtk_popover_set_child(popover.cast(to: GtkPopover.self), list)
        gtk_menu_button_set_popover(OpaquePointer(options), popover)
    }

    private func toggled(_ check: Widget, _ choice: Choice) {
        guard !isUpdating else {
            return
        }
        let isOn = gtk_check_button_get_active(check.cast(to: GtkCheckButton.self)) != 0
        switch choice {
        case .option(let path):
            var options = store.find.options
            options[keyPath: path] = isOn
            store.setFindOptions(options)
        case .scope(let part):
            store.setFindScope(isOn ? store.find.scope.union(part) : store.find.scope.subtracting(part))
        }
    }

    private var text: String {
        gtk_editable_get_text(OpaquePointer(field)).map { String(cString: $0) } ?? ""
    }

    private func search() {
        knownQuery = text
        store.setFindQuery(knownQuery)
    }

    private func connect() {
        // It comes when the typing pauses. A bar that closes clears its field, which is not a search.
        ChatGtkSignals.on(UnsafeMutableRawPointer(field), "search-changed") { [weak self] in
            guard let self, !isUpdating, isOpen else {
                return
            }
            search()
        }
        ChatGtkSignals.on(UnsafeMutableRawPointer(field), "activate") { [weak self] in
            guard let self else {
                return
            }
            // Return can come before the typing has paused.
            if text != store.find.query {
                search()
            } else {
                store.findNext()
            }
        }
        for signal in ["next-match", "previous-match"] {
            ChatGtkSignals.on(UnsafeMutableRawPointer(field), signal) { [store] in
                signal == "next-match" ? store.findNext() : store.findPrevious()
            }
        }
        ChatGtkSignals.on(UnsafeMutableRawPointer(field), "stop-search") { [weak self] in self?.store.dismissFind() }
        ChatGtkSignals.on(UnsafeMutableRawPointer(previous), "clicked") { [weak self] in self?.store.findPrevious() }
        ChatGtkSignals.on(UnsafeMutableRawPointer(next), "clicked") { [weak self] in self?.store.findNext() }
        // The bar's own button to close it, and Escape.
        ChatGtkSignals.onNotify(UnsafeMutableRawPointer(widget), "search-mode-enabled") { [weak self] in
            guard let self, !isUpdating, !isOpen, store.find.isPresented else {
                return
            }
            store.dismissFind()
        }
    }

    /// The scopes are for what agents do, which a chat between people does not show.
    func show(_ find: ChatFindState, hasScopes: Bool) {
        isUpdating = true
        defer { isUpdating = false }
        let asksForFocus = find.isPresented && find.focusRequests != find.focusHonored
        if isOpen != find.isPresented {
            if !find.isPresented, gtk_widget_get_focus_child(widget) != nil {
                parkFocus()
            }
            // The bar puts the keyboard in its field as it opens. When the host has opened it, the user types elsewhere.
            if !asksForFocus {
                gtk_search_bar_connect_entry(bar, nil)
            }
            gtk_search_bar_set_search_mode(bar, find.isPresented ? 1 : 0)
            if !asksForFocus {
                gtk_search_bar_connect_entry(bar, OpaquePointer(field))
            }
        }
        if asksForFocus {
            store.markFindFocusHonored()
            gtk_widget_grab_focus(field)
        }
        // Only a query from elsewhere. What the user has typed since the last search is still to come.
        if find.query != knownQuery {
            knownQuery = find.query
            gtk_editable_set_text(OpaquePointer(field), find.query)
        }
        let summary = find.summary
        gtk_label_set_text(OpaquePointer(count), summary)
        if find.isPresented, summary != shownSummary, !summary.isEmpty, gtk_widget_get_mapped(widget) != 0 {
            gtk_accessible_announce(OpaquePointer(count), summary, GTK_ACCESSIBLE_ANNOUNCEMENT_PRIORITY_MEDIUM)
        }
        shownSummary = summary
        for button in [previous, next] {
            gtk_widget_set_sensitive(button, find.hits.isEmpty ? 0 : 1)
        }
        for (button, choice) in checks {
            let isOn = switch choice {
            case .option(let path): find.options[keyPath: path]
            case .scope(let part): find.scope.contains(part)
            }
            gtk_check_button_set_active(button.cast(to: GtkCheckButton.self), isOn ? 1 : 0)
            if case .scope = choice {
                gtk_widget_set_visible(button, hasScopes ? 1 : 0)
            }
        }
    }
}
