// Sources/ChatView/Gtk/ChatGtkMarkdown.swift
//
// Markdown in a row, drawn by RichText.

#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif
import CChatViewGtk
import RichText

/// The Markdown of a message or a thought, which can grow while it is shown.
@MainActor
final class ChatGtkMarkdown {
    private let box: UnsafeMutablePointer<GtkBox>
    private let pictures: ChatPicturePolicy
    private let allowsLink: @MainActor (URL) -> Bool
    /// The text, once there is some.
    private(set) var body: RichTextGtkView?
    /// Stands for a text of which nothing has come yet, so its place has a height.
    private var ellipsis: UnsafeMutablePointer<GtkWidget>?
    private(set) var shownText: String?
    /// What a search has found in it.
    var found: ChatGtkFound? {
        didSet {
            if found != oldValue {
                body?.mark(found)
            }
        }
    }
    private let pace = ChatGtkPace()

    /// Puts what it shows into `box`.
    init(in box: UnsafeMutablePointer<GtkBox>, look: ChatGtkRowLook, allowsLink: @escaping @MainActor (URL) -> Bool) {
        self.box = box
        pictures = look.pictures
        self.allowsLink = allowsLink
    }

    func show(_ message: ChatMessage) {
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
    }

    /// Shows a text that is all there.
    func show(_ text: String) {
        pace.cancel()
        if text != shownText {
            showText(text)
        }
    }

    /// Takes what it shows out of the box.
    func remove() {
        pace.cancel()
        for widget in [body.map { UnsafeMutablePointer<GtkWidget>($0.widget) }, ellipsis] {
            if let widget {
                gtk_box_remove(box, widget)
            }
        }
        (body, ellipsis, shownText) = (nil, nil, nil)
    }

    private func showEllipsis() {
        // A restore can bring the message back with no text yet.
        if let body {
            gtk_box_remove(box, UnsafeMutablePointer<GtkWidget>(body.widget))
            self.body = nil
            shownText = nil
        }
        guard ellipsis == nil else {
            return
        }
        let label = gtk_label_new("\u{2026}")!
        gtk_label_set_xalign(OpaquePointer(label), 0)
        gtk_widget_add_css_class(label, ChatGtkStyle.secondary)
        gtk_box_append(box, label)
        ellipsis = label
    }

    private func showText(_ markdown: String) {
        shownText = markdown
        if let ellipsis {
            gtk_box_remove(box, ellipsis)
            self.ellipsis = nil
        }
        let document = RichTextDocument(markdown: markdown)
        if let body {
            body.showInChat(document)
            body.mark(found)
            return
        }
        let made = RichTextGtkView.inChat(document, pictures: pictures, allowsLink: allowsLink)
        gtk_box_append(box, UnsafeMutablePointer<GtkWidget>(made.widget))
        made.mark(found)
        body = made
    }
}

extension RichTextGtkView {
    /// A view that asks before it opens a link, and has no space below its last line.
    static func inChat(_ document: RichTextDocument, theme: RichTextTheme = .default,
                       pictures: ChatPicturePolicy,
                       allowsLink: @escaping @MainActor (URL) -> Bool) -> RichTextGtkView {
        let made = RichTextGtkView(document: document, theme: theme, remoteImages: pictures.remoteImages.richText,
                                   remoteImageRule: { pictures.remoteMode(for: $0) },
                                   localImages: { pictures.mode(for: $0) })
        let open = made.openLink
        made.openLink = { url, view in
            if allowsLink(url) {
                open(url, view)
            }
        }
        gtk_widget_set_hexpand(UnsafeMutablePointer<GtkWidget>(made.widget), 1)
        made.dropLastSpace()
        return made
    }

    func showInChat(_ document: RichTextDocument) {
        self.document = document
        dropLastSpace()
    }

    /// RichText puts the space between two blocks below the first of them, and so also below the last block of all,
    /// where the card has its own padding.
    private func dropLastSpace() {
        switch document.blocks.last {
        case .paragraph, .heading, .list:
            break
        default:
            // The others have no such space, or draw something in it.
            return
        }
        let buffer = gtk_text_view_get_buffer(UnsafeMutableRawPointer(widget).assumingMemoryBound(to: GtkTextView.self))!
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
