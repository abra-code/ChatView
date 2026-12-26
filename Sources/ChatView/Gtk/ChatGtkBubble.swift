// Sources/ChatView/Gtk/ChatGtkBubble.swift
//
// The rows of a chat between people ("alignment": "dual"), as DualTranscriptRow in the SwiftUI view: what the user has sent
// at the trailing edge in the color of their role, what others have sent at the leading one with the name over the first
// of a run and the avatar and the time at its last, and all else in the middle.

import AsyncImageCache
import CChatViewGtk
import FoundationEssentials
import RichText

/// An item, and in a chat between people what stands around it.
struct ChatGtkEntry: Equatable {
    var item: ChatItem
    var place: ChatGtkPlace?
}

/// What stands around an item. It changes with the items before and after it.
struct ChatGtkPlace: Equatable {
    var isSelf = false
    var isFirstInRun = true
    var isLastInRun = true
    /// Over it, when a day begins with it.
    var day: String?
    var sender: String?
    /// The sender is shown over it.
    var showsSender = false
    var avatarURL: String?
    /// Under a message.
    var time: String?

    /// The entries of a conversation. What agents do has no place in one between people.
    static func entries(_ items: [ChatItem], _ participants: [Participant], _ configuration: ChatConfiguration) -> [ChatGtkEntry] {
        let senders = ChatSenders(participants, configuration)
        return DualRowContext.rows(items, senders).compactMap { row in
            var time: String?
            switch row.item {
            case .thought, .toolCall:
                return nil
            case .message(let message) where row.info.isLastInRun:
                time = ChatDualText.time(row.timestamp, isEdited: message.editedAt != nil, showsTime: configuration.showTimestamps)
            default:
                break
            }
            return ChatGtkEntry(item: row.item, place: ChatGtkPlace(
                isSelf: row.isSelf, isFirstInRun: row.info.isFirstInRun, isLastInRun: row.info.isLastInRun,
                day: row.info.startsNewDay ? row.timestamp.map(ChatDateFormat.daySeparator) : nil, sender: row.senderName,
                showsSender: !row.isSelf && row.info.isFirstInRun && senders.showsNames && row.senderName?.isEmpty == false,
                avatarURL: row.avatarURL, time: time))
        }
    }
}

/// The frame of a row: the day over it, and its distance from the row before.
@MainActor
final class ChatGtkPlacedRow {
    typealias Widget = UnsafeMutablePointer<GtkWidget>

    let widget: Widget
    private(set) var day: Widget?

    init(_ body: Widget) {
        widget = gtk_box_new(GTK_ORIENTATION_VERTICAL, 4)!
        gtk_box_append(widget.cast(to: GtkBox.self), body)
    }

    func show(_ place: ChatGtkPlace) {
        gtk_widget_set_margin_top(widget, place.isFirstInRun ? 8 : 4)
        guard let text = place.day else {
            if let day {
                gtk_box_remove(widget.cast(to: GtkBox.self), day)
                self.day = nil
            }
            return
        }
        let label = day ?? {
            let made = gtk_label_new(nil)!
            for name in [ChatGtkStyle.caption, ChatGtkStyle.secondary, ChatGtkStyle.day] {
                gtk_widget_add_css_class(made, name)
            }
            gtk_widget_set_halign(made, GTK_ALIGN_CENTER)
            gtk_box_prepend(widget.cast(to: GtkBox.self), made)
            day = made
            return made
        }()
        gtk_label_set_text(OpaquePointer(label), text)
    }
}

/// What somebody has sent: a bubble with a message or a picture.
@MainActor
final class ChatGtkBubble {
    typealias Widget = UnsafeMutablePointer<GtkWidget>

    let widget: Widget
    /// The text of a message is in it.
    let box: Widget
    private(set) var markdown: ChatGtkMarkdown?
    let picture: ChatGtkPicture?
    private(set) var name: Widget?
    private(set) var avatar: ChatGtkAvatar?
    private(set) var time: Widget?
    /// A text, or a button when the message has failed.
    private(set) var delivery: Widget?

