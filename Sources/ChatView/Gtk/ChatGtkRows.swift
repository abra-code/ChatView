// Sources/ChatView/Gtk/ChatGtkRows.swift
//
// The transcript's rows. A message is a tinted card with its role above it, its Markdown drawn by RichText in one text
// view that can be selected. A notice is a centered caption, an error a red one with an icon. Every other kind is a
// caption that says what it is.

#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif
import CChatViewGtk
import RichText

/// What of the configuration the rows draw.
struct ChatGtkRowLook: Equatable {
    var showsRoleLabels = false
    /// The label and the tint token of each role.
    var labels: [ChatRole: String] = [:]
    var tints: [ChatRole: String] = [:]
    var remoteImages: ChatConfiguration.RemoteImages = .automatic

    init(_ configuration: ChatConfiguration) {
        showsRoleLabels = configuration.showRoleLabels
        remoteImages = configuration.remoteImages
        for role in [ChatRole.local, .agent, .remote, .system] {
            labels[role] = configuration.style(for: role).label
            tints[role] = configuration.style(for: role).tint
        }
    }
}

private extension ChatItem {
    var isMessage: Bool {
        if case .message = self { true } else { false }
    }

    var isError: Bool {
        if case .error = self { true } else { false }
    }
}

@MainActor
final class ChatGtkRow {
    let widget: UnsafeMutablePointer<GtkWidget>
    private(set) var item: ChatItem

    private enum Content {
        case message(ChatGtkMessageCard)
        case caption(UnsafeMutablePointer<GtkWidget>)   // its label
    }
    private let content: Content

    /// The card of a message.
    var card: ChatGtkMessageCard? {
        if case .message(let card) = content { card } else { nil }
    }

    init(_ item: ChatItem, look: ChatGtkRowLook, allowsLink: @escaping @MainActor (URL) -> Bool) {
        self.item = item
        if case .message(let message) = item {
            let card = ChatGtkMessageCard(message, look: look, allowsLink: allowsLink)
            widget = card.widget
            content = .message(card)
            return
        }
        let label = gtk_label_new(Self.caption(item))!
        gtk_label_set_wrap(OpaquePointer(label), 1)
        gtk_label_set_wrap_mode(OpaquePointer(label), PANGO_WRAP_WORD_CHAR)
        gtk_label_set_justify(OpaquePointer(label), GTK_JUSTIFY_CENTER)
        gtk_widget_add_css_class(label, ChatGtkStyle.caption)
        content = .caption(label)
        guard case .error = item else {
            gtk_widget_add_css_class(label, ChatGtkStyle.secondary)
            widget = label
            return
        }
        widget = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 6)!
        gtk_widget_set_halign(widget, GTK_ALIGN_CENTER)
        gtk_widget_add_css_class(widget, ChatGtkStyle.error)
        let icon = gtk_image_new_from_icon_name("dialog-warning-symbolic")!
        // The icon and the color tell an error from a notice. This says it to those who see neither.
        icon.setAccessibleLabel("Error")
        gtk_box_append(widget.cast(to: GtkBox.self), icon)
        gtk_box_append(widget.cast(to: GtkBox.self), label)
    }

    /// Takes the item, and says no when it is of another kind and needs a row of its own.
    func update(_ new: ChatItem) -> Bool {
        switch content {
        case .message(let card):
            guard case .message(let message) = new, card.update(message) else {
                return false
            }
        case .caption(let label):
            // An error has an icon beside its label.
            guard !new.isMessage, new.isError == item.isError else {
                return false
            }
            gtk_label_set_text(OpaquePointer(label), Self.caption(new))
        }
        item = new
        return true
    }

    /// The text of a row that is a caption.
    static func caption(_ item: ChatItem) -> String {
        switch item {
        case .message(let message):
            return message.text
        case .system(_, let text), .error(_, let text):
            return text
        case .sessionEvent(let event):
            return SessionEventText.displayedLines(event).joined
        case .memberEvent(let event):
            return MemberEventText.caption(event)
        case .callEvent(let event):
            return CallEventText.caption(event)
        case .thought(let thought):
            return thought.isStreaming ? "Thinking..." : "Thoughts"
        case .toolCall(let call):
            return "Tool: \(call.title)"
        case .image(let image):
            return "Image: \(ChatItemExcerpt.image(image) { $0 })"
        case .file(let file):
            return "File: \(file.name)"
        }
    }
}

/// The column of a role's row: its label, when labels are shown, over a tinted card.
@MainActor
struct ChatGtkRoleCard {
    let widget: UnsafeMutablePointer<GtkWidget>
    let card: UnsafeMutablePointer<GtkBox>

    init(_ role: ChatRole, look: ChatGtkRowLook) {
        widget = gtk_box_new(GTK_ORIENTATION_VERTICAL, 6)!
        widget.setRole(GTK_ACCESSIBLE_ROLE_ARTICLE)
        let label = look.labels[role] ?? ""
        if look.showsRoleLabels, !label.isEmpty {
            let title = gtk_label_new(label)!
            // The row has it as its name, and it would be read twice.
            title.setRole(GTK_ACCESSIBLE_ROLE_PRESENTATION)
            gtk_label_set_xalign(OpaquePointer(title), 0)
            gtk_widget_add_css_class(title, ChatGtkStyle.caption)
            gtk_widget_add_css_class(title, ChatGtkStyle.secondary)
            gtk_box_append(widget.cast(to: GtkBox.self), title)
        }
        if !label.isEmpty {
            // Who speaks, also where no label is shown.
            widget.setAccessibleLabel(label)
        }
        let cardWidget = gtk_box_new(GTK_ORIENTATION_VERTICAL, 0)!
        card = cardWidget.cast(to: GtkBox.self)
        gtk_widget_add_css_class(cardWidget, ChatGtkStyle.card)
        gtk_widget_add_css_class(cardWidget, ChatGtkStyle.tint(look.tints[role] ?? ""))
        gtk_box_append(widget.cast(to: GtkBox.self), cardWidget)
    }

