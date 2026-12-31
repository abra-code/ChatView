// Sources/ChatView/Gtk/ChatGtkRows.swift
//
// The transcript's rows. A message is a tinted card with its role above it, its Markdown drawn by RichText in one text
// view that can be selected. A thought and a tool call are folded under a line of their own (ChatGtkToolCard.swift). A
// notice is a centered caption, an error a red one with an icon. A picture is under its role (ChatGtkPicture.swift). Every
// other kind is a caption that says what it is. In a chat between people, messages, pictures and files are bubbles instead
// (ChatGtkBubble.swift).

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
    var pictures = ChatPicturePolicy()
    var opensThoughts = false
    var compactToolCalls = false
    var showsDiffs = true
    /// A chat between people.
    var isDual = false
    var showsAvatars = false
    var showsDelivery = true

    init(_ configuration: ChatConfiguration) {
        showsRoleLabels = configuration.showRoleLabels
        pictures.remoteImages = configuration.remoteImages
        pictures.remoteAvatars = configuration.remoteAvatars
        opensThoughts = configuration.surfaces.thoughts != .collapsed
        compactToolCalls = configuration.surfaces.toolCalls == .collapsed
        showsDiffs = configuration.surfaces.diffs != .hidden
        isDual = configuration.alignment == .dual
        showsAvatars = configuration.showAvatars
        showsDelivery = configuration.showDeliveryStatus
        for role in [ChatRole.local, .agent, .remote, .system] {
            labels[role] = configuration.style(for: role).label
            tints[role] = configuration.style(for: role).tint
        }
    }
}

private extension ChatItem {
    var isError: Bool {
        if case .error = self { true } else { false }
    }
}

@MainActor
final class ChatGtkRow {
    typealias Widget = UnsafeMutablePointer<GtkWidget>

    let widget: Widget
    private(set) var entry: ChatGtkEntry
    /// What a search has found in its texts.
    var found: [ChatSearchField: ChatGtkFound] = [:] {
        didSet {
            if found != oldValue {
                mark()
            }
        }
    }
    var item: ChatItem { entry.item }
    /// Around the item in a chat between people.
    let placed: ChatGtkPlacedRow?

    private enum Content {
        case message(ChatGtkMessageCard)
        case thought(ChatGtkThoughtCard)
        case tool(ChatGtkToolCard)
        case picture(ChatGtkPictureRow)
        case bubble(ChatGtkBubble)
        case caption(UnsafeMutablePointer<GtkWidget>)   // its label
    }
    private let content: Content

    /// The card of a message.
    var card: ChatGtkMessageCard? {
        if case .message(let card) = content { card } else { nil }
    }

    var thoughtCard: ChatGtkThoughtCard? {
        if case .thought(let card) = content { card } else { nil }
    }

    var toolCard: ChatGtkToolCard? {
        if case .tool(let card) = content { card } else { nil }
    }

    /// The text of a row that is a caption.
    var label: Widget? {
        if case .caption(let label) = content { label } else { nil }
    }

    var picture: ChatGtkPicture? {
        switch content {
        case .picture(let row): row.picture
        case .bubble(let bubble): bubble.picture
        default: nil
        }
    }

    var bubble: ChatGtkBubble? {
        if case .bubble(let bubble) = content { bubble } else { nil }
    }

    /// Told when a folded part of it unfolds, before the layout that makes the row higher.
    var onOpen: @MainActor () -> Void = {} {
        didSet {
            thoughtCard?.disclosure.onOpen = onOpen
            toolCard?.onOpen = onOpen
        }
    }

    init(_ entry: ChatGtkEntry, look: ChatGtkRowLook, allowsLink: @escaping @MainActor (URL) -> Bool) {
        self.entry = entry
        let inner: Widget
        (content, inner) = Self.make(entry, look: look, allowsLink: allowsLink)
        guard let place = entry.place else {
            placed = nil
            widget = inner
            return
        }
        let row = ChatGtkPlacedRow(inner)
        row.show(place)
        placed = row
        widget = row.widget
    }

    private static func make(_ entry: ChatGtkEntry, look: ChatGtkRowLook, allowsLink: @escaping @MainActor (URL) -> Bool) -> (Content, Widget) {
        switch (entry.item, entry.place) {
        case (.message, let place?), (.image, let place?), (.file, let place?):
            let bubble = ChatGtkBubble(entry.item, place: place, look: look, allowsLink: allowsLink)
            return (.bubble(bubble), bubble.widget)
        case (.message(let message), nil):
            let card = ChatGtkMessageCard(message, look: look, allowsLink: allowsLink)
            return (.message(card), card.widget)
        case (.thought(let thought), _):
            let card = ChatGtkThoughtCard(thought, look: look, allowsLink: allowsLink)
            return (.thought(card), card.widget)
        case (.toolCall(let call), _):
            let card = ChatGtkToolCard(call, look: look, allowsLink: allowsLink)
            return (.tool(card), card.widget)
        case (.image(let image), nil):
            let row = ChatGtkPictureRow(image, look: look)
            return (.picture(row), row.widget)
        default:
            return makeCaption(entry.item)
        }
    }

