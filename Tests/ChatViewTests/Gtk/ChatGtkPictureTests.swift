// Tests/ChatViewTests/Gtk/ChatGtkPictureTests.swift
//
// Pictures that are messages of their own, in the GTK view. They need a display, and skip themselves without one.

import AsyncImageCache
import CChatViewGtk
import FoundationEssentials
import RichText
import XCTest
@_spi(ChatViewHost) @testable import ChatView

private struct SilentLogger: ChatLogger {
    func log(_ message: String, _ level: ChatLogLevel) {}
}

@MainActor
final class ChatGtkPictureTests: XCTestCase {
    private typealias Widget = UnsafeMutablePointer<GtkWidget>

    private var window: Widget?
    private var files: [String] = []

    override func setUp() async throws {
        try XCTSkipUnless(gtkDisplay(), "needs a display")
    }

    override func tearDown() async throws {
        if let window {
            gtk_window_destroy(window.cast(to: GtkWindow.self))
            pump(20)
        }
        window = nil
        for file in files {
            try? FileManager.default.removeItem(atPath: file)
        }
        files = []
    }

    // MARK: - Help

    private func pump(_ milliseconds: Int = 100) {
        let end = g_get_monotonic_time() + gint64(milliseconds) * 1000
        while g_get_monotonic_time() < end {
            if g_main_context_iteration(nil, 0) == 0 {
                g_usleep(500)
            }
        }
    }

    /// Until the picture is there or has failed, 10 seconds at the most.
    private func waitForLoad(_ picture: ChatGtkPicture) {
        let end = g_get_monotonic_time() + 10_000_000
        while picture.state == .loading, g_get_monotonic_time() < end {
            pump(5)
        }
        pump(50)
    }

    private func present(_ values: [String: Any] = [:], width: Int32 = 500) -> ChatGtkTranscript {
        let transcript = ChatGtkTranscript(look: ChatGtkRowLook(ChatConfiguration(dictionary: values, logger: SilentLogger())))
        let window = gtk_window_new()!
        gtk_window_set_default_size(window.cast(to: GtkWindow.self), width, 400)
        gtk_window_set_child(window.cast(to: GtkWindow.self), transcript.widget)
        gtk_window_present(window.cast(to: GtkWindow.self))
        self.window = window
        pump(200)
        return transcript
    }

    /// A PNG file of its own, so no test finds the picture of another in the cache.
    private func file(_ width: Int, _ height: Int) throws -> URL {
        let path = "/tmp/chatview-picture-\(UUID().uuidString).png"
        let pixels = [UInt8](repeating: 200, count: width * height * 4)
        let bytes = g_bytes_new(pixels, gsize(pixels.count))!
        defer { g_bytes_unref(bytes) }
        let texture = gdk_memory_texture_new(Int32(width), Int32(height), GDK_MEMORY_R8G8B8A8, bytes, gsize(width * 4))!
        defer { g_object_unref(UnsafeMutableRawPointer(texture)) }
        XCTAssertNotEqual(gdk_texture_save_to_png(texture, path), 0)
        files.append(path)
        return try XCTUnwrap(URL(string: "file://" + path))
    }

    private func item(_ url: URL, alt: String = "", size: ChatSize? = nil, status: MessageStatus? = nil) -> ChatItem {
        .image(ChatImageItem(id: "i", role: .agent, status: status, image: ChatImage(url: url, alt: alt, pixelSize: size)))
    }

    private func size(_ picture: ChatGtkPicture) -> [Int32] {
        let place = gtk_widget_get_first_child(picture.widget)
        return [gtk_widget_get_width(place), gtk_widget_get_height(place)]
    }

    private func labels(_ widget: Widget) -> [String] {
        if g_type_check_instance_is_a(UnsafeMutableRawPointer(widget).assumingMemoryBound(to: GTypeInstance.self), gtk_label_get_type()) != 0 {
            return [String(cString: gtk_label_get_text(OpaquePointer(widget)))]
        }
        var result: [String] = []
        var child = gtk_widget_get_first_child(widget)
        while let current = child {
            result += labels(current)
            child = gtk_widget_get_next_sibling(current)
        }
        return result
    }

