// Sources/ChatView/Gtk/ChatGtkCommandMenu.swift
//
// The slash commands of an agent that the user's draft may become, over the composer: "/" lists them, and each further
// letter leaves fewer. As SlashCommandMenuView in the SwiftUI view. A chosen command goes into the field, and is sent as
// an ordinary message.

import CChatViewGtk

@MainActor
final class ChatGtkCommandMenu {
    typealias Widget = UnsafeMutablePointer<GtkWidget>

    let widget: Widget
    private(set) var rows: [Widget] = []
    let moreLabel: Widget
    /// As high as its rows, up to a limit: in a chat that is not high they scroll.
    let list: ChatGtkBoundedHeight

    var onChoose: @MainActor (SlashCommand) -> Void = { _ in }
    /// Takes the keyboard from a row that goes.
    var parkFocus: @MainActor () -> Void = {}

    private var matches: [SlashCommand] = []
    private let column: Widget

    init() {
        column = gtk_box_new(GTK_ORIENTATION_VERTICAL, 0)!
        column.setRole(GTK_ACCESSIBLE_ROLE_GROUP)
        column.setAccessibleLabel("Commands")
        moreLabel = ChatGtkStyle.label("", classes: [ChatGtkStyle.caption, ChatGtkStyle.secondary, ChatGtkStyle.moreCommands])
        gtk_box_append(column.cast(to: GtkBox.self), moreLabel)
        list = ChatGtkBoundedHeight(column, name: "Commands")
        // The list can have the keyboard itself.
        widget = gtk_box_new(GTK_ORIENTATION_VERTICAL, 0)!
        gtk_widget_add_css_class(widget, ChatGtkStyle.commands)
        gtk_box_append(widget.cast(to: GtkBox.self), list.widget)
        gtk_widget_set_visible(widget, 0)
        // A viewer has no composer and never places it.
        g_object_ref_sink(UnsafeMutableRawPointer(widget))
    }

    isolated deinit {
        g_object_unref(UnsafeMutableRawPointer(widget))
    }

    func show(_ new: [SlashCommand]) {
        guard new != matches else {
            return
        }
        matches = new
        if gtk_widget_get_focus_child(widget) != nil {
            parkFocus()
        }
        for row in rows {
            gtk_box_remove(column.cast(to: GtkBox.self), row)
        }
        rows = new.prefix(SlashCommandMenu.visibleLimit).map(row)
        for (index, row) in rows.enumerated() {
            gtk_box_insert_child_after(column.cast(to: GtkBox.self), row, index == 0 ? nil : rows[index - 1])
        }
        let more = SlashCommandMenu.more(new.count)
        gtk_label_set_text(OpaquePointer(moreLabel), more ?? "")
        gtk_widget_set_visible(moreLabel, more == nil ? 0 : 1)
        gtk_widget_set_visible(widget, new.isEmpty ? 0 : 1)
    }

    private func row(_ command: SlashCommand) -> Widget {
        let line = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 8)!
        for (text, name) in [("/" + command.name, ChatGtkStyle.commandName), (command.description, ChatGtkStyle.secondary)] {
            let label = gtk_label_new(text)!
            gtk_label_set_ellipsize(OpaquePointer(label), PANGO_ELLIPSIZE_END)
            // A description can have more than one line.
            gtk_label_set_single_line_mode(OpaquePointer(label), 1)
            gtk_widget_add_css_class(label, name)
            gtk_box_append(line.cast(to: GtkBox.self), label)
        }
        let button = gtk_button_new()!
        gtk_button_set_child(button.cast(to: GtkButton.self), line)
        gtk_widget_add_css_class(button, "flat")
        // A click leaves the keyboard in the field.
        gtk_widget_set_focus_on_click(button, 0)
        ChatGtkSignals.on(UnsafeMutableRawPointer(button), "clicked") { [weak self] in
            self?.onChoose(command)
        }
        return button
    }
}
