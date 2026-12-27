// Sources/ChatView/Gtk/ChatGtkToolCard.swift
//
// The rows of an agent's work: a thought, and a tool call. Both are folded under a line of their own.

#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif
import CChatViewGtk
import DiffView
import RichText

private typealias Widget = UnsafeMutablePointer<GtkWidget>

/// A thought: "Thinking" or "Thoughts" over its Markdown, which is quieter than an answer.
@MainActor
final class ChatGtkThoughtCard {
    var widget: UnsafeMutablePointer<GtkWidget> { disclosure.widget }
    private(set) var disclosure: ChatGtkDisclosure!
    private let title: UnsafeMutablePointer<GtkWidget>
    private var thought: ChatMessage
    /// While it is unfolded.
    private(set) var markdown: ChatGtkMarkdown?
    /// What a search has found in it, folded or not.
    var found: ChatGtkFound? {
        didSet { markdown?.found = found }
    }

    init(_ thought: ChatMessage, look: ChatGtkRowLook, allowsLink: @escaping @MainActor (URL) -> Bool) {
        self.thought = thought
        title = ChatGtkStyle.label("", classes: [ChatGtkStyle.caption, ChatGtkStyle.secondary])
        disclosure = ChatGtkDisclosure(header: title) { [weak self] in
            let box = gtk_box_new(GTK_ORIENTATION_VERTICAL, 0)!
            gtk_widget_add_css_class(box, ChatGtkStyle.thought)
            if let self {
                let markdown = ChatGtkMarkdown(in: box.cast(to: GtkBox.self), look: look, allowsLink: allowsLink)
                markdown.found = found
                markdown.show(self.thought)
                self.markdown = markdown
            }
            return box
        }
        disclosure.onFold = { [weak self] in self?.markdown = nil }
        update(thought)
        disclosure.isOpen = look.opensThoughts
    }

    func update(_ new: ChatMessage) {
        thought = new
        let line = new.isStreaming ? "Thinking\u{2026}" : "Thoughts"
        gtk_label_set_text(OpaquePointer(title), line)
        // The expander is the button a screen reader reads. Without a name of its own it is named after all of its text.
        disclosure.widget.setAccessibleLabel(line)
        markdown?.show(new)
    }
}

/// A tool call: its kind, title and state in one line, over what went in and what came out.
@MainActor
final class ChatGtkToolCard {
    let widget: UnsafeMutablePointer<GtkWidget>
    /// Folds the details, once there are some.
    private(set) var disclosure: ChatGtkDisclosure?
    /// Told when the user unfolds it.
    var onOpen: @MainActor () -> Void = {}

    private let look: ChatGtkRowLook
    private let allowsLink: @MainActor (URL) -> Bool
    private var limits: ToolDetailLimits { request.isAtLength ? .asked : .preview }
    /// What permission requests have to do with the call.
    private(set) var request = Request()
    /// Told when it has unfolded or folded, whoever did it.
    var onToggle: @MainActor () -> Void = {}
    private var call: ToolCallModel
    private let header: UnsafeMutablePointer<GtkWidget>
    private let icon: UnsafeMutablePointer<GtkWidget>
    let title: UnsafeMutablePointer<GtkWidget>
    private var status: UnsafeMutablePointer<GtkWidget>?
    private var shownStatus: ToolCallModel.Status?
    private var hasOpenedForRequest = false
    /// It was unfolded when its details went, and is again when there are some.
    private var wasOpen = false
    private var isOpening = false
    private let pace = ChatGtkPace()

    /// What a search has found in its texts, folded or not.
    var found: [ChatSearchField: ChatGtkFound] = [:] {
        didSet {
            if found != oldValue {
                mark()
            }
        }
    }

    struct Request: Equatable {
        /// One is or was about it. It shows its title in full and its details at length.
        var isAtLength = false
        /// One waits for an answer.
        var isWaiting = false
    }

    /// One part of the details.
    private enum Part: Equatable {
        case markdown(String)
        case changes(path: String, old: String, new: String, lines: Int)
        case code(title: String, text: String)

        /// What RichText draws of it.
        @MainActor var document: RichTextDocument? {
            switch self {
            case .markdown(let text): ChatVisibleText.document(markdown: text)
            case .changes: nil
            case .code(_, let text): RichTextDocument(blocks: [.codeBlock(language: nil, code: text)])
            }
        }

