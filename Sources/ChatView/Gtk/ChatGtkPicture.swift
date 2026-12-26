// Sources/ChatView/Gtk/ChatGtkPicture.swift
//
// A picture that is a message of its own, over AsyncImageCache's store. It has its place before it has loaded, and when it
// may not load by itself it says what RichText says for a picture in Markdown.

import AsyncImageCache
import CChatViewGtk
import FoundationEssentials
import RichText

private typealias Widget = UnsafeMutablePointer<GtkWidget>

@MainActor
final class ChatGtkPicture {
    /// The picture, as wide as it is but no wider than `maxWidth`, narrower where there is less room.
    let widget: UnsafeMutablePointer<GtkWidget>
    let image: ChatImage

    enum State: Equatable {
        case loading, shown, failed
        /// Its text says why it is not shown.
        case held(RichTextImageHold)
    }
    private(set) var state = State.loading
    /// The button that loads a held picture.
    private(set) var button: UnsafeMutablePointer<GtkWidget>?

    static let maxWidth = 280.0
    /// For a screen with three pixels to a point, as on Apple platforms.
    private static let decodedWidth = maxWidth * 3
    private static let leastHeldHeight = 100.0

    private let picture: UnsafeMutablePointer<GtkWidget>
    /// What is over the picture's place while there is no picture.
    private var note: UnsafeMutablePointer<GtkWidget>?
    /// The size the sender gave.
    private let hint: (width: Double, height: Double)?

    init(_ image: ChatImage, policy: ChatPicturePolicy) {
        self.image = image
        hint = image.pixelSize.flatMap { Self.usable($0.width, $0.height) }
        widget = gtk_box_new(GTK_ORIENTATION_VERTICAL, 0)!
        gtk_widget_set_layout_manager(widget, ChatGtkPictureLayout.make())
        picture = gtk_picture_new()!
        gtk_picture_set_content_fit(OpaquePointer(picture), GTK_CONTENT_FIT_FILL)
        gtk_widget_set_overflow(picture, GTK_OVERFLOW_HIDDEN)   // the corners
        gtk_widget_add_css_class(picture, ChatGtkStyle.picture)
        gtk_picture_set_alternative_text(OpaquePointer(picture), image.alt.isEmpty ? "Image" : image.alt)
        gtk_box_append(widget.cast(to: GtkBox.self), picture)

        guard RichTextURLPolicy.allowsImage(image.url) else {
            fail()   // an address of another kind is never read
            return
        }
        if policy.showsAtOnce(image.url) {
            load()
        } else {
            hold(policy.mode(for: image.url) == .onClick ? .awaitingClick : .off)
        }
    }

    /// The size a sender gives can be anything. One of a shape that hardly is a picture's would take up the transcript.
    private static func usable(_ width: Double, _ height: Double) -> (width: Double, height: Double)? {
        guard width >= 1, height >= 1, width.isFinite, height.isFinite, (0.05...20).contains(width / height) else {
            return nil
        }
        return (width, height)
    }

    /// The size on screen of a picture with that many pixels, in whole points: the place it has before it loads is the
    /// place it has after, and a paintable of a fractional size would be a point higher.
    private static func size(_ pixels: (width: Double, height: Double)) -> (width: Double, height: Double) {
        let width = max(1, min(pixels.width, maxWidth).rounded())
        return (width, max(1, (width * pixels.height / pixels.width).rounded()))
    }

    // MARK: - Its place

    private func reserve(_ size: (width: Double, height: Double)) {
        gtk_widget_add_css_class(picture, ChatGtkStyle.emptyPicture)
        setPaintable(gdk_paintable_new_empty(Int32(size.width.rounded()), Int32(size.height.rounded())))
    }

    /// Takes the reference to it.
    private func setPaintable(_ paintable: OpaquePointer?) {
        gtk_picture_set_paintable(OpaquePointer(picture), paintable)
        if let paintable {
            g_object_unref(UnsafeMutableRawPointer(paintable))
        }
    }

    // MARK: - Loading

    private func load() {
        state = .loading
        removeNote()
        let store = ImageStore.shared
        let known = hint ?? store.cachedPixelSize(for: image.url).flatMap { Self.usable($0.width, $0.height) }
        let request = ImageRequest(url: image.url, targetWidth: Self.decodedWidth)
        if let cached = store.cachedImage(for: request) {
            show(cached)
            return
        }
        reserve(Self.size(known ?? (Self.maxWidth, Self.maxWidth * 3 / 4)))
        store.load(request) { [weak self] loaded in
            // On the main thread, always after this call.
            MainActor.assumeIsolated {
                guard let self else {
                    return
                }
                if let loaded {
                    self.show(loaded)
                } else {
                    self.fail()
                }
            }
        }
    }

