// Sources/ChatView/Gtk/ChatGtkFileCard.swift
//
// A file or a voice message in a bubble: its name, its size or length, and its transfer, which can be ended, or tried again
// when it has failed. A voice message cannot be played yet, so it has no button for that.

import CChatViewGtk

@MainActor
final class ChatGtkFileCard {
    typealias Widget = UnsafeMutablePointer<GtkWidget>

    let widget: Widget
    let name: Widget
    let detail: Widget
    private(set) var progress: Widget?
    private(set) var cancel: Widget?
    private(set) var retry: Widget?

    var onCancel: @MainActor () -> Void = {}
    var onRetry: @MainActor () -> Void = {}
    /// Told of a part that goes, which can have the keyboard.
    var keepFocus: @MainActor (Widget) -> Void = { _ in }

    private let icon: Widget
    private var transfer: Widget?
    private var shownStatus: FileTransferStatus?
    /// What a search has found in the file's name.
    var found: ChatGtkFound? {
        didSet {
            if found != oldValue {
                mark()
            }
        }
    }
    /// The name is shown as it is, so the places in it are right.
    private var showsName = false

    init() {
        widget = gtk_box_new(GTK_ORIENTATION_VERTICAL, 4)!
        let line = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 8)!
        icon = gtk_image_new()!
        gtk_image_set_pixel_size(OpaquePointer(icon), 24)
        gtk_widget_add_css_class(icon, ChatGtkStyle.secondary)
        icon.setRole(GTK_ACCESSIBLE_ROLE_PRESENTATION)
        let texts = gtk_box_new(GTK_ORIENTATION_VERTICAL, 1)!
        gtk_widget_set_valign(texts, GTK_ALIGN_CENTER)
        name = gtk_label_new(nil)!
        gtk_label_set_xalign(OpaquePointer(name), 0)
        // The end of a file's name says what it is.
        gtk_label_set_ellipsize(OpaquePointer(name), PANGO_ELLIPSIZE_MIDDLE)
        gtk_label_set_single_line_mode(OpaquePointer(name), 1)
        gtk_widget_add_css_class(name, ChatGtkStyle.toolTitle)
        detail = ChatGtkStyle.label("", classes: [ChatGtkStyle.caption, ChatGtkStyle.secondary])
        gtk_box_append(texts.cast(to: GtkBox.self), name)
        gtk_box_append(texts.cast(to: GtkBox.self), detail)
        gtk_box_append(line.cast(to: GtkBox.self), icon)
        gtk_box_append(line.cast(to: GtkBox.self), texts)
        gtk_box_append(widget.cast(to: GtkBox.self), line)
    }

    func show(_ file: ChatFile) {
        let isVoice = file.kind == .voice
        gtk_image_set_from_icon_name(OpaquePointer(icon), isVoice ? "audio-input-microphone-symbolic" : "text-x-generic-symbolic")
        // A voice message is a recording. The name of its file says nothing.
        gtk_label_set_text(OpaquePointer(name), isVoice ? "Voice message" : ChatVisibleText.visible(file.name))
        showsName = !isVoice && ChatVisibleText.visible(file.name) == file.name
        mark()
        gtk_widget_set_tooltip_text(name, isVoice ? nil : ChatVisibleText.visible(file.name))
        let text = ChatDualText.fileDetail(file)
        gtk_label_set_text(OpaquePointer(detail), text)
        gtk_widget_set_visible(detail, text.isEmpty ? 0 : 1)
        // The buttons stay while the numbers change.
        if file.transferStatus != shownStatus {
            shownStatus = file.transferStatus
            showTransfer(file.transferStatus)
        }
        if let progress {
            gtk_progress_bar_set_fraction(OpaquePointer(progress), ChatDualText.transferred(file))
        }
    }

    private func mark() {
        ChatGtkFoundLabel(label: name).mark(showsName ? found : nil)
    }

    private func showTransfer(_ status: FileTransferStatus) {
        if let transfer {
            keepFocus(transfer)
            gtk_box_remove(widget.cast(to: GtkBox.self), transfer)
        }
        (transfer, progress, cancel, retry) = (nil, nil, nil, nil)
        switch status {
        case .transferring:
            let line = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 8)!
            let bar = gtk_progress_bar_new()!
            gtk_widget_set_hexpand(bar, 1)
            gtk_widget_set_valign(bar, GTK_ALIGN_CENTER)
            bar.setAccessibleLabel("Transferred")
            let button = gtk_button_new_from_icon_name("window-close-symbolic")!
            gtk_button_set_has_frame(button.cast(to: GtkButton.self), 0)
            gtk_widget_add_css_class(button, "circular")
            gtk_widget_add_css_class(button, ChatGtkStyle.cancel)
            gtk_widget_set_valign(button, GTK_ALIGN_CENTER)
            gtk_widget_set_focus_on_click(button, 0)
            gtk_widget_set_tooltip_text(button, "Cancel")
            button.setAccessibleLabel("Cancel")
            ChatGtkSignals.on(UnsafeMutableRawPointer(button), "clicked") { [weak self] in self?.onCancel() }
            gtk_box_append(line.cast(to: GtkBox.self), bar)
            gtk_box_append(line.cast(to: GtkBox.self), button)
            (transfer, progress, cancel) = (line, bar, button)
        case .failed:
            let line = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 0)!
            gtk_widget_add_css_class(line, ChatGtkStyle.caption)
            let button = ChatGtkRetry.button(ChatDualText.transferFailed(action: "click")) { [weak self] in self?.onRetry() }
            gtk_box_append(line.cast(to: GtkBox.self), button)
            (transfer, retry) = (line, button)
        case .pending, .completed, .cancelled:
            return
        }
        if let transfer {
            gtk_box_append(widget.cast(to: GtkBox.self), transfer)
        }
    }
}
