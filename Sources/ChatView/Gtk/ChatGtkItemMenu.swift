// Sources/ChatView/Gtk/ChatGtkItemMenu.swift
//
// The menu of a message, a picture or a file in a chat between people: the quick reactions in a row, then Reply, Edit, Copy
// and Delete, as far as they are possible. It opens with a right click, with a long press on a touch screen, and with the Menu
// key or Shift+F10 when the keyboard is in the bubble.
//
// It takes the place of the text's own menu, so Copy copies the selected part of the text when there is one.

import CChatViewGtk

@MainActor
final class ChatGtkItemMenu {
    typealias Widget = UnsafeMutablePointer<GtkWidget>

    enum Choice: String, CaseIterable {
        case reply = "Reply"
        case edit = "Edit"
        case copy = "Copy"
        case delete = "Delete"
    }

    /// What there is to do with an item.
    struct Entries: Equatable {
        /// The user's own reactions to it. None where there are no reactions. Those of others change nothing in the menu.
        var ownReactions: Set<String>?
        var choices: [Choice] = []

        var isEmpty: Bool { ownReactions == nil && choices.isEmpty }
    }

    /// The menu that is open.
    struct Shown {
        let id: String
        let entries: Entries
        let popover: Widget
        let reactions: [Widget]
        /// What had the keyboard before, held until the menu closes.
        let focus: Widget?
    }
    private(set) var shown: Shown?

    /// What the view answers for the item with an id.
    var entries: @MainActor (String) -> Entries = { _ in Entries() }
    var onReact: @MainActor (String, String) -> Void = { _, _ in }
    var onChoose: @MainActor (String, Choice) -> Void = { _, _ in }
    /// Gets the keyboard back when the menu closes: what had it before, when that is still there. GTK would give it to the first
    /// widget it finds in the parent, and scroll there.
    var restoreFocus: @MainActor (Widget?) -> Void = { focus in
        if let focus {
            gtk_widget_grab_focus(focus)
        }
    }

    private let parent: Widget

    /// It opens over `parent`, which has to be able to have a child that is a window of its own, as GtkOverlay.
    init(over parent: Widget) {
        self.parent = parent
    }

    isolated deinit {
        close()
    }

    /// Opens at a place in the parent, or over it. Says whether there is anything to do with the item.
    func show(_ id: String, at place: GdkRectangle, isPoint: Bool) -> Bool {
        let entries = entries(id)
        guard !entries.isEmpty else {
            return false
        }
        close()
        let model = g_menu_new()!
        if entries.ownReactions != nil {
            let item = g_menu_item_new(nil, nil)!
            g_menu_item_set_attribute_value(item, "custom", g_variant_new_string("reactions"))
            Self.add(section: [item], to: model)
        }
        // Delete is by itself, away from the others.
        for part in [entries.choices.filter { $0 != .delete }, entries.choices.filter { $0 == .delete }] where !part.isEmpty {
            Self.add(section: part.map { choice in
                let item = g_menu_item_new(choice.rawValue, nil)!
                g_menu_item_set_action_and_target_value(item, "item.choose", g_variant_new_string(choice.rawValue))
                return item
            }, to: model)
        }
        let popover = gtk_popover_menu_new_from_model(UnsafeMutableRawPointer(model).assumingMemoryBound(to: GMenuModel.self))!
        g_object_unref(UnsafeMutableRawPointer(model))
        // It is let go of in `close`, whether or not the parent is there still.
        g_object_ref_sink(UnsafeMutableRawPointer(popover))
        popover.setAccessibleLabel("Actions")

        let type = g_variant_type_new("s")
        let choose = g_simple_action_new("choose", type)!
        g_variant_type_free(type)
        ChatGtkSignals.onActivate(UnsafeMutableRawPointer(choose)) { [weak self] name in
            if let choice = Choice(rawValue: name) {
                self?.onChoose(id, choice)
            }
        }
        let actions = OpaquePointer(g_simple_action_group_new()!)
        g_action_map_add_action(actions, choose)
        g_object_unref(UnsafeMutableRawPointer(choose))
        gtk_widget_insert_action_group(popover, "item", actions)
        g_object_unref(UnsafeMutableRawPointer(actions))

        var buttons: [Widget] = []
        if let own = entries.ownReactions {
            let row = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 2)!
            gtk_widget_add_css_class(row, ChatGtkStyle.quickReactions)
            buttons = ChatDualText.quickReactions.map { emoji in
                let isOwn = own.contains(emoji)
                let button = gtk_button_new_with_label(emoji)!
                gtk_button_set_has_frame(button.cast(to: GtkButton.self), 0)
                gtk_widget_add_css_class(button, "circular")
                button.setAccessibleLabel(isOwn ? "Take back \(emoji)" : "React with \(emoji)")
                if isOwn {
                    gtk_widget_add_css_class(button, ChatGtkStyle.ownReaction)
                }
                ChatGtkSignals.on(UnsafeMutableRawPointer(button), "clicked") { [weak self] in
                    self?.dismiss()
                    self?.onReact(id, emoji)
                }
                gtk_box_append(row.cast(to: GtkBox.self), button)
                return button
            }
            gtk_popover_menu_add_child(OpaquePointer(popover), row, "reactions")
        }

