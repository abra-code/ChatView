// Sources/ChatView/Gtk/ChatGtkPlanPanel.swift
//
// The plan of an agent, over the transcript: what it is going to do, how far each step is, and in the caption how many are
// done. The agent sends the whole plan each time. As PlanPanel in the SwiftUI view, except that a long plan scrolls: it
// would leave no room for the conversation.

import CChatViewGtk

@MainActor
final class ChatGtkPlanPanel {
    typealias Widget = UnsafeMutablePointer<GtkWidget>

    let widget: Widget
    private(set) var disclosure: ChatGtkDisclosure!
    /// While it is unfolded.
    private(set) var list: ChatGtkBoundedHeight?

    /// The height the steps may take.
    var limit: Int32 {
        didSet {
            list?.limit = limit
        }
    }

    private let caption: Widget
    private var entries: [PlanEntry] = []
    private var rows: [(entry: PlanEntry, widget: Widget)] = []
    /// Has the rows, while it is unfolded.
    private var column: Widget?

    init(isOpen: Bool, limit: Int32) {
        self.limit = limit
        widget = gtk_box_new(GTK_ORIENTATION_VERTICAL, 0)!
        gtk_widget_add_css_class(widget, ChatGtkStyle.plan)
        let header = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 6)!
        for name in [ChatGtkStyle.caption, ChatGtkStyle.secondary] {
            gtk_widget_add_css_class(header, name)
        }
        let icon = gtk_image_new_from_icon_name(Self.iconName)!
        icon.setRole(GTK_ACCESSIBLE_ROLE_PRESENTATION)
        gtk_box_append(header.cast(to: GtkBox.self), icon)
        caption = ChatGtkStyle.label("", classes: [])
        gtk_box_append(header.cast(to: GtkBox.self), caption)
        disclosure = ChatGtkDisclosure(header: header) { [weak self] in
            // The list can have the keyboard itself, and gives it back as a part of the body.
            let body = gtk_box_new(GTK_ORIENTATION_VERTICAL, 0)!
            if let self {
                gtk_box_append(body.cast(to: GtkBox.self), makeList())
            }
            return body
        }
        disclosure.onFold = { [weak self] in
            self?.list = nil
            self?.column = nil
            self?.rows = []
        }
        gtk_box_append(widget.cast(to: GtkBox.self), disclosure.widget)
        disclosure.isOpen = isOpen
    }

    static let iconName = "view-list-symbolic"

    /// Whether the keyboard is in it.
    var hasFocus: Bool {
        gtk_widget_get_focus_child(widget) != nil
    }

    func show(_ new: [PlanEntry]) {
        guard new != entries else {
            return
        }
        entries = new
        let text = ChatStatusText.plan(new)
        gtk_label_set_text(OpaquePointer(caption), text)
        disclosure.widget.setAccessibleLabel(text)
        showRows()
    }

    private func makeList() -> Widget {
        let column = gtk_box_new(GTK_ORIENTATION_VERTICAL, 4)!
        column.setRole(GTK_ACCESSIBLE_ROLE_LIST)
        self.column = column
        rows = []
        showRows()
        let list = ChatGtkBoundedHeight(column, name: "Plan")
        list.limit = limit
        self.list = list
        return list.widget
    }

    /// A step that is as it was keeps its row: its spinner would begin its turn again.
    private func showRows() {
        guard let column else {
            return
        }
        let box = column.cast(to: GtkBox.self)
        for (index, entry) in entries.enumerated() {
            guard index < rows.count else {
                let row = Self.row(entry)
                gtk_box_append(box, row)
                rows.append((entry, row))
                continue
            }
            if rows[index].entry != entry {
                let row = Self.row(entry)
                gtk_box_insert_child_after(box, row, rows[index].widget)
                gtk_box_remove(box, rows[index].widget)
                rows[index] = (entry, row)
            }
        }
        for row in rows[entries.count...] {
            gtk_box_remove(box, row.widget)
        }
        rows.removeSubrange(entries.count...)
    }

    private static func row(_ entry: PlanEntry) -> Widget {
        let row = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 6)!
        row.setRole(GTK_ACCESSIBLE_ROLE_LIST_ITEM)
        gtk_widget_add_css_class(row, ChatGtkStyle.caption)
        let status: ToolCallModel.Status = switch entry.status {
        case .pending: .pending
        case .inProgress: .inProgress
        case .completed: .completed
        }
        let sign: Widget
        if status == .pending {
            // An empty circle, which not every icon theme has.
            sign = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 0)!
            sign.setRole(GTK_ACCESSIBLE_ROLE_IMG)
            sign.setAccessibleLabel(ChatGtkToolCard.text(status))
            gtk_widget_add_css_class(sign, ChatGtkStyle.planPending)
        } else {
            sign = ChatGtkToolCard.sign(status)
        }
        gtk_widget_set_valign(sign, GTK_ALIGN_START)
        gtk_box_append(row.cast(to: GtkBox.self), sign)
        let text = ChatGtkStyle.label(entry.content, classes: entry.status == .completed ? [ChatGtkStyle.planDone] : [])
        gtk_widget_set_hexpand(text, 1)
        gtk_box_append(row.cast(to: GtkBox.self), text)
        row.setAccessibleLabel("\(entry.content), \(ChatGtkToolCard.text(status))")
        return row
    }
}
