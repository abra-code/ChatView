// Tests/HostTests/ChatViewHostTests.swift
//
// A chat without ChatView's own view: what a view outside this package needs is there, and works. No @testable import
// here, or the test would prove nothing.

#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif
import Observation
import XCTest
@_spi(ChatViewHost) import ChatView

private final class Source: ChatContentSource {
    private let content: String
    private let config: [String: Any]?

    init(content: String, config: [String: Any]? = nil) {
        self.content = content
        self.config = config
    }

    func observeChatContent(_ handler: @escaping (Any?) -> Void) -> ChatObservation {
        handler(content)
        return ChatObservation {}
    }

    func observeChatConfig(_ handler: @escaping (Any?) -> Void) -> ChatObservation {
        handler(config)
        return ChatObservation {}
    }
}

private final class SilentTransport: ChatTransport, @unchecked Sendable {
    let events: AsyncStream<ChatEvent>
    let capabilities = ChatTransportCapabilities(reactions: true, editing: true, deletion: true, replies: true)
    private let continuation: AsyncStream<ChatEvent>.Continuation

    init() {
        (events, continuation) = AsyncStream.makeStream(of: ChatEvent.self)
    }

    func start() async {}

    func send(_ command: ChatCommand) async {
        if case .prompt = command {
            continuation.yield(.permissionRequest(PermissionRequest(id: "ask", toolCallID: nil, title: "May I?", options: [
                .init(id: "yes", name: "Yes", kind: .allowOnce), .init(id: "no", name: "Yes", kind: .rejectOnce),
            ])))
        }
    }

    func stop() async {
        continuation.finish()
    }
}

@MainActor
final class ChatViewHostTests: XCTestCase {
    private let content = """
        {"version": 2, "items": [
            {"type": "message", "message": {"id": "1", "role": "remote", "senderName": "Ana", "text": "Shall I bring the tent?", "isStreaming": false,
                                            "timestamp": "2026-07-10T15:00:00Z", "reactions": [{"emoji": "\u{1F44D}", "count": 1, "mine": true}]}},
            {"type": "message", "message": {"id": "2", "role": "local", "text": "The tent, please.", "isStreaming": false, "timestamp": "2026-07-12T15:00:00Z"}}
        ]}
        """