    private static func makeCaption(_ item: ChatItem) -> (Content, Widget) {
        let label = gtk_label_new(caption(item))!
        gtk_label_set_wrap(OpaquePointer(label), 1)
        gtk_label_set_wrap_mode(OpaquePointer(label), PANGO_WRAP_WORD_CHAR)
        gtk_label_set_justify(OpaquePointer(label), GTK_JUSTIFY_CENTER)
        gtk_widget_add_css_class(label, ChatGtkStyle.caption)
        guard case .error = item else {
            gtk_widget_add_css_class(label, ChatGtkStyle.secondary)
            return (.caption(label), label)
        }
        let widget = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 6)!
        gtk_widget_set_halign(widget, GTK_ALIGN_CENTER)
        gtk_widget_add_css_class(widget, ChatGtkStyle.error)
        let icon = gtk_image_new_from_icon_name("dialog-warning-symbolic")!
        // The icon and the color tell an error from a notice. This says it to those who see neither.
        icon.setAccessibleLabel("Error")
        gtk_box_append(widget.cast(to: GtkBox.self), icon)
        gtk_box_append(widget.cast(to: GtkBox.self), label)
        return (.caption(label), widget)
    }

    /// Takes the entry, and says no when it is of another kind and needs a row of its own.
    func update(_ entry: ChatGtkEntry) -> Bool {
        guard (entry.place == nil) == (placed == nil) else {
            return false
        }
        let new = entry.item
        switch content {
        case .bubble(let bubble):
            guard let place = entry.place, bubble.update(new, place: place) else {
                return false
            }
        case .message(let card):
            guard case .message(let message) = new, card.update(message) else {
                return false
            }
        case .thought(let card):
            guard case .thought(let thought) = new else {
                return false
            }
            card.update(thought)
        case .tool(let card):
            guard case .toolCall(let call) = new else {
                return false
            }
            card.update(call)
        case .picture(let row):
            guard case .image(let image) = new, row.update(image) else {
                return false
            }
        case .caption(let label):
            // An error has an icon beside its label.
            guard let text = Self.caption(new), new.isError == item.isError else {
                return false
            }
            gtk_label_set_text(OpaquePointer(label), text)
            markCaption(label, new)
        }
        if let place = entry.place {
            placed?.show(place)
        }
        self.entry = entry
        return true
    }

    // MARK: - Find

    private func mark() {
        switch content {
        case .message(let card): card.markdown.found = found[.body]
        case .thought(let card): card.found = found[.body]
        case .tool(let card): card.found = found
        case .picture: break
        case .bubble(let bubble):
            bubble.found = found[.body]
            bubble.file?.found = found[.fileName]
        case .caption(let label): markCaption(label, item)
        }
    }

    private func markCaption(_ label: Widget, _ item: ChatItem) {
        let place = Self.foundLabel(label, item)
        place.label.mark(found[place.field])
    }

    private static func foundLabel(_ label: Widget, _ item: ChatItem) -> (label: ChatGtkFoundLabel, field: ChatSearchField) {
        if case .file = item {
            return (ChatGtkFoundLabel(label: label, offset: fileTitle.unicodeScalars.count), .fileName)
        }
        return (ChatGtkFoundLabel(label: label), .caption)
    }

    /// Unfolds the part that has the match the reader is on.
    func openFound(in field: ChatSearchField) {
        switch content {
        case .thought(let card): card.disclosure.isOpen = true
        case .tool(let card) where field != .title: card.open()
        default: break
        }
    }

    /// Where the match is that the reader is on. The top of the row, when its text is not drawn.
    func place(of field: ChatSearchField) -> ChatGtkFoundPlace {
        guard let range = found[field]?.currentRange else {
            return ChatGtkFoundPlace(widget: widget, top: 0, height: 1)
        }
        let text: RichTextGtkView? = switch content {
        case .message(let card): card.body
        case .thought(let card): card.markdown?.body
        case .tool(let card): card.texts.first { $0.field == field }?.view
        case .bubble(let bubble): field == .body ? bubble.markdown?.body : nil
        case .picture, .caption: nil
        }
        if let text {
            return text.place(of: range)
        }
        switch content {
        case .tool(let card) where field == .title: return ChatGtkFoundLabel(label: card.title).place(of: range)
        case .caption(let label): return Self.foundLabel(label, item).label.place(of: range)
        default: return ChatGtkFoundPlace(widget: widget, top: 0, height: 1)
        }
    }

    private static let fileTitle = "File: "

    /// The text of a row that is a caption. None for one that has a card.
    static func caption(_ item: ChatItem) -> String? {
        switch item {
        case .message, .thought, .toolCall, .image:
            return nil
        case .system(_, let text), .error(_, let text):
            return text
        case .sessionEvent(let event):
            return SessionEventText.displayedLines(event).joined
        case .memberEvent(let event):
            return MemberEventText.caption(event)
        case .callEvent(let event):
            return CallEventText.caption(event)
        case .file(let file):
            return fileTitle + file.name
        }
    }
}

/// The column of a role's row: its label, when labels are shown, over a tinted card.
@MainActor
struct ChatGtkRoleCard {
    let widget: UnsafeMutablePointer<GtkWidget>
    let card: UnsafeMutablePointer<GtkBox>

    /// The role alone, with nothing under it yet.
    static func column(_ role: ChatRole, look: ChatGtkRowLook) -> UnsafeMutablePointer<GtkWidget> {
        let widget = gtk_box_new(GTK_ORIENTATION_VERTICAL, 6)!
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
        return widget
    }

    init(_ role: ChatRole, look: ChatGtkRowLook) {
        widget = Self.column(role, look: look)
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
    private let role: ChatRole
    let markdown: ChatGtkMarkdown

    /// The Markdown, once there is some.
    var body: RichTextGtkView? { markdown.body }
    var shownText: String? { markdown.shownText }

    init(_ message: ChatMessage, look: ChatGtkRowLook, allowsLink: @escaping @MainActor (URL) -> Bool) {
        role = message.role
        let row = ChatGtkRoleCard(role, look: look)
        widget = row.widget
        markdown = ChatGtkMarkdown(in: row.card, look: look, allowsLink: allowsLink)
        markdown.show(message)
    }

    /// Takes the message, and says no when it is another role's.
    func update(_ message: ChatMessage) -> Bool {
        guard message.role == role else {
            return false
        }
        markdown.show(message)
        return true
    }
}
