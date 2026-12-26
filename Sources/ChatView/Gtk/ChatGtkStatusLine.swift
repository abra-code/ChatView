// Sources/ChatView/Gtk/ChatGtkStatusLine.swift
//
// The line under the composer: the options of the session, such as the model and the mode, how much of the context is
// used and what it cost, and whether the agent knows the conversation shown. As SessionStatusBar in the SwiftUI view.

import CChatViewGtk

@MainActor
final class ChatGtkStatusLine {
    typealias Widget = UnsafeMutablePointer<GtkWidget>

    /// What it shows of the store.
    struct State: Equatable {
        var options: [SessionConfigOption] = []
        var usage: UsageInfo?
        /// None without a session.
        var context: ChatContextState?

        init() {}

        @MainActor
        init(_ store: ChatStore, _ configuration: ChatConfiguration) {
            options = store.configOptions
            usage = store.usage
            context = !configuration.readOnly && store.isConfigured ? store.contextState : nil
        }

        var isEmpty: Bool {
            options.isEmpty && usage == nil && (context ?? .synced) == .synced
        }
    }

    let widget: Widget
    private(set) var options: [ChatGtkSessionOption] = []
    let usageLabel: Widget
    let context: Widget
    let contextLabel: Widget

    /// Gets the id of an option and the value the user has chosen for it.
    var onChoose: @MainActor (String, String) -> Void = { _, _ in }
    /// Takes the keyboard from an option that goes.
    var parkFocus: @MainActor () -> Void = {}

    private var state = State()
    private let optionBox: Widget
    private let dot: Widget

    init() {
        widget = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 12)!
        for name in [ChatGtkStyle.statusLine, ChatGtkStyle.caption] {
            gtk_widget_add_css_class(widget, name)
        }
        gtk_widget_set_visible(widget, 0)
        optionBox = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 12)!
        gtk_widget_set_hexpand(optionBox, 1)
        usageLabel = Self.label(PANGO_ELLIPSIZE_END)
        gtk_widget_add_css_class(usageLabel, "numeric")
        context = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 4)!
        dot = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 0)!
        dot.setRole(GTK_ACCESSIBLE_ROLE_PRESENTATION)
        gtk_widget_add_css_class(dot, ChatGtkStyle.contextDot)
        gtk_widget_set_valign(dot, GTK_ALIGN_CENTER)
        contextLabel = Self.label(PANGO_ELLIPSIZE_END)
        gtk_box_append(context.cast(to: GtkBox.self), dot)
        gtk_box_append(context.cast(to: GtkBox.self), contextLabel)
        for part in [optionBox, usageLabel, context] {
            gtk_box_append(widget.cast(to: GtkBox.self), part)
        }
    }

    /// A text in one line.
    fileprivate static func label(_ cut: PangoEllipsizeMode) -> Widget {
        let label = gtk_label_new(nil)!
        gtk_label_set_ellipsize(OpaquePointer(label), cut)
        gtk_widget_add_css_class(label, ChatGtkStyle.secondary)
        return label
    }

    func show(_ new: State) {
        guard new != state else {
            return
        }
        let old = state
        state = new
        if new.options != old.options {
            showOptions()
        }
        gtk_label_set_text(OpaquePointer(usageLabel), new.usage.map(ChatStatusText.usage) ?? "")
        gtk_widget_set_visible(usageLabel, new.usage == nil ? 0 : 1)
        if let shown = new.context {
            gtk_label_set_text(OpaquePointer(contextLabel), ChatStatusText.context(shown))
            gtk_widget_set_tooltip_text(context, ChatStatusText.contextHelp(shown))
            contextLabel.setAccessibleDescription(ChatStatusText.contextHelp(shown))
            for (state, name) in [(ChatContextState.synced, ChatGtkStyle.contextSynced), (.pending, ChatGtkStyle.contextPending)] {
                if state == shown {
                    gtk_widget_add_css_class(dot, name)
                } else {
                    gtk_widget_remove_css_class(dot, name)
                }
            }
        }
        gtk_widget_set_visible(context, new.context == nil ? 0 : 1)
        gtk_widget_set_visible(widget, new.isEmpty ? 0 : 1)
    }

    /// An option that is there still keeps its widget, and with it the keyboard and its open menu.
    private func showOptions() {
        let box = optionBox.cast(to: GtkBox.self)
        var left = options
        options = state.options.map { option in
            let index = left.firstIndex { $0.id == option.id && $0.isMenu == ChatGtkSessionOption.isMenu(option) }
            let control = index.map { left.remove(at: $0) } ?? ChatGtkSessionOption(option)
            control.show(option)
            return control
        }
        for control in left {
            if gtk_widget_get_focus_child(optionBox) == control.widget {
                parkFocus()
            }
            gtk_box_remove(box, control.widget)
        }
        var previous: Widget?
        for control in options {
            if gtk_widget_get_parent(control.widget) == nil {
                gtk_box_append(box, control.widget)
                control.onChoose = { [weak self] id, value in self?.onChoose(id, value) }
            }
            gtk_box_reorder_child_after(box, control.widget, previous)
            previous = control.widget
        }
    }
}

