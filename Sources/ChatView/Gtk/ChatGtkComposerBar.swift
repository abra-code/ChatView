// Sources/ChatView/Gtk/ChatGtkComposerBar.swift
//
// Over the field of the composer: that the text is for an answer to a message, or a new text for one, with a button that
// ends that.

import CChatViewGtk

@MainActor
final class ChatGtkComposerBar {
    typealias Widget = UnsafeMutablePointer<GtkWidget>

    let widget: Widget
    let title: Widget
    let detail: Widget
    let cancel: Widget
    private let icon: Widget

    var onCancel: @MainActor () -> Void = {}

    init() {
        widget = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 8)!
        gtk_widget_add_css_class(widget, ChatGtkStyle.composerBar)
        gtk_widget_set_visible(widget, 0)
        icon = gtk_image_new()!
        icon.setRole(GTK_ACCESSIBLE_ROLE_PRESENTATION)
        gtk_widget_add_css_class(icon, ChatGtkStyle.secondary)
        let texts = gtk_box_new(GTK_ORIENTATION_VERTICAL, 1)!
        gtk_widget_set_hexpand(texts, 1)
        gtk_widget_set_valign(texts, GTK_ALIGN_CENTER)
        title = ChatGtkStyle.label("", classes: [ChatGtkStyle.caption, ChatGtkStyle.quoteSender])
        detail = ChatGtkStyle.label("", classes: [ChatGtkStyle.caption, ChatGtkStyle.secondary])
        for label in [title, detail] {
            gtk_label_set_ellipsize(OpaquePointer(label), PANGO_ELLIPSIZE_END)
            gtk_label_set_single_line_mode(OpaquePointer(label), 1)
            gtk_label_set_wrap(OpaquePointer(label), 0)
            gtk_box_append(texts.cast(to: GtkBox.self), label)
        }
        cancel = gtk_button_new_from_icon_name("window-close-symbolic")!
        gtk_button_set_has_frame(cancel.cast(to: GtkButton.self), 0)
        gtk_widget_add_css_class(cancel, "circular")
        gtk_widget_add_css_class(cancel, ChatGtkStyle.cancel)
        gtk_widget_set_valign(cancel, GTK_ALIGN_CENTER)
        gtk_widget_set_focus_on_click(cancel, 0)
        for part in [icon, texts, cancel] {
            gtk_box_append(widget.cast(to: GtkBox.self), part)
        }
        ChatGtkSignals.on(UnsafeMutableRawPointer(cancel), "clicked") { [weak self] in self?.onCancel() }
    }

    func show(_ task: ChatGtkComposer.Task?) {
        gtk_widget_set_visible(widget, task == nil ? 0 : 1)
        guard let task else {
            return
        }
        let (name, text, sign, end) = switch task {
        case .reply(let target): (target.title, target.excerpt, "mail-reply-sender-symbolic", "Cancel reply")
        case .edit: ("Editing message", "", "document-edit-symbolic", "Cancel editing")
        }
        gtk_image_set_from_icon_name(OpaquePointer(icon), sign)
        gtk_label_set_text(OpaquePointer(title), name)
        gtk_label_set_text(OpaquePointer(detail), text)
        gtk_widget_set_visible(detail, text.isEmpty ? 0 : 1)
        gtk_widget_set_tooltip_text(cancel, end)
        cancel.setAccessibleLabel(end)
    }
}