    /// Gets the id of a message that is to be sent again.
    var onResend: @MainActor (String) -> Void = { _ in }

    private let look: ChatGtkRowLook
    private let allowsLink: @MainActor (URL) -> Bool
    private let isSelf: Bool
    private let role: ChatRole
    private let line: Widget
    private let avatarRoom: Widget?
    private var under: Widget?
    private var deleted: Widget?
    private var id = ""
    private var shownStatus: MessageStatus?

    static let avatarSize: Int32 = 28
    /// From the edge of the row to a bubble beside an avatar.
    static let gutter = avatarSize + 6
    /// What a bubble leaves free at the other side, however narrow the row is.
    static let otherSide: Int32 = 46

    init(_ item: ChatItem, place: ChatGtkPlace, look: ChatGtkRowLook, allowsLink: @escaping @MainActor (URL) -> Bool) {
        self.look = look
        self.allowsLink = allowsLink
        isSelf = place.isSelf
        role = Self.role(of: item)
        widget = gtk_box_new(GTK_ORIENTATION_VERTICAL, 2)!
        widget.setRole(GTK_ACCESSIBLE_ROLE_ARTICLE)
        line = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 0)!
        gtk_widget_set_layout_manager(line, ChatGtkBubbleLayout.make())
        if isSelf {
            gtk_widget_add_css_class(line, ChatGtkStyle.own)
        }
        if !isSelf, look.showsAvatars {
            let room = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 0)!
            gtk_box_append(line.cast(to: GtkBox.self), room)
            avatarRoom = room
        } else {
            avatarRoom = nil
        }
        if case .image(let image) = item {
            let picture = ChatGtkPicture(image.image, policy: look.pictures)
            box = picture.widget
            self.picture = picture
        } else {
            box = gtk_box_new(GTK_ORIENTATION_VERTICAL, 4)!
            gtk_widget_add_css_class(box, ChatGtkStyle.bubble)
            if isSelf {
                gtk_widget_add_css_class(box, ChatGtkStyle.tint(look.tints[role] ?? ""))
            }
            picture = nil
        }
        gtk_box_append(line.cast(to: GtkBox.self), box)
        gtk_box_append(widget.cast(to: GtkBox.self), line)
        _ = update(item, place: place)
    }

    private static func role(of item: ChatItem) -> ChatRole {
        switch item {
        case .message(let message): message.role
        case .image(let image): image.role
        case .file(let file): file.role
        default: .system
        }
    }

    /// Takes the item, and says no when it needs another bubble.
    func update(_ item: ChatItem, place: ChatGtkPlace) -> Bool {
        guard place.isSelf == isSelf, Self.role(of: item) == role else {
            return false
        }
        id = item.id
        var status: MessageStatus?
        switch item {
        case .message(let message) where picture == nil:
            show(message)
            // The status of the last message says nothing about one before it that has failed.
            if isSelf, look.showsDelivery, place.isLastInRun || message.status == .failed {
                status = message.status
            }
        case .image(let image) where picture?.image == image.image:
            break
        default:
            return false
        }
        showSender(place)
        showAvatar(place)
        showUnder(time: place.time, status)
        return true
    }

    // MARK: - The bubble

    private func show(_ message: ChatMessage) {
        guard message.deleted != true else {
            // The text can be selected, and so have the keyboard.
            if let body = markdown?.body {
                keepFocus(from: Widget(body.widget))
            }
            markdown?.remove()
            markdown = nil
            if deleted == nil {
                let label = ChatGtkStyle.label(ChatDualText.deleted, classes: [ChatGtkStyle.secondary, ChatGtkStyle.deleted])
                gtk_box_append(box.cast(to: GtkBox.self), label)
                deleted = label
            }
            return
        }
        if let deleted {
            gtk_box_remove(box.cast(to: GtkBox.self), deleted)
            self.deleted = nil
        }
        let markdown = markdown ?? ChatGtkMarkdown(in: box.cast(to: GtkBox.self), look: look, allowsLink: allowsLink)
        markdown.show(message)
        self.markdown = markdown
    }

    // MARK: - Around it

    private var indent: Int32 { avatarRoom == nil ? 0 : Self.gutter }

    private func showSender(_ place: ChatGtkPlace) {
        widget.setAccessibleLabel(place.sender ?? "")
        guard place.showsSender, let sender = place.sender else {
            if let name {
                gtk_box_remove(widget.cast(to: GtkBox.self), name)
                self.name = nil
            }
            return
        }
        let label = name ?? {
            let made = gtk_label_new(nil)!
            // The row has it as its name, and it would be read twice.
            made.setRole(GTK_ACCESSIBLE_ROLE_PRESENTATION)
            gtk_label_set_xalign(OpaquePointer(made), 0)
            gtk_label_set_ellipsize(OpaquePointer(made), PANGO_ELLIPSIZE_END)
            gtk_widget_set_margin_start(made, indent + 4)
            gtk_widget_add_css_class(made, ChatGtkStyle.caption)
            gtk_widget_add_css_class(made, ChatGtkStyle.secondary)
            gtk_box_prepend(widget.cast(to: GtkBox.self), made)
            name = made
            return made
        }()
        gtk_label_set_text(OpaquePointer(label), sender)
    }

    /// Beside the last of a run. The others keep the room for it.
    private func showAvatar(_ place: ChatGtkPlace) {
        guard let avatarRoom else {
            return
        }
        let wanted = place.isLastInRun ? ChatGtkAvatar.Subject(name: place.sender, url: place.avatarURL) : nil
        guard avatar?.subject != wanted else {
            return
        }
        if let avatar {
            gtk_box_remove(avatarRoom.cast(to: GtkBox.self), avatar.widget)
            self.avatar = nil
        }
        if let wanted {
            let made = ChatGtkAvatar(wanted, size: Self.avatarSize, policy: look.pictures)
            gtk_box_append(avatarRoom.cast(to: GtkBox.self), made.widget)
            avatar = made
        }
    }

    private func showUnder(time text: String?, _ status: MessageStatus?) {
        if text == nil, status == nil {
            if let under {
                keepFocus(from: under)
                gtk_box_remove(widget.cast(to: GtkBox.self), under)
                self.under = nil
                time = nil
                delivery = nil
                shownStatus = nil
            }
            return
        }
        let line = under ?? {
            let made = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 4)!
            gtk_widget_add_css_class(made, ChatGtkStyle.caption)
            gtk_widget_set_halign(made, isSelf ? GTK_ALIGN_END : GTK_ALIGN_START)
            gtk_widget_set_margin_start(made, indent + 4)
            gtk_widget_set_margin_end(made, 4)
            gtk_box_append(widget.cast(to: GtkBox.self), made)
            under = made
            return made
        }()
        let box = line.cast(to: GtkBox.self)
        if let text {
            let label = time ?? {
                let made = ChatGtkStyle.label("", classes: [ChatGtkStyle.secondary])
                gtk_box_prepend(box, made)
                time = made
                return made
            }()
            gtk_label_set_text(OpaquePointer(label), text)
        } else if let time {
            gtk_box_remove(box, time)
            self.time = nil
        }
        guard status != shownStatus else {
            return
        }
        shownStatus = status
        if let delivery {
            keepFocus(from: delivery)
            gtk_box_remove(box, delivery)
            self.delivery = nil
        }
        if let status {
            let made = self.status(status)
            gtk_box_append(box, made)
            delivery = made
        }
    }

    private func status(_ status: MessageStatus) -> Widget {
        let text = ChatDualText.delivery(status, action: "click")
        guard status == .failed else {
            return ChatGtkStyle.label(text, classes: [status == .read ? ChatGtkStyle.read : ChatGtkStyle.secondary])
        }
        let content = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 4)!
        let icon = gtk_image_new_from_icon_name("dialog-error-symbolic")!
        icon.setRole(GTK_ACCESSIBLE_ROLE_PRESENTATION)
        gtk_box_append(content.cast(to: GtkBox.self), icon)
        gtk_box_append(content.cast(to: GtkBox.self), ChatGtkStyle.label(text, classes: []))
        let button = gtk_button_new()!
        gtk_button_set_has_frame(button.cast(to: GtkButton.self), 0)
        gtk_button_set_child(button.cast(to: GtkButton.self), content)
        for name in [ChatGtkStyle.error, ChatGtkStyle.retry] {
            gtk_widget_add_css_class(button, name)
        }
        gtk_widget_set_focus_on_click(button, 0)
        ChatGtkSignals.on(UnsafeMutableRawPointer(button), "clicked") { [weak self] in
            if let self {
                onResend(id)
            }
        }
        return button
    }

    /// GTK would give the keyboard to the first widget it finds. The transcript takes it, as when a row with it goes.
    private func keepFocus(from part: Widget) {
        if gtk_widget_is_focus(part) != 0 || gtk_widget_get_focus_child(part) != nil,
           let transcript = gtk_widget_get_ancestor(widget, gtk_scrolled_window_get_type()) {
            gtk_widget_grab_focus(transcript)
        }
    }
}

