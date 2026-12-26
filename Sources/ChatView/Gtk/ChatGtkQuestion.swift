// Sources/ChatView/Gtk/ChatGtkQuestion.swift
//
// Asks whether to go on with something that cannot be undone, in a dialog over the window. It is not a GtkAlertDialog: GTK 4.18
// uses the window of one after it is freed when Escape closes it, and has no button for what destroys something.

import CChatViewGtk

@MainActor
struct ChatGtkQuestion {
    typealias Widget = UnsafeMutablePointer<GtkWidget>

    let window: Widget
    let yes: Widget
    let no: Widget

    /// Runs `onYes` once when the user has chosen `action`. Return and Escape cancel, and the window over which it is takes it along.
    @discardableResult
    static func ask(_ question: String, action: String, over widget: Widget, onYes: @escaping @MainActor () -> Void) -> ChatGtkQuestion {
        let window = gtk_window_new()!
        let dialog = window.cast(to: GtkWindow.self)
        window.setRole(GTK_ACCESSIBLE_ROLE_ALERT_DIALOG)
        gtk_window_set_title(dialog, question)
        gtk_window_set_modal(dialog, 1)
        gtk_window_set_resizable(dialog, 0)
        gtk_window_set_destroy_with_parent(dialog, 1)
        gtk_window_set_transient_for(dialog, gtk_widget_get_ancestor(widget, gtk_window_get_type())?.cast(to: GtkWindow.self))
        // The question says it all.
        let bar = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 0)!
        gtk_widget_set_visible(bar, 0)
        gtk_window_set_titlebar(dialog, bar)

        let title = gtk_label_new(question)!
        gtk_widget_add_css_class(title, "title-4")
        gtk_label_set_wrap(OpaquePointer(title), 1)
        let no = gtk_button_new_with_label("Cancel")!
        let yes = gtk_button_new_with_label(action)!
        gtk_widget_add_css_class(yes, "destructive-action")
        let buttons = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 12)!
        gtk_box_set_homogeneous(buttons.cast(to: GtkBox.self), 1)
        for button in [no, yes] {
            gtk_widget_set_hexpand(button, 1)
            gtk_box_append(buttons.cast(to: GtkBox.self), button)
        }
        let content = gtk_box_new(GTK_ORIENTATION_VERTICAL, 24)!
        gtk_widget_add_css_class(content, ChatGtkStyle.question)
        gtk_box_append(content.cast(to: GtkBox.self), title)
        gtk_box_append(content.cast(to: GtkBox.self), buttons)
        gtk_window_set_child(dialog, content)

        ChatGtkSignals.on(UnsafeMutableRawPointer(no), "clicked") { gtk_window_destroy(dialog) }
        ChatGtkSignals.on(UnsafeMutableRawPointer(yes), "clicked") {
            // Destroying the window releases this closure.
            let act = onYes
            gtk_window_destroy(dialog)
            act()
        }
        let keys = gtk_event_controller_key_new()!
        ChatGtkSignals.onKey(UnsafeMutableRawPointer(keys)) { key, _ in
            guard key == guint(GDK_KEY_Escape) else {
                return false
            }
            gtk_window_destroy(dialog)
            return true
        }
        gtk_widget_add_controller(window, keys)
        gtk_window_set_focus(dialog, no)
        gtk_window_present(dialog)
        return ChatGtkQuestion(window: window, yes: yes, no: no)
    }
}