    private func show(_ loaded: PlatformImage) {
        state = .shown
        removeNote()
        let pixels = (width: Double(loaded.pixelWidth), height: Double(loaded.pixelHeight))
        // The place it had stays. A picture of another shape covers it, as on Apple platforms.
        let size = Self.size(hint ?? pixels)
        let scale = max(size.width / pixels.width, size.height / pixels.height)
        let snapshot = gtk_snapshot_new()!
        var bounds = Self.rect(0, 0, size.width, size.height)
        gtk_snapshot_push_clip(snapshot, &bounds)
        var place = Self.rect((size.width - pixels.width * scale) / 2, (size.height - pixels.height * scale) / 2,
                              pixels.width * scale, pixels.height * scale)
        gtk_snapshot_append_scaled_texture(snapshot, loaded.texture, GSK_SCALING_FILTER_TRILINEAR, &place)
        gtk_snapshot_pop(snapshot)
        var whole = graphene_size_t(width: Float(size.width), height: Float(size.height))
        gtk_widget_remove_css_class(picture, ChatGtkStyle.emptyPicture)
        setPaintable(gtk_snapshot_free_to_paintable(snapshot, &whole))
    }

    private static func rect(_ x: Double, _ y: Double, _ width: Double, _ height: Double) -> graphene_rect_t {
        graphene_rect_t(origin: graphene_point_t(x: Float(x), y: Float(y)),
                        size: graphene_size_t(width: Float(width), height: Float(height)))
    }

    // MARK: - No picture

    private func hold(_ hold: RichTextImageHold) {
        state = .held(hold)
        // No wider or narrower than others that are held: a small picture has no room for the text.
        reserve((Self.maxWidth, max(Self.leastHeldHeight, hint.map { Self.size($0).height } ?? 0)))
        guard hold == .awaitingClick else {
            setNote(text(hold: hold, failed: false))
            return
        }
        let button = gtk_button_new()!
        gtk_button_set_has_frame(button.cast(to: GtkButton.self), 0)
        gtk_button_set_child(button.cast(to: GtkButton.self), text(hold: hold, failed: false))
        gtk_widget_set_cursor_from_name(button, "pointer")
        ChatGtkSignals.on(UnsafeMutableRawPointer(button), "clicked") { [weak self] in self?.load() }
        self.button = button
        setNote(button)
    }

    private func fail() {
        state = .failed
        reserve((Self.maxWidth, max(Self.leastHeldHeight, hint.map { Self.size($0).height } ?? 0)))
        setNote(text(hold: .none, failed: true))
    }

    private func setNote(_ new: UnsafeMutablePointer<GtkWidget>) {
        removeNote()
        gtk_widget_insert_after(new, widget, picture)
        note = new
    }

    private func removeNote() {
        guard let note else {
            return
        }
        // GTK would give the keyboard to the first widget it finds. The transcript takes it, as when a row with it goes.
        if gtk_widget_get_focus_child(widget) != nil,
           let transcript = gtk_widget_get_ancestor(widget, gtk_scrolled_window_get_type()) {
            gtk_widget_grab_focus(transcript)
        }
        gtk_widget_unparent(note)
        self.note = nil
        button = nil
    }

    /// The name of the picture over what is to be said of it. The name is the sender's and is cut when it is long. The rest
    /// says which server a click asks, and is never cut.
    private func text(hold: RichTextImageHold, failed: Bool) -> UnsafeMutablePointer<GtkWidget> {
        let name = image.alt.split(whereSeparator: \.isNewline).joined(separator: " ")
        let text = RichTextImagePlaceholder.label(alt: name, url: image.url, failed: failed, hold: hold, action: "Click")
        let box = gtk_box_new(GTK_ORIENTATION_VERTICAL, 2)!
        gtk_widget_set_valign(box, GTK_ALIGN_CENTER)
        gtk_widget_add_css_class(box, ChatGtkStyle.pictureNote)
        for (index, line) in text.split(separator: "\n").enumerated() {
            let label = gtk_label_new(String(line))!
            gtk_label_set_justify(OpaquePointer(label), GTK_JUSTIFY_CENTER)
            gtk_label_set_wrap(OpaquePointer(label), 1)
            gtk_label_set_wrap_mode(OpaquePointer(label), PANGO_WRAP_WORD_CHAR)
            if index == 0 {
                gtk_label_set_lines(OpaquePointer(label), 2)
                gtk_label_set_ellipsize(OpaquePointer(label), PANGO_ELLIPSIZE_END)
            }
            gtk_widget_add_css_class(label, ChatGtkStyle.caption)
            gtk_widget_add_css_class(label, ChatGtkStyle.secondary)
            gtk_box_append(box.cast(to: GtkBox.self), label)
        }
        return box
    }
}

