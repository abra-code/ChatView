// Sources/ChatView/Gtk/ChatGtkReactions.swift
//
// What stands on and in a bubble for others' answers to it: the reactions at its upper outer corner, and the quote of the
// message that it replies to.

import CChatViewGtk

/// A chip for each emoji, with how many have sent it. A click adds the user's own or takes it back.
@MainActor
final class ChatGtkReactions {
    typealias Widget = UnsafeMutablePointer<GtkWidget>

    struct Chip {
        let emoji: String
        let button: Widget
        let count: Widget
    }

    let widget: Widget
    private(set) var chips: [Chip] = []

    var onToggle: @MainActor (String) -> Void = { _ in }
    /// Told of a chip that goes, which can have the keyboard.
    var keepFocus: @MainActor (Widget) -> Void = { _ in }

    init() {
        widget = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 0)!
        gtk_widget_set_layout_manager(widget, ChatGtkFlowLayout.make())
        gtk_widget_add_css_class(widget, ChatGtkStyle.reactions)
        widget.setRole(GTK_ACCESSIBLE_ROLE_GROUP)
        widget.setAccessibleLabel("Reactions")
    }

    /// A chip that stays keeps its button, and the keyboard with it.
    func show(_ reactions: [Reaction]) {
        var left = chips
        var seen = Set<String>()
        chips = reactions.filter { seen.insert($0.emoji).inserted }.map { reaction in
            let known = left.firstIndex { $0.emoji == reaction.emoji }.map { left.remove(at: $0) }
            let chip = known ?? chip(reaction.emoji)
            gtk_label_set_text(OpaquePointer(chip.count), "\(reaction.count)")
            gtk_widget_set_visible(chip.count, reaction.count > 1 ? 1 : 0)
            if reaction.mine {
                gtk_widget_add_css_class(chip.button, ChatGtkStyle.ownReaction)
            } else {
                gtk_widget_remove_css_class(chip.button, ChatGtkStyle.ownReaction)
            }
            chip.button.setAccessibleLabel("\(reaction.emoji) \(reaction.count)" + (reaction.mine ? ", also yours" : ""))
            return chip
        }
        for chip in left {
            keepFocus(chip.button)
            gtk_box_remove(widget.cast(to: GtkBox.self), chip.button)
        }
        var previous: Widget?
        for chip in chips {
            if gtk_widget_get_parent(chip.button) == nil {
                gtk_box_append(widget.cast(to: GtkBox.self), chip.button)
            }
            if gtk_widget_get_prev_sibling(chip.button) != previous {
                gtk_box_reorder_child_after(widget.cast(to: GtkBox.self), chip.button, previous)
            }
            previous = chip.button
        }
    }

    private func chip(_ emoji: String) -> Chip {
        let content = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 3)!
        let count = gtk_label_new(nil)!
        gtk_box_append(content.cast(to: GtkBox.self), gtk_label_new(ChatVisibleText.visible(emoji)))
        gtk_box_append(content.cast(to: GtkBox.self), count)
        let button = gtk_button_new()!
        gtk_button_set_child(button.cast(to: GtkButton.self), content)
        gtk_widget_set_focus_on_click(button, 0)
        ChatGtkSignals.on(UnsafeMutableRawPointer(button), "clicked") { [weak self] in self?.onToggle(emoji) }
        return Chip(emoji: emoji, button: button, count: count)
    }
}

/// Children side by side, in as many lines as they need.
@MainActor
private enum ChatGtkFlowLayout {
    private typealias Widget = UnsafeMutablePointer<GtkWidget>
    private static let gap: Int32 = 4

    static func make() -> UnsafeMutablePointer<GtkLayoutManager> {
        gtk_custom_layout_new({ _ in GTK_SIZE_REQUEST_HEIGHT_FOR_WIDTH }, { widget, orientation, width, minimum, natural, _, _ in
            nonisolated(unsafe) let widget = widget
            let size = MainActor.assumeIsolated { ChatGtkFlowLayout.measure(widget!, orientation, width) }
            minimum?.pointee = size.minimum
            natural?.pointee = size.natural
        }, { widget, width, _, _ in
            nonisolated(unsafe) let widget = widget
            MainActor.assumeIsolated { _ = ChatGtkFlowLayout.place(widget!, width, isReal: true) }
        })!
    }