        let menu = popover.cast(to: GtkPopover.self)
        var place = place
        gtk_widget_set_parent(popover, parent)
        gtk_popover_set_pointing_to(menu, &place)
        if isPoint {
            gtk_popover_set_has_arrow(menu, 0)
            gtk_widget_set_halign(popover, gtk_widget_get_direction(parent) == GTK_TEXT_DIR_RTL ? GTK_ALIGN_END : GTK_ALIGN_START)
        }
        let focus = gtk_widget_get_root(parent).flatMap { gtk_root_get_focus($0) }
        if let focus {
            g_object_ref(UnsafeMutableRawPointer(focus))
        }
        shown = Shown(id: id, entries: entries, popover: popover, reactions: buttons, focus: focus)
        ChatGtkSignals.on(UnsafeMutableRawPointer(popover), "closed") { [weak self] in
            // The entry that closes it acts after this, and needs its widget.
            ChatGtkSignals.whenIdle(priority: G_PRIORITY_DEFAULT) {
                if let self, self.shown?.popover == popover {
                    self.close()
                }
            }
        }
        gtk_popover_popup(menu)
        return true
    }

    /// Closes it when what it offers is not possible any more. An entry must not act on something else than it says.
    func update() {
        if let shown, entries(shown.id) != shown.entries {
            dismiss()
        }
    }

    private func dismiss() {
        if let shown {
            gtk_popover_popdown(shown.popover.cast(to: GtkPopover.self))
        }
    }

    private func close() {
        guard let shown else {
            return
        }
        self.shown = nil
        let popover = shown.popover
        // The keyboard stays in the popover after it has closed, until it is unparented.
        if let root = gtk_widget_get_root(popover), let now = gtk_root_get_focus(root), gtk_widget_is_ancestor(now, popover) != 0 {
            let isThere = shown.focus.map {
                gtk_widget_get_root($0) == root && gtk_widget_get_mapped($0) != 0 && gtk_widget_is_sensitive($0) != 0
            } ?? false
            restoreFocus(isThere ? shown.focus : nil)
        }
        if gtk_widget_get_parent(popover) != nil {
            gtk_widget_unparent(popover)
        }
        g_object_unref(UnsafeMutableRawPointer(popover))
        if let focus = shown.focus {
            g_object_unref(UnsafeMutableRawPointer(focus))
        }
    }

    private static func add(section items: [OpaquePointer], to menu: OpaquePointer) {
        let section = g_menu_new()!
        for item in items {
            g_menu_append_item(section, item)
            g_object_unref(UnsafeMutableRawPointer(item))
        }
        g_menu_append_section(menu, nil, UnsafeMutableRawPointer(section).assumingMemoryBound(to: GMenuModel.self))
        g_object_unref(UnsafeMutableRawPointer(section))
    }
}