    /// Stands for an answer of which nothing has come yet.
    static func waiting(look: ChatGtkRowLook) -> UnsafeMutablePointer<GtkWidget> {
        let row = ChatGtkRoleCard(.agent, look: look)
        gtk_widget_set_halign(UnsafeMutableRawPointer(row.card).assumingMemoryBound(to: GtkWidget.self), GTK_ALIGN_START)
        let spinner = gtk_spinner_new()!
        gtk_spinner_start(OpaquePointer(spinner))
        spinner.setAccessibleLabel("Waiting for an answer")
        gtk_box_append(row.card, spinner)
        return row.widget
    }
}

/// A message: its role, when labels are shown, over the card with the text.
@MainActor
final class ChatGtkMessageCard {
    let widget: UnsafeMutablePointer<GtkWidget>
    private let card: UnsafeMutablePointer<GtkBox>
    private let role: ChatRole
    private let remoteImages: RichTextRemoteImages
    private let allowsLink: @MainActor (URL) -> Bool
    /// The Markdown, once there is some.
    private(set) var body: RichTextGtkView?
    /// Stands in the card of an answer that has no text yet, so the card has a height.
    private var ellipsis: UnsafeMutablePointer<GtkWidget>?
    private(set) var shownText: String?
    private let pace = ChatGtkPace()

    init(_ message: ChatMessage, look: ChatGtkRowLook, allowsLink: @escaping @MainActor (URL) -> Bool) {
        role = message.role
        remoteImages = look.remoteImages.richText
        self.allowsLink = allowsLink
        let row = ChatGtkRoleCard(role, look: look)
        widget = row.widget
        card = row.card
        _ = update(message)
    }

    /// Takes the message, and says no when it is another role's.
    func update(_ message: ChatMessage) -> Bool {
        guard message.role == role else {
            return false
        }
        if message.text.isEmpty, message.isStreaming {
            // The first text after the dots does not wait.
            pace.reset()
            showEllipsis()
        } else if message.text == shownText {
            pace.cancel()
        } else if message.isStreaming {
            pace.run { [weak self] in
                self?.showText(message.text)
            }
        } else {
            // The last text of an answer never waits.
            pace.cancel()
            showText(message.text)
        }
        return true
    }

    private func showEllipsis() {
        // A restore can bring the message back with no text yet.
        if let body {
            gtk_box_remove(card, UnsafeMutablePointer<GtkWidget>(body.widget))
            self.body = nil
            shownText = nil
        }
        guard ellipsis == nil else {
            return
        }
        let label = gtk_label_new("\u{2026}")!
        gtk_label_set_xalign(OpaquePointer(label), 0)
        gtk_widget_add_css_class(label, ChatGtkStyle.secondary)
        gtk_box_append(card, label)
        ellipsis = label
    }

    private func showText(_ markdown: String) {
        shownText = markdown
        if let ellipsis {
            gtk_box_remove(card, ellipsis)
            self.ellipsis = nil
        }
        if let body {
            body.setMarkdown(markdown)
            dropLastSpace(body)
            return
        }
        let made = RichTextGtkView(markdown: markdown, remoteImages: remoteImages)
        let open = made.openLink
        made.openLink = { [allowsLink] url, view in
            if allowsLink(url) {
                open(url, view)
            }
        }
        let text = UnsafeMutablePointer<GtkWidget>(made.widget)
        gtk_widget_set_hexpand(text, 1)
        gtk_box_append(card, text)
        body = made
        dropLastSpace(made)
    }

    /// RichText puts the space between two blocks below the first of them, and so also below the last block of all,
    /// where the card has its own padding.
    private func dropLastSpace(_ view: RichTextGtkView) {
        switch view.document.blocks.last {
        case .paragraph, .heading, .list:
            break
        default:
            // The others have no such space, or draw something in it.
            return
        }
        let buffer = gtk_text_view_get_buffer(UnsafeMutableRawPointer(view.widget).assumingMemoryBound(to: GtkTextView.self))!
        let table = gtk_text_buffer_get_tag_table(buffer)!
        // One tag for the life of the buffer: a streamed answer comes here many times.
        let name = "chat-last-line"
        let tag: UnsafeMutablePointer<GtkTextTag>
        if let known = gtk_text_tag_table_lookup(table, name) {
            tag = known
        } else {
            tag = gtk_text_tag_new(name)
            var none = GValue()
            g_value_init(&none, GType(6 << G_TYPE_FUNDAMENTAL_SHIFT))   // G_TYPE_INT, a macro Swift does not import
            g_object_set_property(UnsafeMutableRawPointer(tag).assumingMemoryBound(to: GObject.self), "pixels-below-lines", &none)
            g_value_unset(&none)
            gtk_text_tag_table_add(table, tag)
            g_object_unref(UnsafeMutableRawPointer(tag))
        }
        // Above the tags RichText made since.
        gtk_text_tag_set_priority(tag, gtk_text_tag_table_get_size(table) - 1)
        var start = GtkTextIter()
        var end = GtkTextIter()
        gtk_text_buffer_get_bounds(buffer, &start, &end)
        gtk_text_buffer_remove_tag(buffer, tag, &start, &end)
        start = end
        gtk_text_iter_set_line_offset(&start, 0)
        gtk_text_buffer_apply_tag(buffer, tag, &start, &end)
    }
}