    private func shown(_ transcript: ChatGtkTranscript) throws -> ChatGtkPicture {
        try XCTUnwrap(transcript.rows.first?.picture)
    }

    // MARK: - Size

    func testAPictureIsNoWiderThanTheLimitAndNotEnlarged() throws {
        let transcript = present()
        for (width, height, expected) in [(560, 280, [280, 140]), (60, 30, [60, 30])] as [(Int, Int, [Int32])] {
            transcript.show([item(try file(width, height))])
            let picture = try shown(transcript)
            waitForLoad(picture)
            XCTAssertEqual(picture.state, .shown)
            XCTAssertEqual(size(picture), expected)
        }
    }

    func testAHighPictureDoesNotTakeTheRow() throws {
        let transcript = present()
        transcript.show([item(try file(300, 900))])
        let picture = try shown(transcript)
        waitForLoad(picture)
        XCTAssertEqual(size(picture), [280, 840])
        gtk_widget_set_direction(picture.widget, GTK_TEXT_DIR_RTL)
        pump()
        var bounds = graphene_rect_t()
        XCTAssertNotEqual(gtk_widget_compute_bounds(gtk_widget_get_first_child(picture.widget), picture.widget, &bounds), 0)
        XCTAssertEqual(Int32(bounds.origin.x), gtk_widget_get_width(picture.widget) - 280, "at the start of the row")
    }

    func testAPictureOfAKnownSizeHasItsPlaceFromTheStart() throws {
        let transcript = present()
        transcript.show([item(try file(400, 100), size: ChatSize(width: 400, height: 200))])
        let picture = try shown(transcript)
        XCTAssertEqual(picture.state, .loading)
        var natural: Int32 = 0
        gtk_widget_measure(picture.widget, GTK_ORIENTATION_VERTICAL, 280, nil, &natural, nil, nil)
        XCTAssertEqual(natural, 140)
        waitForLoad(picture)
        XCTAssertEqual(size(picture), [280, 140], "and keeps it when the picture has another shape")
    }

    func testAPlaceOfAFractionalHeightStaysWhenThePictureLoads() throws {
        let transcript = present()
        // 280 x 139.3 on screen.
        transcript.show([item(try file(400, 199), size: ChatSize(width: 400, height: 199))])
        let picture = try shown(transcript)
        XCTAssertEqual(picture.state, .loading)
        pump()
        let before = size(picture)
        waitForLoad(picture)
        XCTAssertEqual(picture.state, .shown)
        XCTAssertEqual(size(picture), before)
        XCTAssertEqual(before, [280, 139])
    }

    func testASizeNoPictureHasIsNotTaken() throws {
        let transcript = present()
        for hint in [ChatSize(width: 1, height: 1e9), ChatSize(width: 0, height: 5), ChatSize(width: -1, height: -1),
                     ChatSize(width: .infinity, height: 5), ChatSize(width: .nan, height: 5)] {
            transcript.show([])
            transcript.show([item(try file(20, 10), size: hint)])
            let picture = try shown(transcript)
            waitForLoad(picture)
            XCTAssertEqual(size(picture), [20, 10])
        }
    }

    func testItGetsNarrowerWithTheWindow() throws {
        let transcript = present(width: 200)
        transcript.show([item(try file(560, 280))])
        let picture = try shown(transcript)
        waitForLoad(picture)
        XCTAssertEqual(gtk_widget_get_width(window), 200)
        let shownSize = size(picture)
        XCTAssertLessThan(shownSize[0], 200)
        XCTAssertEqual(Double(shownSize[1]), Double(shownSize[0]) / 2, accuracy: 1)
    }

    // MARK: - What may load