/// The picture of a sender, or the initials while there is none. It shows only where pictures load at once: nobody would
/// click on so small a thing.
@MainActor
final class ChatGtkAvatar {
    struct Subject: Equatable {
        var name: String?
        var url: String?
    }

    let widget: UnsafeMutablePointer<GtkWidget>
    let subject: Subject
    private(set) var showsPicture = false

    init(_ subject: Subject, size: Int32, policy: ChatPicturePolicy) {
        self.subject = subject
        widget = gtk_overlay_new()!
        // The row says who it is.
        widget.setRole(GTK_ACCESSIBLE_ROLE_PRESENTATION)
        gtk_widget_set_size_request(widget, size, size)
        gtk_widget_set_overflow(widget, GTK_OVERFLOW_HIDDEN)
        gtk_widget_add_css_class(widget, ChatGtkStyle.avatar)
        gtk_widget_add_css_class(widget, ChatGtkStyle.disc(ChatDualText.discTint(subject.name)))
        let initials = gtk_label_new(ChatDualText.initials(subject.name))!
        initials.setRole(GTK_ACCESSIBLE_ROLE_PRESENTATION)
        gtk_overlay_set_child(OpaquePointer(widget), initials)
        guard let url = subject.url.flatMap({ URL(string: $0) }), RichTextURLPolicy.allowsImage(url), policy.showsAtOnce(url) else {
            return
        }
        let request = ImageRequest(url: url, targetWidth: Double(size) * 3)
        if let cached = ImageStore.shared.cachedImage(for: request) {
            show(cached)
            return
        }
        ImageStore.shared.load(request) { [weak self] loaded in
            // On the main thread, always after this call.
            MainActor.assumeIsolated {
                if let loaded {
                    self?.show(loaded)
                }
            }
        }
    }

