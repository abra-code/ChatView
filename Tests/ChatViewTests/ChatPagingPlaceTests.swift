// Tests/ChatViewTests/ChatPagingPlaceTests.swift
//
// Where the reader is after older items have arrived. In a hosted view, as it is about the order in which
// the view hears of the request and of the answer.

#if os(macOS)

import XCTest
import AppKit
import SwiftUI
import Combine
@_spi(ChatViewHost) @testable import ChatView

@MainActor
private final class PagingSource: ChatContentSource {
    let protocolName: String
    init(protocolName: String) { self.protocolName = protocolName }
    func observeChatContent(_ handler: @escaping (Any?) -> Void) -> AnyCancellable { AnyCancellable {} }
    func observeChatConfig(_ handler: @escaping (Any?) -> Void) -> AnyCancellable {
        handler(["protocol": protocolName])
        return AnyCancellable {}
    }
}

private final class PagingTransport: ChatTransport, @unchecked Sendable {
    let events: AsyncStream<ChatEvent>
    private let continuation: AsyncStream<ChatEvent>.Continuation
    let capabilities = ChatTransportCapabilities(paging: true, reportsConnectionState: true)

    init() {
        var captured: AsyncStream<ChatEvent>.Continuation!
        events = AsyncStream { captured = $0 }
        continuation = captured
    }

    func start() async {}
    func stop() async { continuation.finish() }
    func send(_ command: ChatCommand) async {}
}

@MainActor
final class ChatPagingPlaceTests: XCTestCase {
    private struct SilentLogger: ChatLogger {
        func log(_ message: String, _ level: ChatLogLevel) {}
    }

    private var window: NSWindow?
    private var source: PagingSource?   // the store does not keep it

    override func tearDown() async throws {
        window?.contentView = nil
        window = nil
    }

    private func messages(_ name: String) -> [ChatItem] {
        (0..<30).map { .message(ChatMessage(id: "\(name)-\($0)", role: .remote, text: "\(name) \($0)", isStreaming: false)) }
    }

    /// A chat with 30 messages, in a window that is never shown. The tests give its store the events.
    private func openChat() throws -> (ChatStore, NSScrollView) {
        let name = "paging-\(UUID().uuidString)"
        ChatTransportRegistry.shared.register(name) { _, _ in PagingTransport() }
        let logger = SilentLogger()
        let configuration = ChatConfiguration(dictionary: ["appearance": ["alignment": "dual"]], logger: logger)
        let source = PagingSource(protocolName: name)
        self.source = source
        let store = ChatStore(config: configuration, logger: logger, contentSource: source)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 500), styleMask: [.titled],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: ChatView(configuration: configuration, store: store))
        self.window = window
        settle()
        for case .message(let message) in messages("new") {
            store.route(.messageReceived(message))
        }
        settle()
        return (store, try XCTUnwrap(scrollView(in: window.contentView)))
    }

    /// The transcript's, which is the tallest: the composer has one too.
    private func scrollView(in view: NSView?) -> NSScrollView? {
        guard let view else { return nil }
        let nested = view.subviews.compactMap { scrollView(in: $0) }
        return ([view as? NSScrollView].compactMap { $0 } + nested).max { $0.frame.height < $1.frame.height }
    }

    private func settle() {
        let end = Date().addingTimeInterval(0.4)
        while Date() < end {
            window?.contentView?.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
    }

    /// In steps, as a reader does it: right after a scroll of its own, the view does not count a single one.
    private func scroll(_ scrollView: NSScrollView, to y: CGFloat) {
        let start = scrollView.contentView.bounds.minY
        for step in 1...20 {
            scrollView.contentView.scroll(to: NSPoint(x: 0, y: start + (y - start) * CGFloat(step) / 20))
            scrollView.reflectScrolledClipView(scrollView.contentView)
            window?.contentView?.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        settle()
    }

    private func height(_ scrollView: NSScrollView) -> CGFloat { scrollView.documentView?.frame.height ?? 0 }

    /// "At once": the answer is there before the view has heard of the request, which goes out when the
    /// connection comes back.
    func testTheViewStaysAtTheItemThatWasTheFirst() throws {
        for answersAtOnce in [false, true] {
            let (store, view) = try openChat()
            let before = height(view)
            XCTAssertGreaterThan(before, 1000)
            XCTAssertGreaterThan(view.contentView.bounds.minY, 300, "it opens at its end")
            scroll(view, to: 0)
            store.route(.connectionStateChanged(.connected))
            XCTAssertTrue(store.isLoadingEarlier)
            if !answersAtOnce { settle() }
            store.route(.historyPage(items: messages("older"), hasMore: false))
            settle()
            let added = height(view) - before
            XCTAssertGreaterThan(added, 800)
            // The row comes to the top, and is a little lower than the start of the transcript.
            XCTAssertEqual(view.contentView.bounds.minY, added, accuracy: 60, "at once: \(answersAtOnce)")
        }
    }

    func testAReaderWhoHasGoneToTheEndStaysThere() throws {
        let (store, view) = try openChat()
        scroll(view, to: 0)
        store.route(.connectionStateChanged(.connected))
        settle()
        scroll(view, to: height(view) - view.contentView.bounds.height)
        store.route(.historyPage(items: messages("older"), hasMore: false))
        settle()
        XCTAssertGreaterThan(height(view), 1800)
        XCTAssertEqual(view.contentView.bounds.maxY, height(view), accuracy: 30)
    }
}

#endif