    func testAHeldPictureLoadsAtAClick() throws {
        let transcript = present(["remoteImages": "on-click"])
        transcript.show([item(try file(100, 50), alt: "A\nmap")])
        let picture = try shown(transcript)
        XCTAssertEqual(picture.state, .held(.awaitingClick))
        XCTAssertEqual(labels(picture.widget), ["A map", "Click to load the local file"])
        pump()
        XCTAssertEqual(size(picture), [280, 100])
        let button = try XCTUnwrap(picture.button)
        gtk_widget_grab_focus(button)
        gtk_widget_activate(button)
        pump(400)   // GTK shows the button pressed for a moment first
        waitForLoad(picture)
        XCTAssertEqual(picture.state, .shown)
        XCTAssertNil(picture.button)
        XCTAssertEqual(size(picture), [100, 50])
        XCTAssertTrue(transcript.hasFocus, "the keyboard goes to no other row")
    }

    func testAPictureThatIsNotToLoadSaysSo() throws {
        let transcript = present(["remoteImages": "never"])
        let address = String(repeating: "a", count: 60) + "." + String(repeating: "b", count: 60) + ".example"
        transcript.show([item(try XCTUnwrap(URL(string: "https://\(address)/x.png")), alt: String(repeating: "long ", count: 200))])
        let picture = try shown(transcript)
        XCTAssertEqual(picture.state, .held(.off))
        XCTAssertNil(picture.button)
        XCTAssertEqual(labels(picture.widget).last, "Not loaded from \(address): remote images are off")
        pump()
        XCTAssertEqual(size(picture)[0], 280)
        XCTAssertGreaterThan(size(picture)[1], 100, "the address is not cut")
    }

    func testTheHostRefusesALocalPictureAlsoFromTheCache() throws {
        let url = try file(40, 40)
        let transcript = present()
        transcript.show([item(url)])
        waitForLoad(try shown(transcript))
        XCTAssertNotNil(ImageStore.shared.cachedOriginalBytes(for: url))
        var asked: [URL] = []
        transcript.show([])
        transcript.allowsLocalImage = {
            asked.append($0)
            return false
        }
        transcript.show([item(url)])
        XCTAssertEqual(try shown(transcript).state, .held(.off))
        XCTAssertEqual(Set(asked), [url])
    }

    func testWhatCannotBeReadIsSaidToBeUnavailable() throws {
        let transcript = present()
        for address in ["file:///tmp/chatview-no-such-picture.png", "ftp://example.com/a.png", "relative.png"] {
            transcript.show([])
            transcript.show([item(try XCTUnwrap(URL(string: address)), alt: "Plan")])
            let picture = try shown(transcript)
            waitForLoad(picture)
            XCTAssertEqual(picture.state, .failed, address)
            XCTAssertEqual(labels(picture.widget), ["Plan (unavailable)"])
        }
    }

    // MARK: - The row

    func testARowKeepsItsPictureUntilItIsAnother() throws {
        let transcript = present(["appearance": ["showRoleLabels": true]])
        let url = try file(40, 40)
        transcript.show([item(url)])
        let picture = try shown(transcript)
        waitForLoad(picture)
        XCTAssertEqual(labels(transcript.rows[0].widget).count, 1, "the role")
        transcript.show([item(url, status: .read)])
        XCTAssertTrue(try shown(transcript) === picture)
        transcript.show([item(try file(40, 40))])
        XCTAssertFalse(try shown(transcript) === picture)
    }

    func testTheEndStaysInViewWhenAPictureHasLoaded() throws {
        let transcript = present()
        let texts = (0..<30).map { ChatItem.message(ChatMessage(id: "\($0)", role: .agent, text: "Message \($0)", isStreaming: false)) }
        transcript.show(texts + [item(try file(280, 900))])
        waitForLoad(try XCTUnwrap(transcript.rows.last?.picture))
        XCTAssertTrue(transcript.isFollowing)
        let adjustment = transcript.adjustment
        XCTAssertEqual(gtk_adjustment_get_value(adjustment) + gtk_adjustment_get_page_size(adjustment),
                       gtk_adjustment_get_upper(adjustment), accuracy: 1)
    }
}
