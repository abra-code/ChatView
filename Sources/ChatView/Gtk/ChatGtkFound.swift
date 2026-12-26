// Sources/ChatView/Gtk/ChatGtkFound.swift
//
// Marks what a search has found in the texts of the rows, in the colors of RichText's own find. The places are in characters
// of the text as it is drawn, as ChatSearch gives them.

import CChatViewGtk
import RichText

/// The places in one text, and which of them the reader is on.
struct ChatGtkFound: Equatable {
    var ranges: [Range<Int>]
    var current: Int?

    var currentRange: Range<Int>? {
        current.flatMap { ranges.indices.contains($0) ? ranges[$0] : nil }
    }
}

extension ChatFindState {
    /// What is found in an item, by the text it is in.
    func found(in itemID: String) -> [ChatSearchField: ChatGtkFound] {
        guard let indices = hitIndicesByItem[itemID] else {
            return [:]
        }
        var found: [ChatSearchField: ChatGtkFound] = [:]
        for field in Set(indices.map { hits[$0].field }) {
            found[field] = ranges(for: itemID, field: field).map { ChatGtkFound(ranges: $0.ranges, current: $0.current) }
        }
        return found
    }
}

/// The place in a widget that a reader is to see.
struct ChatGtkFoundPlace {
    let widget: UnsafeMutablePointer<GtkWidget>
    let top: Double
    let height: Double
}

extension RichTextGtkView {
    private var buffer: UnsafeMutablePointer<GtkTextBuffer> {
        gtk_text_view_get_buffer(UnsafeMutablePointer<GtkTextView>(widget))
    }

    /// Another document has another buffer, and is marked anew.
    func mark(_ found: ChatGtkFound?) {
        let buffer = buffer
        // A document that has nothing to find gets no tags.
        guard found != nil || gtk_text_tag_table_lookup(gtk_text_buffer_get_tag_table(buffer), "chat-found") != nil else {
            return
        }
        let tags = [("chat-found", GdkRGBA.found), ("chat-found-current", .currentFound)].map { name, color in
            gtk_text_tag_table_lookup(gtk_text_buffer_get_tag_table(buffer), name) ?? Self.tag(name, color, in: buffer)
        }
        var (start, end) = (GtkTextIter(), GtkTextIter())
        gtk_text_buffer_get_bounds(buffer, &start, &end)
        for tag in tags {
            gtk_text_buffer_remove_tag(buffer, tag, &start, &end)
        }
        for (index, range) in (found?.ranges ?? []).enumerated() {
            gtk_text_buffer_get_iter_at_offset(buffer, &start, Int32(range.lowerBound))
            gtk_text_buffer_get_iter_at_offset(buffer, &end, Int32(range.upperBound))
            gtk_text_buffer_apply_tag(buffer, tags[index == found?.current ? 1 : 0], &start, &end)
        }
    }

    private static func tag(_ name: String, _ color: GdkRGBA, in buffer: UnsafeMutablePointer<GtkTextBuffer>) -> UnsafeMutablePointer<GtkTextTag> {
        let tag = gtk_text_tag_new(name)!
        var value = GValue()
        g_value_init(&value, gdk_rgba_get_type())
        withUnsafePointer(to: color) { g_value_set_boxed(&value, $0) }
        g_object_set_property(UnsafeMutableRawPointer(tag).assumingMemoryBound(to: GObject.self), "background-rgba", &value)
        g_value_unset(&value)
        gtk_text_tag_table_add(gtk_text_buffer_get_tag_table(buffer), tag)
        g_object_unref(UnsafeMutableRawPointer(tag))
        return tag
    }

    func place(of range: Range<Int>) -> ChatGtkFoundPlace {
        var start = GtkTextIter()
        gtk_text_buffer_get_iter_at_offset(buffer, &start, Int32(range.lowerBound))
        var place = GdkRectangle()
        let view = UnsafeMutablePointer<GtkTextView>(widget)
        gtk_text_view_get_iter_location(view, &start, &place)
        var top: Int32 = 0
        gtk_text_view_buffer_to_window_coords(view, GTK_TEXT_WINDOW_WIDGET, 0, place.y, nil, &top)
        return ChatGtkFoundPlace(widget: UnsafeMutablePointer<GtkWidget>(widget), top: Double(top), height: Double(place.height))
    }
}

/// A label that can have marks.
@MainActor
struct ChatGtkFoundLabel {
    let label: UnsafeMutablePointer<GtkWidget>
    /// Characters before the text that is searched.
    var offset = 0

    private var text: String { String(cString: gtk_label_get_text(OpaquePointer(label))) }

    /// In bytes, as Pango counts. None for a place that is not in the text.
    private func bytes(_ range: Range<Int>, in text: String) -> Range<Int>? {
        let characters = text.unicodeScalars
        guard let start = characters.index(characters.startIndex, offsetBy: range.lowerBound + offset, limitedBy: characters.endIndex),
              let end = characters.index(start, offsetBy: range.count, limitedBy: characters.endIndex) else {
            return nil
        }
        return text.utf8.distance(from: text.startIndex, to: start)..<text.utf8.distance(from: text.startIndex, to: end)
    }

    /// Another text has to be marked anew, as its characters can have other lengths.
    func mark(_ found: ChatGtkFound?) {
        guard let found else {
            gtk_label_set_attributes(OpaquePointer(label), nil)
            return
        }
        let text = text
        let list = pango_attr_list_new()
        defer { pango_attr_list_unref(list) }
        for (index, range) in found.ranges.enumerated() {
            guard let bytes = bytes(range, in: text) else {
                continue
            }
            let color = index == found.current ? GdkRGBA.currentFound : .found
            func part(_ value: Float) -> guint16 { guint16(value * 65535) }
            for made in [pango_attr_background_new(part(color.red), part(color.green), part(color.blue)), pango_attr_background_alpha_new(part(color.alpha))] {
                made?.pointee.start_index = guint(bytes.lowerBound)
                made?.pointee.end_index = guint(bytes.upperBound)
                pango_attr_list_insert(list, made)
            }
        }
        gtk_label_set_attributes(OpaquePointer(label), list)
    }

    func place(of range: Range<Int>) -> ChatGtkFoundPlace {
        var (rectangle, x, y) = (PangoRectangle(), Int32(0), Int32(0))
        gtk_label_get_layout_offsets(OpaquePointer(label), &x, &y)
        pango_layout_index_to_pos(gtk_label_get_layout(OpaquePointer(label)), Int32(bytes(range, in: text)?.lowerBound ?? 0), &rectangle)
        return ChatGtkFoundPlace(widget: label, top: Double(y) + Double(rectangle.y) / Double(PANGO_SCALE),
                                 height: Double(rectangle.height) / Double(PANGO_SCALE))
    }
}

private extension GdkRGBA {
    static let found = GdkRGBA(red: 1, green: 0.85, blue: 0, alpha: 0.35)
    static let currentFound = GdkRGBA(red: 1, green: 0.6, blue: 0, alpha: 0.55)
}
