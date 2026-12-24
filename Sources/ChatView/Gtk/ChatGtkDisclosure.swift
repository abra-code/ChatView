// Sources/ChatView/Gtk/ChatGtkDisclosure.swift
//
// A part of a row under a caption that folds it, a GtkExpander. What is folded is not built, so a long transcript of tool
// calls stays cheap.

import CChatViewGtk

@MainActor
final class ChatGtkDisclosure {
    let widget: UnsafeMutablePointer<GtkWidget>
    private let makeBody: @MainActor () -> UnsafeMutablePointer<GtkWidget>
    /// Told when it unfolds, before the layout that gives the body its room.
    var onOpen: @MainActor () -> Void = {}
    /// Told when it has folded and the body is gone.
    var onFold: @MainActor () -> Void = {}

    var isOpen: Bool {
        get { gtk_expander_get_expanded(OpaquePointer(widget)) != 0 }
        set { gtk_expander_set_expanded(OpaquePointer(widget), newValue ? 1 : 0) }
    }

    /// `makeBody` is called each time it unfolds.
    init(header: UnsafeMutablePointer<GtkWidget>, makeBody: @escaping @MainActor () -> UnsafeMutablePointer<GtkWidget>) {
        self.makeBody = makeBody
        widget = gtk_expander_new(nil)!
        gtk_widget_set_hexpand(header, 1)
        gtk_widget_set_margin_start(header, 4)
        gtk_expander_set_label_widget(OpaquePointer(widget), header)
        ChatGtkSignals.onNotify(UnsafeMutableRawPointer(widget), "expanded") { [weak self] in
            self?.toggled()
        }
        // Comes before the expander folds. A text in the body that has the keyboard goes with it, and GTK would give the
        // keyboard to the first message and scroll there.
        ChatGtkSignals.on(UnsafeMutableRawPointer(widget), "activate") { [weak self] in
            self?.keepFocus()
        }
    }

    /// Takes the keyboard from the body, before that or a part of it goes.
    func keepFocus() {
        if let body = gtk_expander_get_child(OpaquePointer(widget)), gtk_widget_get_focus_child(body) != nil {
            gtk_widget_grab_focus(widget)
        }
    }

    private func toggled() {
        guard isOpen else {
            gtk_expander_set_child(OpaquePointer(widget), nil)
            onFold()
            return
        }
        let body = makeBody()
        gtk_widget_set_margin_top(body, 6)
        gtk_expander_set_child(OpaquePointer(widget), body)
        onOpen()
    }
}
