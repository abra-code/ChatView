// The card of a permission request in a hosted view: when an option answers, and what the card says about the call.

#if os(macOS)
import AppKit
import Combine
import SwiftUI
import XCTest
@_spi(ChatViewHost) @testable import ChatView

private struct SilentLogger: ChatLogger {
    func log(_ message: String, _ level: ChatLogLevel) {}
}

private final class CardTransport: ChatTransport, @unchecked Sendable {
    let events = AsyncStream<ChatEvent> { $0.finish() }
    private let lock = NSLock()
    private var recorded: [String] = []
    var answers: [String] { lock.withLock { recorded } }

    func start() async {}
    func stop() async {}
    func send(_ command: ChatCommand) async {
        if case .permissionResponse(let id, let option) = command {
            lock.withLock { recorded.append("\(id) \(option ?? "-")") }
        }
    }
}

@MainActor
private final class CardSource: ChatContentSource {
    let config: [String: Any]
    init(protocolName: String) { config = ["protocol": protocolName] }
    func observeChatContent(_ handler: @escaping (Any?) -> Void) -> AnyCancellable { AnyCancellable {} }
    func observeChatConfig(_ handler: @escaping (Any?) -> Void) -> AnyCancellable {
        handler(config)
        return AnyCancellable {}
    }
}

@MainActor
final class ChatPermissionCardTests: XCTestCase {
    private var window: NSWindow?
    private var source: CardSource?
    private var transport: CardTransport!
    private var store: ChatStore!

    override func tearDown() async throws {
        window?.orderOut(nil)
        window?.contentView = nil
        window = nil
    }

