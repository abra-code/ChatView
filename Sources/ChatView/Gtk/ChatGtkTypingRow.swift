// Sources/ChatView/Gtk/ChatGtkTypingRow.swift
//
// Somebody is typing: a bubble with three dots that light up in turn, and who it is.

import CChatViewGtk

@MainActor
final class ChatGtkTypingRow {
    let widget: UnsafeMutablePointer<GtkWidget>
    let label: UnsafeMutablePointer<GtkWidget>

    init() {
        widget = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 6)!
        widget.setRole(GTK_ACCESSIBLE_ROLE_GROUP)
        gtk_widget_set_margin_top(widget, 6)
        let bubble = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 4)!
        gtk_widget_add_css_class(bubble, ChatGtkStyle.bubble)
        gtk_widget_add_css_class(bubble, ChatGtkStyle.typing)
        for _ in 0..<3 {
            let dot = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 0)!
            gtk_widget_add_css_class(dot, ChatGtkStyle.typingDot)
            gtk_widget_set_valign(dot, GTK_ALIGN_CENTER)
            gtk_box_append(bubble.cast(to: GtkBox.self), dot)
        }
        label = ChatGtkStyle.label("", classes: [ChatGtkStyle.caption, ChatGtkStyle.secondary])
        gtk_widget_set_valign(label, GTK_ALIGN_END)
        gtk_box_append(widget.cast(to: GtkBox.self), bubble)
        gtk_box_append(widget.cast(to: GtkBox.self), label)
    }

    func show(_ names: [String?]) {
        let text = ChatDualText.typing(names)
        gtk_label_set_text(OpaquePointer(label), text ?? "")
        gtk_widget_set_visible(label, text == nil ? 0 : 1)
        widget.setAccessibleLabel(text ?? "Somebody is typing")
    }
}