    private func show(_ loaded: PlatformImage) {
        let picture = gtk_picture_new_for_paintable(loaded.texture)!
        picture.setRole(GTK_ACCESSIBLE_ROLE_PRESENTATION)
        gtk_picture_set_content_fit(OpaquePointer(picture), GTK_CONTENT_FIT_COVER)
        gtk_overlay_add_overlay(OpaquePointer(widget), picture)
        gtk_widget_set_visible(gtk_overlay_get_child(OpaquePointer(widget)), 0)
        showsPicture = true
    }
}

/// Places a bubble at its side of the row, as wide as its content and no wider than three quarters of the row, and the avatar
/// before it, at the lower edge. The avatar's room, when there is one, is the first child.
@MainActor
private enum ChatGtkBubbleLayout {
    static func make() -> UnsafeMutablePointer<GtkLayoutManager> {
        gtk_custom_layout_new({ _ in GTK_SIZE_REQUEST_HEIGHT_FOR_WIDTH }, { widget, orientation, width, minimum, natural, _, _ in
            // GTK measures on its main thread, the main actor's.
            nonisolated(unsafe) let widget = widget
            let size = MainActor.assumeIsolated { ChatGtkBubbleLayout.measure(widget!, orientation, width) }
            minimum?.pointee = size.minimum
            natural?.pointee = size.natural
        }, { widget, width, height, _ in
            nonisolated(unsafe) let widget = widget
            MainActor.assumeIsolated { ChatGtkBubbleLayout.allocate(widget!, width, height) }
        })!
    }