        /// Whether the view of this part can take the other's text.
        func isLike(_ other: Part) -> Bool {
            switch (self, other) {
            case (.markdown, .markdown): true
            case (.changes(let path, _, _, _), .changes(let otherPath, _, _, _)): path == otherPath
            case (.code(let title, _), .code(let otherTitle, _)): title == otherTitle
            default: false
            }
        }
    }

    private struct ShownPart {
        var part: Part
        let widget: UnsafeMutablePointer<GtkWidget>
        var text: RichTextGtkView?
        var changes: DiffGtkView?

        /// Shows a part that `isLike` the one it has.
        @MainActor mutating func show(_ new: Part) {
            part = new
            if let document = new.document {
                text?.showInChat(document)
            } else if case .changes(_, let old, let new, let lines) = new {
                changes?.show(oldText: old, newText: new, maxRenderedLines: lines)
            }
        }
    }

    /// The box of the unfolded details, and what is in it.
    private var details: UnsafeMutablePointer<GtkBox>?
    private var shown: [ShownPart] = []

    init(_ call: ToolCallModel, look: ChatGtkRowLook, allowsLink: @escaping @MainActor (URL) -> Bool) {
        self.call = call
        self.look = look
        self.allowsLink = allowsLink
        widget = gtk_box_new(GTK_ORIENTATION_VERTICAL, 0)!
        header = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 6)!
        icon = gtk_image_new()!
        icon.setRole(GTK_ACCESSIBLE_ROLE_PRESENTATION)
        gtk_widget_add_css_class(icon, ChatGtkStyle.secondary)
        title = ChatGtkStyle.label("", classes: look.compactToolCalls ? [ChatGtkStyle.caption, ChatGtkStyle.secondary]
                                                         : [ChatGtkStyle.toolTitle])
        gtk_widget_set_hexpand(title, 1)
        if !look.compactToolCalls {
            gtk_widget_add_css_class(widget, ChatGtkStyle.tool)
        }
        gtk_box_append(header.cast(to: GtkBox.self), icon)
        gtk_box_append(header.cast(to: GtkBox.self), title)
        gtk_box_append(widget.cast(to: GtkBox.self), header)
        update(call)
    }

    func update(_ new: ToolCallModel) {
        call = new
        let name = ChatVisibleText.visible(new.title)
        gtk_image_set_from_icon_name(OpaquePointer(icon), Self.iconName(new.kind))
        gtk_label_set_ellipsize(OpaquePointer(title), request.isAtLength ? PANGO_ELLIPSIZE_NONE : PANGO_ELLIPSIZE_END)
        gtk_label_set_lines(OpaquePointer(title), request.isAtLength ? -1 : look.compactToolCalls ? 1 : 2)
        // GtkLabel counts the lines of each paragraph by itself, so a title of many lines would get them all.
        // A space for each of them, so that what is found stays in its place.
        let line = String(String.UnicodeScalarView(name.unicodeScalars.map { Character($0).isNewline ? " " : $0 }))
        gtk_label_set_text(OpaquePointer(title), request.isAtLength ? name : line)
        ChatGtkFoundLabel(label: title).mark(found[.title])
        showStatus(new.status)

        let hasDetail = new.hasDetail(showsDiff: look.showsDiffs)
        if hasDetail, disclosure == nil {
            addDisclosure()
            if wasOpen {
                open()
            }
        } else if !hasDetail {
            removeDisclosure()
        }
        guard let disclosure else {
            return
        }
        // What waits for an answer is on screen beside the question, and not folded under a title that names only the
        // tool. Once: the user may fold it.
        if request.isWaiting, !hasOpenedForRequest {
            hasOpenedForRequest = true
            open()
        }
        // A screen reader reads all of it before it says anything else.
        let spoken = line.count > Self.longestName ? line.prefix(Self.longestName) + "\u{2026}" : line
        disclosure.widget.setAccessibleLabel("\(spoken), \(Self.text(new.status))")
        guard disclosure.isOpen else {
            return
        }
        // An output can grow in many small steps. What the user is asked to allow shows at once.
        if !request.isWaiting, new.status == .pending || new.status == .inProgress {
            pace.run { [weak self] in self?.showDetails() }
        } else {
            pace.cancel()
            showDetails()
        }
    }

    func setRequest(_ new: Request) {
        guard new != request else {
            return
        }
        request = new
        if !new.isWaiting {
            hasOpenedForRequest = false
        }
        pace.reset()
        update(call)
    }

    var isOpen: Bool { disclosure?.isOpen ?? false }

    // MARK: - The line

    private static let longestName = 120

    /// Moves the line into an expander.
    private func addDisclosure() {
        g_object_ref(UnsafeMutableRawPointer(header))
        gtk_box_remove(widget.cast(to: GtkBox.self), header)
        let made = ChatGtkDisclosure(header: header) { [weak self] in
            let box = gtk_box_new(GTK_ORIENTATION_VERTICAL, 6)!
            if let self {
                details = box.cast(to: GtkBox.self)
                shown = []
                pace.reset()
                showDetails()
            }
            return box
        }
        g_object_unref(UnsafeMutableRawPointer(header))
        made.onOpen = { [weak self] in
            guard let self else {
                return
            }
            if !isOpening {
                onOpen()
            }
            onToggle()
        }
        made.onFold = { [weak self] in
            self?.details = nil
            self?.shown = []
            self?.onToggle()
        }
        gtk_box_append(widget.cast(to: GtkBox.self), made.widget)
        disclosure = made
    }

    /// Moves the line out of the expander, which has nothing to unfold any more.
    private func removeDisclosure() {
        guard let disclosure else {
            return
        }
        // GTK would give the keyboard to the first widget it finds. The transcript takes it, as when a row with it goes.
        if gtk_widget_get_focus_child(widget) != nil,
           let transcript = gtk_widget_get_ancestor(widget, gtk_scrolled_window_get_type()) {
            gtk_widget_grab_focus(transcript)
        }
        wasOpen = disclosure.isOpen
        pace.cancel()
        details = nil
        shown = []
        self.disclosure = nil
        g_object_ref(UnsafeMutableRawPointer(header))
        gtk_expander_set_label_widget(OpaquePointer(disclosure.widget), nil)
        gtk_box_remove(widget.cast(to: GtkBox.self), disclosure.widget)
        gtk_widget_set_margin_start(header, 0)
        gtk_box_append(widget.cast(to: GtkBox.self), header)
        g_object_unref(UnsafeMutableRawPointer(header))
    }

    /// Unfolds it, but not for the user: the place in the transcript is not kept for it.
    func open() {
        isOpening = true
        disclosure?.isOpen = true
        isOpening = false
    }

    private func showStatus(_ new: ToolCallModel.Status) {
        guard new != shownStatus else {
            return
        }
        shownStatus = new
        if let status {
            gtk_box_remove(header.cast(to: GtkBox.self), status)
        }
        let made = Self.sign(new)
        gtk_box_append(header.cast(to: GtkBox.self), made)
        status = made
    }

    /// The picture of a state, which says its name.
    static func sign(_ status: ToolCallModel.Status) -> UnsafeMutablePointer<GtkWidget> {
        let made: UnsafeMutablePointer<GtkWidget>
        switch status {
        case .pending:
            made = gtk_image_new_from_icon_name("document-open-recent-symbolic")!   // a clock
            gtk_widget_add_css_class(made, ChatGtkStyle.secondary)
        case .inProgress:
            made = gtk_spinner_new()!
            gtk_spinner_start(OpaquePointer(made))
        case .completed:
            made = gtk_image_new_from_icon_name("object-select-symbolic")!   // a check mark
            gtk_widget_add_css_class(made, ChatGtkStyle.success)
        case .failed:
            made = gtk_image_new_from_icon_name("dialog-error-symbolic")!
            gtk_widget_add_css_class(made, ChatGtkStyle.error)
        }
        made.setAccessibleLabel(text(status))
        return made
    }

    static func text(_ status: ToolCallModel.Status) -> String {
        switch status {
        case .pending: "Waiting"
        case .inProgress: "Running"
        case .completed: "Completed"
        case .failed: "Failed"
        }
    }

    static func iconName(_ kind: ToolCallModel.Kind) -> String {
        switch kind {
        case .read: "text-x-generic-symbolic"
        case .edit: "document-edit-symbolic"
        case .delete: "user-trash-symbolic"
        case .move: "folder-symbolic"
        case .search: "system-search-symbolic"
        case .execute: "utilities-terminal-symbolic"
        case .think: "dialog-question-symbolic"
        case .fetch: "network-workgroup-symbolic"
        case .other: "applications-engineering-symbolic"
        }
    }

    // MARK: - The details

    private var parts: [Part] {
        var parts: [Part] = []
        let body = ToolDetailText.body(of: call)
        if !body.isEmpty {
            parts.append(.markdown(ToolDetailText.capped(body, limit: limits.text)))
        }
        if look.showsDiffs, let diff = call.diff {
            parts.append(.changes(path: ChatVisibleText.visible(diff.path), old: ChatVisibleText.visible(diff.oldText ?? ""),
                                  new: ChatVisibleText.visible(diff.newText), lines: limits.diffLines))
        }
        for (title, text) in [("Input", call.rawInput), ("Output", call.rawOutput)] {
            if let text {
                parts.append(.code(title: title, text: ChatVisibleText.visible(ToolDetailText.capped(text, limit: limits.text))))
            }
        }
        return parts
    }

    /// Brings the unfolded details up to date. A part that is the same is left alone, with what is selected in it.
    private func showDetails() {
        guard let details else {
            return
        }
        for (index, part) in parts.enumerated() {
            if index < shown.count {
                if shown[index].part == part {
                    continue
                }
                if shown[index].part.isLike(part) {
                    shown[index].show(part)
                    continue
                }
                removeParts(from: index)
            }
            let made = make(part)
            gtk_box_append(details, made.widget)
            shown.append(made)
        }
        removeParts(from: parts.count)
        mark()
    }

    // MARK: - Find

    /// The details that a search looks at, by their field.
    var texts: [(field: ChatSearchField, view: RichTextGtkView)] {
        shown.compactMap { part in
            let field: ChatSearchField? = switch part.part {
            case .markdown: .body
            case .changes: nil
            case .code(let title, _): title == "Input" ? .input : .output
            }
            return field.flatMap { field in part.text.map { (field, $0) } }
        }
    }

    private func mark() {
        ChatGtkFoundLabel(label: title).mark(found[.title])
        for (field, view) in texts {
            view.mark(found[field])
        }
    }

    private func removeParts(from index: Int) {
        guard index < shown.count, let details else {
            return
        }
        disclosure?.keepFocus()
        for part in shown[index...] {
            gtk_box_remove(details, part.widget)
        }
        shown.removeSubrange(index...)
    }

    private func make(_ part: Part) -> ShownPart {
        let caption = [ChatGtkStyle.caption, ChatGtkStyle.secondary]
        switch part {
        case .markdown:
            let text = RichTextGtkView.inChat(part.document!, pictures: look.pictures, allowsLink: allowsLink)
            return ShownPart(part: part, widget: UnsafeMutablePointer<GtkWidget>(text.widget), text: text)
        case .changes(let path, let old, let new, let lines):
            let box = gtk_box_new(GTK_ORIENTATION_VERTICAL, 2)!
            gtk_box_append(box.cast(to: GtkBox.self), ChatGtkStyle.label(path, classes: caption + [ChatGtkStyle.code]))
            let changes = DiffGtkView(oldText: old, newText: new, maxRenderedLines: lines)
            gtk_box_append(box.cast(to: GtkBox.self), UnsafeMutablePointer<GtkWidget>(changes.widget))
            return ShownPart(part: part, widget: box, changes: changes)
        case .code(let title, _):
            let box = gtk_box_new(GTK_ORIENTATION_VERTICAL, 2)!
            gtk_box_append(box.cast(to: GtkBox.self), ChatGtkStyle.label(title, classes: caption))
            // No space below the block: that is the box's.
            let theme = RichTextTheme(blockSpacing: 2, syntaxHighlighting: false)
            let text = RichTextGtkView.inChat(part.document!, theme: theme, pictures: look.pictures, allowsLink: allowsLink)
            let code = UnsafeMutablePointer<GtkWidget>(text.widget)
            gtk_widget_add_css_class(code, ChatGtkStyle.caption)
            code.setAccessibleLabel(title)
            gtk_box_append(box.cast(to: GtkBox.self), code)
            return ShownPart(part: part, widget: box, text: text)
        }
    }
}