    private func waitUntil(_ isTrue: () -> Bool) async throws {
        for _ in 0..<500 where !isTrue() {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(isTrue())
    }

    func testAConversationIsRead() throws {
        let configuration = ChatConfiguration(alignment: .dual)
        let source = Source(content: content)   // the store does not keep it
        let store = ChatStore(configuration: configuration, logger: ConsoleChatLogger(), contentSource: source, hostEvents: nil)
        store.start()
        defer { withExtendedLifetime(source) { store.teardown() } }
        XCTAssertEqual(store.items.count, 2)
        XCTAssertFalse(store.isConfigured)

        let senders = ChatSenders(store.participants, configuration)
        let rows = DualRowContext.rows(store.items, senders)
        XCTAssertEqual(rows.map(\.isSelf), [false, true])
        XCTAssertEqual(rows.map(\.info.startsNewDay).last, true)
        XCTAssertEqual(rows.first?.item.reactions.first?.emoji, "\u{1F44D}")
        XCTAssertEqual(rows.first?.item.timestamp, "2026-07-10T15:00:00Z")
        XCTAssertNotNil(rows.first?.timestamp.map { ChatDateFormat.daySeparator($0) })
        XCTAssertEqual(ChatReplyTarget(store.items[0], senders)?.title, "Replying to Ana")
    }

    func testASearch() throws {
        let source = Source(content: content)
        let store = ChatStore(configuration: ChatConfiguration(), logger: ConsoleChatLogger(), contentSource: source, hostEvents: nil)
        store.start()
        defer { withExtendedLifetime(source) { store.teardown() } }
        store.presentFind()
        store.setFindQuery("tent")
        XCTAssertTrue(store.find.isPresented)
        XCTAssertEqual(store.find.summary, "1 of 2")
        store.findNext()
        XCTAssertEqual(store.find.current?.itemID, "2")
        XCTAssertEqual(store.find.ranges(for: "2", field: .body)?.current, 0)
        store.dismissFind()
        XCTAssertFalse(store.find.isPresented)
    }

    func testAMessageAndAPermission() async throws {
        ChatTransportRegistry.shared.register("host-test") { _, _ in SilentTransport() }
        var events: [String] = []
        let configuration = ChatConfiguration(features: .init(reactions: true, editing: true, deletion: true, replies: true))
        let source = Source(content: content, config: ["protocol": "host-test"])
        let store = ChatStore(configuration: configuration, logger: ConsoleChatLogger(),
                              contentSource: source,
                              hostEvents: { events.append("\($0)") })
        store.start()
        defer { withExtendedLifetime(source) { store.teardown() } }
        XCTAssertTrue(store.isConfigured && store.isConnectionReady)
        XCTAssertTrue(store.canReact && store.canReply && store.canEditMessages && store.canDeleteMessages)

        #if !canImport(Darwin)
        let isTold = expectation(description: "a change is reported")
        withObservationTracking { _ = store.items } onChange: { isTold.fulfill() }
        #endif
        store.draft = "Hello"
        store.submitDraft()
        #if !canImport(Darwin)
        await fulfillment(of: [isTold], timeout: 5)
        #endif
        XCTAssertEqual(store.items.count, 3)
        XCTAssertEqual(store.draft, "")
        XCTAssertTrue(events.contains("send"), "\(events)")

        try await waitUntil { !store.pendingPermissions.isEmpty }
        let request = try XCTUnwrap(store.pendingPermissions.first)
        XCTAssertEqual(ChatPermissionText.labels(of: request.options), ["Yes - Allows it this time", "Yes - Rejects it this time"])
        store.respondToPermission(request.id, optionID: "yes")
        XCTAssertTrue(store.pendingPermissions.isEmpty)
    }

    func testWhichPicturesShowAtOnce() {
        let url = URL(string: "https://a.example/not-in-the-cache.png")!
        XCTAssertTrue(ChatPicturePolicy(remoteImages: .automatic).showsAtOnce(url))
        XCTAssertFalse(ChatPicturePolicy(remoteImages: .onClick).showsAtOnce(url))
        XCTAssertFalse(ChatPicturePolicy(remoteImages: .never).showsAtOnce(url))
    }

    func testAFileOnAnotherComputer() {
        // A path of the kind that can name another computer. This one is of this computer, so a test that fails asks no other.
        let url = URL(string: "file:////./C:/no-such-folder/a.png")!
        XCTAssertTrue(ChatPicturePolicy(remoteImages: .automatic).showsAtOnce(url), "nothing is refused by itself")
        XCTAssertFalse(ChatPicturePolicy(remoteImages: .automatic) { _ in false }.showsAtOnce(url), "a host's refusal holds for it too")
        XCTAssertFalse(ChatPicturePolicy(remoteImages: .onClick).showsAtOnce(url))
        XCTAssertFalse(ChatPicturePolicy(remoteImages: .never).showsAtOnce(url))
    }

    func testAToolCallAndItsTexts() {
        let call = ToolCallModel(id: "t", title: "Edit", kind: .edit, status: .pending, contentText: "",
                                 diff: ToolCallDiff(path: "notes.txt", oldText: "a", newText: "b"))
        XCTAssertTrue(call.hasDetail(showsDiff: true))
        XCTAssertTrue(ToolCallCoverage().isWhole(call, showsDiff: true), "the change of a file can be judged on every system")
        XCTAssertEqual(ChatPermissionText.notice(isQuestionCut: false, areOptionsCut: false, call: .init(isOpen: true, isWhole: true, isInView: true)), "")
        XCTAssertEqual(ChatVisibleText.visible("a\u{202E}b"), "a<U+202E>b")
        XCTAssertLessThan(ToolDetailLimits.preview.text, ToolDetailLimits.asked.text)
        XCTAssertEqual(SlashCommandMenu.matches(draft: "/he", commands: [SlashCommand(name: "help", description: "")]).map(\.name), ["help"])
        XCTAssertEqual(ChatPicturePolicy(remoteImages: .onClick).mode(for: URL(string: "https://a.example/b.png")!), ChatConfiguration.RemoteImages.onClick.richText)
        XCTAssertNil(ChatDualText.typing([]))
    }
}