    private typealias Widget = UnsafeMutablePointer<GtkWidget>

    private static func parts(_ widget: Widget) -> (avatar: Widget?, bubble: Widget, gutter: Int32) {
        let first = gtk_widget_get_first_child(widget)!
        guard let second = gtk_widget_get_next_sibling(first) else {
            return (nil, first, 0)
        }
        return (first, second, ChatGtkBubble.gutter)
    }

    private static func size(_ child: Widget, _ orientation: GtkOrientation, _ other: Int32) -> (minimum: Int32, natural: Int32) {
        var minimum: Int32 = 0
        var natural: Int32 = 0
        gtk_widget_measure(child, orientation, other, &minimum, &natural, nil, nil)
        return (minimum, natural)
    }

    private static func bubbleWidth(_ bubble: Widget, gutter: Int32, in width: Int32) -> Int32 {
        let own = size(bubble, GTK_ORIENTATION_HORIZONTAL, -1)
        let most = min(max(120, width * 3 / 4), width - gutter - ChatGtkBubble.otherSide)
        return max(own.minimum, min(own.natural, most))
    }

    private static func measure(_ widget: Widget, _ orientation: GtkOrientation, _ width: Int32) -> (minimum: Int32, natural: Int32) {
        let (avatar, bubble, gutter) = parts(widget)
        let own = size(bubble, GTK_ORIENTATION_HORIZONTAL, -1)
        guard orientation == GTK_ORIENTATION_VERTICAL else {
            return (own.minimum + gutter, own.natural + gutter)
        }
        let height = size(bubble, GTK_ORIENTATION_VERTICAL, width < 0 ? own.natural : bubbleWidth(bubble, gutter: gutter, in: width)).natural
        let avatarHeight = avatar.map { size($0, GTK_ORIENTATION_VERTICAL, -1).natural } ?? 0
        return (max(height, avatarHeight), max(height, avatarHeight))
    }

    private static func allocate(_ widget: Widget, _ width: Int32, _ height: Int32) {
        let (avatar, bubble, gutter) = parts(widget)
        let own = bubbleWidth(bubble, gutter: gutter, in: width)
        let isOnTheRight = (gtk_widget_has_css_class(widget, ChatGtkStyle.own) != 0) != (gtk_widget_get_direction(widget) == GTK_TEXT_DIR_RTL)
        let bubbleHeight = min(height, size(bubble, GTK_ORIENTATION_VERTICAL, own).natural)
        var place = GtkAllocation(x: isOnTheRight ? width - own - gutter : gutter, y: height - bubbleHeight, width: own, height: bubbleHeight)
        gtk_widget_size_allocate(bubble, &place, -1)
        if let avatar {
            // GTK expects to be asked before it allocates.
            _ = size(avatar, GTK_ORIENTATION_HORIZONTAL, -1)
            let avatarHeight = size(avatar, GTK_ORIENTATION_VERTICAL, -1).natural
            var room = GtkAllocation(x: isOnTheRight ? width - ChatGtkBubble.avatarSize : 0, y: height - avatarHeight,
                                     width: ChatGtkBubble.avatarSize, height: avatarHeight)
            gtk_widget_size_allocate(avatar, &room, -1)
        }
    }
}