/// An option of the session with its current choice: a menu of the choices, or a text where there is no other. What it
/// shows is what the agent has confirmed, so a choice that the agent refuses is not shown as made.
@MainActor
final class ChatGtkSessionOption {
    typealias Widget = UnsafeMutablePointer<GtkWidget>

    let id: String
    let widget: Widget
    let isMenu: Bool
    var onChoose: @MainActor (String, String) -> Void = { _, _ in }

    private let label: Widget
    private var shown: SessionConfigOption?
    /// Its state is the current choice, which the menu marks.
    private let choose: OpaquePointer

    static func isMenu(_ option: SessionConfigOption) -> Bool {
        option.options.count > 1
    }

    init(_ option: SessionConfigOption) {
        id = option.id
        isMenu = Self.isMenu(option)
        label = ChatGtkStatusLine.label(PANGO_ELLIPSIZE_MIDDLE)
        let type = g_variant_type_new("s")
        choose = g_simple_action_new_stateful("choose", type, g_variant_new_string(option.currentValue))!
        g_variant_type_free(type)
        guard isMenu else {
            widget = label
            return
        }
        widget = gtk_menu_button_new()!
        let button = OpaquePointer(widget)
        gtk_menu_button_set_has_frame(button, 0)
        gtk_menu_button_set_always_show_arrow(button, 1)
        gtk_menu_button_set_direction(button, GTK_ARROW_UP)
        gtk_menu_button_set_child(button, label)
        gtk_widget_set_focus_on_click(widget, 0)
        let actions = g_simple_action_group_new()!
        g_action_map_add_action(OpaquePointer(actions), choose)
        gtk_widget_insert_action_group(widget, "option", OpaquePointer(actions))
        g_object_unref(UnsafeMutableRawPointer(actions))
        // With a handler the action does not take the choice as its state by itself.
        ChatGtkSignals.onActivate(UnsafeMutableRawPointer(choose)) { [weak self] value in
            if let self, value != shown?.currentValue {
                onChoose(id, value)
            }
        }
    }

    isolated deinit {
        g_object_unref(UnsafeMutableRawPointer(choose))
    }

    func show(_ new: SessionConfigOption) {
        let old = shown
        shown = new
        let text = ChatStatusText.option(new)
        gtk_label_set_text(OpaquePointer(label), text)
        // It is cut where there is no room.
        gtk_widget_set_tooltip_text(widget, text)
        guard isMenu else {
            return
        }
        g_simple_action_set_state(choose, g_variant_new_string(new.currentValue))
        guard new.options != old?.options else {
            return
        }
        // Another choice could come under the pointer just before the click.
        gtk_menu_button_popdown(OpaquePointer(widget))
        let menu = g_menu_new()!
        for choice in new.options {
            // An underscore marks a key in the title of an item.
            let title = String(choice.name.flatMap { $0 == "_" ? "__" : String($0) })
            let item = g_menu_item_new(title, nil)!
            g_menu_item_set_action_and_target_value(item, "option.choose", g_variant_new_string(choice.value))
            g_menu_append_item(menu, item)
            g_object_unref(UnsafeMutableRawPointer(item))
        }
        gtk_menu_button_set_menu_model(OpaquePointer(widget), UnsafeMutableRawPointer(menu).assumingMemoryBound(to: GMenuModel.self))
        g_object_unref(UnsafeMutableRawPointer(menu))
    }
}