/// Gives a picture its own width, or what there is when that is less, and the height for it, and puts a note over it. The
/// place grows for a long note. GTK's own containers ask for the width that goes with a height, and a long note or a high
/// picture then takes all of the row.
@MainActor
private enum ChatGtkPictureLayout {
    static func make() -> UnsafeMutablePointer<GtkLayoutManager> {
        gtk_custom_layout_new({ _ in GTK_SIZE_REQUEST_HEIGHT_FOR_WIDTH }, { widget, orientation, width, minimum, natural, _, _ in
            // GTK measures on its main thread, the main actor's.
            nonisolated(unsafe) let widget = widget
            let size = MainActor.assumeIsolated { ChatGtkPictureLayout.measure(widget, orientation, width) }
            minimum?.pointee = size.minimum
            natural?.pointee = size.natural
        }, { widget, width, height, _ in
            nonisolated(unsafe) let widget = widget
            MainActor.assumeIsolated { ChatGtkPictureLayout.allocate(widget, width, height) }
        })!
    }

    private static func size(_ child: Widget?, _ orientation: GtkOrientation, _ other: Int32) -> (minimum: Int32, natural: Int32) {
        var minimum: Int32 = 0
        var natural: Int32 = 0
        if let child {
            gtk_widget_measure(child, orientation, other, &minimum, &natural, nil, nil)
        }
        return (minimum, natural)
    }

    private static func measure(_ widget: Widget?, _ orientation: GtkOrientation, _ width: Int32) -> (minimum: Int32, natural: Int32) {
        let picture = gtk_widget_get_first_child(widget)
        let note = picture.flatMap { gtk_widget_get_next_sibling($0) }
        let least = size(note, GTK_ORIENTATION_HORIZONTAL, -1).minimum
        let own = max(least, size(picture, GTK_ORIENTATION_HORIZONTAL, -1).natural)
        guard orientation == GTK_ORIENTATION_VERTICAL else {
            return (least, own)
        }
        let width = width < 0 ? own : min(width, own)
        let height = max(size(picture, GTK_ORIENTATION_VERTICAL, width).natural, size(note, GTK_ORIENTATION_VERTICAL, width).minimum)
        return (height, height)
    }

    private static func allocate(_ widget: Widget?, _ width: Int32, _ height: Int32) {
        let own = min(width, measure(widget, GTK_ORIENTATION_HORIZONTAL, -1).natural)
        // At the start of the row, which is on the right in some languages.
        let left = gtk_widget_get_direction(widget) == GTK_TEXT_DIR_RTL ? width - own : 0
        var place = GtkAllocation(x: left, y: 0, width: own, height: height)
        var child = gtk_widget_get_first_child(widget)
        while let current = child {
            _ = size(current, GTK_ORIENTATION_VERTICAL, own)   // GTK expects it of what it allocates
            gtk_widget_size_allocate(current, &place, -1)
            child = gtk_widget_get_next_sibling(current)
        }
    }
}

/// The row of a picture: its role, when labels are shown, over the picture.
@MainActor
final class ChatGtkPictureRow {
    let widget: UnsafeMutablePointer<GtkWidget>
    let picture: ChatGtkPicture
    private let role: ChatRole

    init(_ item: ChatImageItem, look: ChatGtkRowLook) {
        role = item.role
        widget = ChatGtkRoleCard.column(item.role, look: look)
        picture = ChatGtkPicture(item.image, policy: look.pictures)
        gtk_box_append(widget.cast(to: GtkBox.self), picture.widget)
    }

    /// Takes the item, and says no when it has another picture or is another role's.
    func update(_ item: ChatImageItem) -> Bool {
        item.role == role && item.image == picture.image
    }
}