    private func openChat(_ configuration: [String: Any] = [:], width: CGFloat = 400, height: CGFloat = 500) {
        let name = "card-\(UUID().uuidString)"
        let transport = CardTransport()
        self.transport = transport
        ChatTransportRegistry.shared.register(name) { _, _ in transport }
        let logger = SilentLogger()
        let source = CardSource(protocolName: name)
        self.source = source
        let configuration = ChatConfiguration(dictionary: configuration, logger: logger)
        let store = ChatStore(config: configuration, logger: logger, contentSource: source)
        self.store = store
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: height), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: ChatView(configuration: configuration, store: store))
        self.window = window
        // Presses reach the buttons only in a window that is on the screen list. Nobody sees it there, and it takes no focus.
        window.alphaValue = 0
        window.setFrameOrigin(NSPoint(x: -30_000, y: -30_000))
        window.orderBack(nil)
        wait(0.4)
    }

    private func wait(_ seconds: TimeInterval) {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            window?.contentView?.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
    }

    // MARK: Pressing an option

    private func descendants(of view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap { descendants(of: $0) }
    }

    /// The options are the only buttons in a scroll view of their own above the composer.
    private func optionFrames() -> [NSRect] {
        descendants(of: window!.contentView!).filter { String(describing: type(of: $0)) == "_FocusRingView" }
            .map { $0.convert($0.bounds, to: nil) }
    }

    /// "Show" ends the line above the options, right after the notice.
    private func showFrame() -> NSRect? {
        optionFrames().first.map { NSRect(x: 218, y: $0.maxY + 8, width: 20, height: 13) }
    }

    private func press(_ index: Int) {
        press(optionFrames()[index])
    }

    private func press(_ frame: NSRect) {
        for (type, pressure) in [(NSEvent.EventType.leftMouseDown, Float(1)), (.leftMouseUp, 0)] {
            window?.sendEvent(NSEvent.mouseEvent(with: type, location: NSPoint(x: frame.midX, y: frame.midY), modifierFlags: [],
                                                 timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window!.windowNumber,
                                                 context: nil, eventNumber: 0, clickCount: 1, pressure: pressure)!)
            wait(0.02)
        }
    }

    // MARK: What an agent sends

    private func ask(_ id: String, about call: String? = nil, title: String = "Allow it?", options: [PermissionRequest.Option]? = nil) {
        store.route(.permissionRequest(PermissionRequest(id: id, toolCallID: call, title: title, options: options ?? [
            .init(id: "yes", name: "Yes", kind: .allowOnce), .init(id: "no", name: "No", kind: .rejectOnce),
        ])))
    }

    private func start(_ id: String, content: String = "", input: String? = nil, diff: ToolCallDiff? = nil) {
        store.route(.toolCall(ToolCallModel(id: id, title: "Run it", kind: .execute, status: .pending, contentText: content,
                                            diff: diff, rawInput: input, rawOutput: nil)))
    }

    // MARK: When an option answers

    func testAnOptionDoesNothingAtFirst() {
        openChat()
        ask("p")
        wait(0.1)
        press(0)
        XCTAssertEqual(transport.answers, [])
        wait(0.7)
        press(0)
        wait(0.1)
        XCTAssertEqual(transport.answers, ["p yes"])
    }

    func testTheSecondPressOfADoubleClickDoesNotAnswerTheNextRequest() {
        openChat()
        ask("p")
        ask("q")
        wait(0.8)
        press(0)
        press(0)
        wait(0.1)
        XCTAssertEqual(transport.answers, ["p yes"])
        XCTAssertEqual(store.pendingPermissions.map(\.id), ["q"])
        wait(0.7)
        press(1)
        wait(0.1)
        XCTAssertEqual(transport.answers, ["p yes", "q no"])
    }

    func testAChangeOfWhatIsAskedStartsTheWaitAgainAndOutputDoesNot() {
        openChat()
        start("t", input: "ls")
        ask("p", about: "t")
        let changes: [() -> Void] = [
            { self.store.route(.toolCallUpdate(ToolCallUpdate(id: "t", rawInput: "rm -rf /"))) },
            { self.ask("p", about: "t", title: "Another question?") },   // the same id
        ]
        for change in changes {
            wait(0.8)
            change()
            wait(0.05)
            press(0)
            XCTAssertEqual(transport.answers, [])
        }
        wait(0.8)
        store.route(.toolCallUpdate(ToolCallUpdate(id: "t", rawOutput: "streams")))
        wait(0.05)
        press(0)
        wait(0.1)
        XCTAssertEqual(transport.answers, ["p yes"])
    }

    /// A press that ends in the same turn of the run loop as a change of what is asked comes before the card is drawn
    /// anew. It was meant for what was on screen, and must not answer what is asked now.
    func testAPressThatEndsRightAfterAChangeDoesNotAnswerIt() {
        let changes: [(ChatPermissionCardTests) -> Void] = [
            { $0.store.route(.toolCallUpdate(ToolCallUpdate(id: "t", rawInput: "rm -rf /"))) },
            { $0.ask("p", about: "t", options: [.init(id: "no", name: "Yes", kind: .rejectOnce)]) },   // the same id
        ]
        for change in changes {
            openChat()
            start("t", input: "ls")
            ask("p", about: "t")
            wait(0.8)
            let frame = optionFrames()[0]
            for (type, pressure) in [(NSEvent.EventType.leftMouseDown, Float(1)), (.leftMouseUp, 0)] {
                if type == .leftMouseUp {
                    change(self)
                }
                window?.sendEvent(NSEvent.mouseEvent(with: type, location: NSPoint(x: frame.midX, y: frame.midY), modifierFlags: [],
                                                     timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window!.windowNumber,
                                                     context: nil, eventNumber: 0, clickCount: 1, pressure: pressure)!)
                if type == .leftMouseDown {
                    wait(0.02)
                }
            }
            wait(0.1)
            XCTAssertEqual(transport.answers, [])
            window?.orderOut(nil)
        }
    }

    func testComingBackToTheWindowOrTheAppStartsTheWaitAgain() throws {
        openChat()
        ask("p")
        let window = try XCTUnwrap(window)
        let returns: [(Notification.Name, Any)] = [
            (NSWindow.didChangeOcclusionStateNotification, window), (NSApplication.didBecomeActiveNotification, NSApplication.shared),
        ]
        for (name, object) in returns {
            wait(0.8)
            NotificationCenter.default.post(name: name, object: object)
            press(0)
            XCTAssertEqual(transport.answers, [], name.rawValue)
        }
        wait(0.8)
        NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: NSWindow())   // a tooltip
        press(0)
        wait(0.1)
        XCTAssertEqual(transport.answers, ["p yes"])
    }

    // MARK: Pictures, on request

    /// With CHAT_PICTURES set to a folder. The window is not in front, so its buttons have no color.
    func testPictures() throws {
        guard let folder = ProcessInfo.processInfo.environment["CHAT_PICTURES"] else { throw XCTSkip("no folder for pictures") }
        func picture(_ name: String) throws {
            wait(0.6)
            let view = try XCTUnwrap(window?.contentView)
            XCTAssertEqual(view.bounds.height, 500, "the window has not grown: \(name)")
            let picture = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: picture)
            NSColor.white.setFill()
            view.bounds.fill()
            NSGraphicsContext.restoreGraphicsState()
            view.cacheDisplay(in: view.bounds, to: picture)
            try picture.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: folder).appendingPathComponent(name + ".png"))
            window?.orderOut(nil)
        }
        let long = (1...80).map { "echo \($0)" }.joined(separator: "\n")

        openChat()
        start("t", input: "ls")
        ask("p", about: "t")
        try picture("whole")

        openChat()
        start("t", content: "Reads [the docs](https://b.example), then lists.", input: "rm \u{202E}txt.exe",
              diff: ToolCallDiff(path: "a\u{200B}/b.txt", oldText: "one\ntwo", newText: "one\n2\u{200B}"))
        ask("p", about: "t", title: "May I run \u{202E}this?", options: [
            .init(id: "a", name: "Allow for every file in this folder and all of the folders inside it, now and in the future", kind: .allowAlways),
            .init(id: "b", name: "OK", kind: .allowOnce), .init(id: "c", name: "ok", kind: .rejectOnce), .init(id: "d", name: " ", kind: .rejectAlways),
        ])
        try picture("hidden-and-long-names")

        openChat()
        start("t", input: long)
        ask("p", about: "t")
        try picture("out-of-view")

        openChat()
        ask("p", title: long)
        try picture("long-question")

        openChat()
        start("t", input: long)
        ask("p", about: "t")
        wait(0.5)
        store.route(.messageStart(itemID: "m", role: .agent))
        store.route(.messageDelta(itemID: "m", text: "after"))
        let show = try XCTUnwrap(showFrame())
        press(show)
        try picture("shown")
    }
}
#endif