    private static func size(_ child: Widget) -> (width: Int32, height: Int32) {
        var (width, height): (Int32, Int32) = (0, 0)
        gtk_widget_measure(child, GTK_ORIENTATION_HORIZONTAL, -1, nil, &width, nil, nil)
        gtk_widget_measure(child, GTK_ORIENTATION_VERTICAL, width, nil, &height, nil, nil)
        return (width, height)
    }

    private static func measure(_ widget: Widget, _ orientation: GtkOrientation, _ width: Int32) -> (minimum: Int32, natural: Int32) {
        if orientation == GTK_ORIENTATION_VERTICAL {
            let height = place(widget, width < 0 ? .max : width, isReal: false)
            return (height, height)
        }
        var (widest, all): (Int32, Int32) = (0, -gap)
        var child = gtk_widget_get_first_child(widget)
        while let current = child {
            let own = size(current).width
            widest = max(widest, own)
            all += own + gap
            child = gtk_widget_get_next_sibling(current)
        }
        return (widest, max(widest, all))
    }

    /// Says how high the lines are.
    private static func place(_ widget: Widget, _ width: Int32, isReal: Bool) -> Int32 {
        let isMirrored = gtk_widget_get_direction(widget) == GTK_TEXT_DIR_RTL
        var (x, y, line): (Int32, Int32, Int32) = (0, 0, 0)
        var child = gtk_widget_get_first_child(widget)
        while let current = child {
            let own = size(current)
            if x > 0, own.width > width - x {
                (x, y, line) = (0, y + line + gap, 0)
            }
            if isReal {
                var place = GtkAllocation(x: isMirrored ? width - x - own.width : x, y: y, width: own.width, height: own.height)
                gtk_widget_size_allocate(current, &place, -1)
            }
            x += own.width + gap
            line = max(line, own.height)
            child = gtk_widget_get_next_sibling(current)
        }
        return y + line
    }
}

/// The message that one replies to, in short. A click goes to it.
@MainActor
final class ChatGtkQuote {
    let widget: UnsafeMutablePointer<GtkWidget>
    let reply: ReplyRef

    init(_ reply: ReplyRef, _ onOpen: @escaping @MainActor (String) -> Void) {
        self.reply = reply
        widget = gtk_button_new()!
        gtk_button_set_has_frame(widget.cast(to: GtkButton.self), 0)
        gtk_widget_set_focus_on_click(widget, 0)
        gtk_widget_add_css_class(widget, ChatGtkStyle.quote)
        let texts = gtk_box_new(GTK_ORIENTATION_VERTICAL, 1)!
        if let sender = reply.senderName, !sender.isEmpty {
            let name = gtk_label_new(sender)!
            gtk_label_set_xalign(OpaquePointer(name), 0)
            gtk_label_set_ellipsize(OpaquePointer(name), PANGO_ELLIPSIZE_END)
            gtk_widget_add_css_class(name, ChatGtkStyle.quoteSender)
            gtk_box_append(texts.cast(to: GtkBox.self), name)
        }
        let excerpt = ChatGtkStyle.label(reply.excerpt, classes: [])
        gtk_label_set_ellipsize(OpaquePointer(excerpt), PANGO_ELLIPSIZE_END)
        gtk_label_set_lines(OpaquePointer(excerpt), 2)
        gtk_box_append(texts.cast(to: GtkBox.self), excerpt)
        gtk_button_set_child(widget.cast(to: GtkButton.self), texts)
        widget.setAccessibleDescription("Go to this message")
        ChatGtkSignals.on(UnsafeMutableRawPointer(widget), "clicked") { onOpen(reply.itemID) }
    }
}
