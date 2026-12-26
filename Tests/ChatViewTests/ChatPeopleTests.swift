// Tests/ChatViewTests/ChatPeopleTests.swift
//
// What the store does with items that arrive more than once, and with what people were doing when a
// session ends: typing, sending, or loading earlier history.

import Foundation
import XCTest
@_spi(ChatViewHost) @testable import ChatView

@MainActor
private final class PeopleSource: ChatContentSource {
    var config: Any? {
        didSet { configObserver?(config) }
    }
    private var configObserver: ((Any?) -> Void)?

    func observeChatContent(_ handler: @escaping (Any?) -> Void) -> ChatObservation {
        ChatObservation {}
    }

    func observeChatConfig(_ handler: @escaping (Any?) -> Void) -> ChatObservation {
        configObserver = handler
        handler(config)
        return ChatObservation { MainActor.assumeIsolated { self.configObserver = nil } }
    }
}

private final class PeopleTransport: ChatTransport, @unchecked Sendable {
    let events: AsyncStream<ChatEvent>
    private let continuation: AsyncStream<ChatEvent>.Continuation
    let capabilities: ChatTransportCapabilities
    private let lock = NSLock()
    private var recorded: [String] = []
    var commands: [String] { lock.withLock { recorded } }

    init(capabilities: ChatTransportCapabilities) {
        self.capabilities = capabilities
        var captured: AsyncStream<ChatEvent>.Continuation!
        self.events = AsyncStream { captured = $0 }
        self.continuation = captured
    }

    private(set) var primed: [[String]] = []
    private(set) var isStopped = false

    func start() async {}
    func stop() async {
        lock.withLock { isStopped = true }
        continuation.finish()
    }
    func primeHistory(_ messages: [ChatMessage]) { primed.append(messages.map(\.text)) }
    func send(_ command: ChatCommand) async {
        let text: String
        switch command {
        case .setTyping(let isTyping):           text = "typing \(isTyping)"
        case .resendMessage(let id):             text = "resend \(id)"
        case .sendMessage(_, nil, let localID):  text = "message \(localID)"
        case .sendMessage(_, let quoted?, let localID): text = "message \(localID) to \(quoted)"
        case .prompt:                            text = "prompt"
        case .loadEarlier(let id, _):            text = "load \(id)"
        default:                                 text = "\(command)"
        }
        lock.withLock { recorded.append(text) }
    }
}

@MainActor
final class ChatPeopleTests: XCTestCase {
    private let source = PeopleSource()
    private let protocolName = "people-\(UUID().uuidString)"
    private var transports: [PeopleTransport] = []
    /// Each entry as "type id", with "updated" when the host has it already.
    private var entries: [String] = []
    private var onEntry: ((String) -> Void)?
    private var onStop: (() -> Void)?
    private var onFinalized: (() -> Void)?
    /// For the transports after the first, when they are to be different from it.
    private var capabilitiesOfTheNext: ChatTransportCapabilities?

    private func makeStore(capabilities: ChatTransportCapabilities? = nil) -> ChatStore {
        let all = ChatTransportCapabilities(paging: true, typing: true, reactions: true, editing: true, deletion: true,
                                            replies: true, readReceipts: true, fileTransfer: true,
                                            messageIdentity: true, reportsConnectionState: true)
        capabilitiesOfTheNext = nil
        ChatTransportRegistry.shared.register(protocolName) { [weak self] _, _ in
            MainActor.assumeIsolated {
                let transport = PeopleTransport(capabilities: self?.capabilitiesOfTheNext ?? capabilities ?? all)
                self?.transports.append(transport)
                return transport
            }
        }
        let logger = SilentLogger()
        var configuration = ChatConfiguration(dictionary: ["features": ["replies": true, "editing": true, "deletion": true,
                                                                              "reactions": true]], logger: logger)
        configuration.emitsEntryEvents = true
        source.config = ["protocol": protocolName]
        let store = ChatStore(config: configuration, logger: logger, contentSource: source, hostEvents: { [weak self] event in
            if case .stop = event { self?.onStop?() }
            if case .messageFinalized = event { self?.onFinalized?() }
            guard case .entry(let json) = event, let self,
                  let entry = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any] else { return }
            let updated = entry["updated"] as? Bool == true ? " updated" : ""
            let line = "\(entry["type"] ?? "") \(entry["id"] ?? "-")\(updated)"
            self.entries.append(line)
            self.onEntry?(line)
        })
        store.start()
        addTeardownBlock { @MainActor in store.teardown() }
        return store
    }

    private struct SilentLogger: ChatLogger {
        func log(_ message: String, _ level: ChatLogLevel) {}
    }

    /// The store's commands begin on another thread, so a test names what it waits for. Without `isDone`, for what is not
    /// to come.
    private func settle(until isDone: () -> Bool = { true }) async {
        let end = ContinuousClock.now + .seconds(5)
        while !isDone(), ContinuousClock.now < end {
            try? await Task.sleep(for: .milliseconds(1))
        }
        for _ in 0..<20 { await Task.yield() }
    }

    private func switchTransport() {
        source.config = ["protocol": protocolName, "transport": ["model": "B"]]
    }

    private func message(_ id: String, _ text: String = "hi", role: ChatRole = .remote) -> ChatMessage {
        ChatMessage(id: id, role: role, text: text, isStreaming: false)
    }

    private func status(of store: ChatStore, at index: Int = 0) -> MessageStatus? {
        guard case .message(let message) = store.items[index] else { return nil }
        return message.status
    }

    private func text(of store: ChatStore, at index: Int = 0) -> String? {
        guard case .message(let message) = store.items[index] else { return nil }
        return message.text
    }

    // MARK: - Sending

    func testAMessageWithALocalIDWaitsForNoReply() async {
        let store = makeStore()
        store.send("hi")
        await settle { !transports[0].commands.isEmpty }
        XCTAssertEqual(transports[0].commands, ["message user-1"])
        XCTAssertFalse(store.awaitingReply)
    }

    func testAMessageWhoseChatIsClosedFromItsEntryFails() async {
        let store = makeStore()
        onEntry = { [weak self] _ in
            self?.onEntry = nil
            store.teardown()
        }
        store.send("hi")
        await settle()
        XCTAssertEqual(status(of: store), .failed)
        XCTAssertEqual(entries, ["message user-1", "message user-1 updated"])
        XCTAssertEqual(transports[0].commands, [])
    }

    func testAMessageWithoutAStatusGetsNoneWhenItsChatIsClosedFromItsEntry() {
        let store = makeStore(capabilities: ChatTransportCapabilities())
        onEntry = { _ in store.teardown() }
        store.send("hi")
        XCTAssertNil(status(of: store))
        XCTAssertEqual(entries, ["message user-1"])
    }

    func testARetryWhileTheChatIsClosedChangesNothing() {
        let store = makeStore()
        store.route(.fileAdded(ChatFile(id: "f1", role: .local, name: "a.pdf", transferStatus: .failed)))
        store.route(.messageReceived(ChatMessage(id: "m1", role: .local, text: "hi", isStreaming: false, status: .failed)))
        store.teardown()
        let before = (store.items, entries)

        store.resendMessage(itemID: "f1")
        store.resendMessage(itemID: "m1")

        XCTAssertEqual(store.items, before.0)
        XCTAssertEqual(entries, before.1)
    }

    // MARK: - Sending from inside a switch or close

    /// Something the end of a session closes, and tells the host of while the old transport is still there.
    private let openCall = ChatEvent.toolCall(ToolCallModel(id: "t", title: "Read", kind: .read, status: .inProgress, contentText: ""))

    private func onNextEntry(_ action: @escaping () -> Void) {
        onEntry = { [weak self] _ in
            self?.onEntry = nil
            action()
        }
    }

    func testMessagesSentFromInsideASwitchGoToTheNewTransportInOrder() async {
        let store = makeStore(capabilities: ChatTransportCapabilities())
        store.send("before")
        store.route(openCall)
        onNextEntry {
            store.send("one")
            store.send("two")
        }
        switchTransport()
        await settle { transports.map(\.commands.count) == [1, 2] }
        XCTAssertEqual(transports.map(\.commands), [["prompt"], ["prompt", "prompt"]])
        XCTAssertEqual(transports[1].primed, [["before"]], "each is a prompt, so it is not in the history too")
        XCTAssertTrue(store.awaitingReply)
    }

    func testAMessageSentWhileTheWaitingOnesGoOutComesAfterThem() async {
        let store = makeStore()
        store.route(openCall)
        capabilitiesOfTheNext = ChatTransportCapabilities(messageIdentity: true)
        onNextEntry { [weak self] in
            store.send("one")
            store.send("two")
            self?.onEntry = { line in
                guard line == "message user-1 updated" else { return }
                self?.onEntry = nil
                store.send("three")   // the host answers the first one that goes out
            }
        }
        switchTransport()
        await settle { transports[1].commands.count == 3 }
        XCTAssertEqual(transports[1].commands, ["message user-1", "message user-2", "message user-3"])
    }

    func testAMessageSentFromInsideASwitchFollowsAFurtherSwitch() async {
        let store = makeStore(capabilities: ChatTransportCapabilities())
        store.route(openCall)
        onNextEntry { [source, protocolName] in
            store.send("hi")
            source.config = ["protocol": protocolName, "transport": ["model": "C"]]
        }
        switchTransport()
        // A transport is stopped after what it was given, so nothing comes to the first two after that.
        await settle { transports.count == 3 && transports[..<2].allSatisfy(\.isStopped) && !transports[2].commands.isEmpty }
        XCTAssertEqual(transports.map(\.commands), [[], [], ["prompt"]])
    }

    func testAMessageSentFromInsideASwitchFailsWhenTheChatIsClosedThere() async {
        let store = makeStore()
        store.route(openCall)
        onNextEntry {
            store.send("hi")
            store.teardown()
        }
        switchTransport()
        await settle { transports.allSatisfy(\.isStopped) }
        XCTAssertEqual(status(of: store, at: 1), .failed)
        XCTAssertTrue(transports.allSatisfy { $0.commands.isEmpty })
        XCTAssertEqual(transports.map(\.isStopped), [true, true], "the chat stays closed")
    }

    func testAMessageSentFromInsideACloseFails() async {
        let store = makeStore()
        store.route(openCall)
        onNextEntry { store.send("hi") }
        store.teardown()
        await settle()
        XCTAssertEqual(status(of: store, at: 1), .failed)
        XCTAssertEqual(entries, ["toolCall t", "message user-1", "message user-1 updated"])
        XCTAssertEqual(transports[0].commands, [])
        XCTAssertFalse(store.awaitingReply)
    }

    func testARetryFromInsideASwitchGoesToTheNewTransportAndFromInsideACloseItFailsAgain() async {
        for id in ["m1", "f1"] {
            transports = []
            let store = makeStore()
            store.route(.messageReceived(ChatMessage(id: "m1", role: .local, text: "hi", isStreaming: false, status: .failed)))
            store.route(.fileAdded(ChatFile(id: "f1", role: .local, name: "a.pdf", transferStatus: .failed)))
            store.route(openCall)
            onNextEntry { store.resendMessage(itemID: id) }
            switchTransport()
            await settle { !transports[1].commands.isEmpty }
            XCTAssertEqual(transports.map(\.commands), [[], ["resend \(id)"]])

            store.route(.messageReceived(ChatMessage(id: "m1", role: .local, text: "hi", isStreaming: false, status: .failed)))
            store.route(.fileAdded(ChatFile(id: "f1", role: .local, name: "a.pdf", transferStatus: .failed)))
            store.route(.messageDelta(itemID: "open", text: "half"))
            onNextEntry { store.resendMessage(itemID: id) }
            store.teardown()
            await settle()
            XCTAssertEqual(transports[1].commands.count, 1, id)
            XCTAssertEqual(status(of: store), .failed, id)
            guard case .file(let file) = store.items[1] else { return XCTFail("not a file") }
            XCTAssertEqual(file.transferStatus, .failed, id)
        }
    }

    func testAMessageLosesItsStatusWhenItGoesToATransportThatReportsNone() async {
        for reports in [false, true] {
            entries = []
            transports = []
            let store = makeStore()
            store.route(openCall)
            capabilitiesOfTheNext = ChatTransportCapabilities(readReceipts: reports, messageIdentity: true)
            onNextEntry { store.send("hi") }
            switchTransport()
            await settle { !transports[1].commands.isEmpty }
            XCTAssertEqual(transports[1].commands, ["message user-1"])
            XCTAssertEqual(status(of: store, at: 1), reports ? .sending : nil)
            XCTAssertEqual(entries.last, reports ? "message user-1" : "message user-1 updated")
            store.teardown()
        }
    }

    func testAClosedChatFailsOnlyTheMessageItWasSending() throws {
        let other = ChatMessage(id: "user-1", role: .local, text: "another conversation", isStreaming: false, status: .sending)
        let transcript = String(decoding: try JSONEncoder().encode(ChatTranscript(items: [.message(other)])), as: UTF8.self)
        for isRetry in [false, true] {
            let store = makeStore()
            if isRetry {
                store.route(.messageReceived(ChatMessage(id: "user-1", role: .local, text: "hi", isStreaming: false, status: .failed)))
            }
            onNextEntry {
                store.reconcileRestoredContent(transcript)
                store.teardown()
            }
            if isRetry { store.resendMessage(itemID: "user-1") } else { store.send("hi") }
            XCTAssertEqual(store.items, [.message(other)], "retry: \(isRetry)")
        }
    }

    // MARK: - Typing

    func testWhoWasTypingIsForgottenWhenTheSessionEnds() {
        let store = makeStore()
        let typing = ChatEvent.typingChanged(isTyping: true, senderID: "p2", senderName: "Alex")
        store.route(typing)
        store.teardown()
        XCTAssertTrue(store.typingParticipants.isEmpty)
        store.start()
        XCTAssertTrue(store.typingParticipants.isEmpty)

        store.route(typing)
        switchTransport()
        XCTAssertTrue(store.typingParticipants.isEmpty)
    }

    func testANewTransportIsNotToldOfTheEndOfTypingItNeverHeardOf() async {
        let store = makeStore()
        store.notifyComposerActivity()
        await settle { !transports[0].commands.isEmpty }
        switchTransport()
        store.stopTypingSignal()
        await settle()
        XCTAssertEqual(transports[0].commands, ["typing true"])
        XCTAssertEqual(transports[1].commands, [])

        store.notifyComposerActivity()   // at once, although the last signal was a moment ago
        await settle { !transports[1].commands.isEmpty }
        XCTAssertEqual(transports[1].commands, ["typing true"])
    }

    // MARK: - Items that arrive again

    private let photo = ChatImageItem(id: "x", role: .remote, image: ChatImage(url: URL(string: "https://example.test/p.jpg")!))
    private let file = ChatFile(id: "x", role: .remote, name: "a.pdf", transferStatus: .completed)
    private let member = MemberEvent(id: "x", kind: .joined, subjectName: "Sam")
    private let call = CallEvent(id: "x", kind: .missedIncoming)

    private var oneOfEachKind: [(entry: String, event: ChatEvent)] {
        [("message x", .messageReceived(message("x"))), ("image x", .imageAdded(photo)), ("file x", .fileAdded(file)),
         ("memberEvent x", .memberEvent(member)), ("callEvent x", .callEvent(call))]
    }

    func testAnItemReceivedAgainUnchangedIsNotToldToTheHostAgain() {
        for (entry, event) in oneOfEachKind {
            entries = []
            let store = makeStore()
            store.route(event)
            store.route(event)
            XCTAssertEqual(store.items.count, 1, entry)
            XCTAssertEqual(entries, [entry])
        }
    }

    func testAnItemWithTheIDOfAnotherKindIsDropped() {
        for (entry, event) in oneOfEachKind {
            entries = []
            let store = makeStore()
            store.route(.system(text: "first"))
            let taken = message("x", role: .agent)
            store.route(entry == "message x" ? .imageAdded(photo) : .messageReceived(taken))
            let before = (store.items, entries)
            store.route(event)
            XCTAssertEqual(store.items, before.0, entry)
            XCTAssertEqual(entries, before.1, entry)
        }
    }

    func testAMemberLineOrCallReceivedAgainWithAChangeTakesItsPlace() {
        let store = makeStore()
        store.route(.callEvent(call))
        store.route(.callEvent(CallEvent(id: "x", kind: .completed)))
        XCTAssertEqual(store.items, [.callEvent(CallEvent(id: "x", kind: .completed))])
        XCTAssertEqual(entries, ["callEvent x", "callEvent x updated"])
    }

    func testAHistoryPageAddsOnlyWhatIsNotThere() {
        let store = makeStore()
        store.route(.messageReceived(message("m3")))
        store.route(.historyPage(items: ["m1", "m2", "m2", "m3"].map { .message(message($0)) }, hasMore: true))
        store.route(.historyPage(items: ["m0", "m1"].map { .message(message($0)) }, hasMore: false))
        XCTAssertEqual(store.items.map(\.id), ["m0", "m1", "m2", "m3"])
        XCTAssertFalse(store.hasEarlier)
    }

    func testAWholeMessageTakesThePlaceOfTheOneThatIsStreaming() async {
        let store = makeStore()
        store.route(.messageStart(itemID: "m1", role: .agent))
        store.route(.messageDelta(itemID: "m1", text: "par"))
        store.route(.messageReceived(message("m1", "whole", role: .agent)))
        try? await Task.sleep(nanoseconds: 120_000_000)   // the flush is due after 50 ms
        XCTAssertEqual(store.items, [.message(message("m1", "whole", role: .agent))])

        store.teardown()
        XCTAssertEqual(store.items, [.message(message("m1", "whole", role: .agent))])
        XCTAssertEqual(entries, ["message m1 updated"])
    }

    func testAWholeMessageKeepsItsTextWhenItsIDBelongedToAStreamingOne() async {
        let store = makeStore()
        store.route(.messageStart(itemID: "x", role: .agent))
        store.route(.messageDelta(itemID: "x", text: "half"))
        store.route(.messageIDConfirmed(localID: "x", serverID: "y"))
        store.route(.messageReceived(message("x", "whole")))
        try? await Task.sleep(nanoseconds: 120_000_000)   // the flush is due after 50 ms
        XCTAssertEqual(store.items.last, .message(message("x", "whole")))

        store.teardown()
        XCTAssertEqual(store.items.last, .message(message("x", "whole")))
        XCTAssertEqual(entries.filter { $0.hasPrefix("message x") }, ["message x"])
    }

    // MARK: - Streamed events for an item that is there

    private func waitForFlush() async {
        try? await Task.sleep(nanoseconds: 120_000_000)   // it is due after 50 ms
    }

    func testAMessageThatStartsAgainIsWrittenAnewInItsPlace() async {
        let store = makeStore()
        store.route(.messageReceived(message("x", "old")))
        store.route(.messageStart(itemID: "x", role: .remote))
        await waitForFlush()
        XCTAssertEqual(store.items.map(\.id), ["x"])
        XCTAssertEqual(text(of: store), "old", "until the new text comes")

        store.route(.messageDelta(itemID: "x", text: "new"))
        store.route(.messageEnd(itemID: "x", stopReason: "end_turn"))
        XCTAssertEqual(store.items, [.message(message("x", "new"))])
    }

    func testAMessageThatStartsAgainAndGetsNoTextKeepsTheOld() async {
        let store = makeStore()
        store.route(.messageReceived(message("x", "old")))
        store.route(.messageStart(itemID: "x", role: .remote))
        store.route(.messageDelta(itemID: "y", text: "another"))   // a flush looks at all that is open
        await waitForFlush()
        store.route(.messageEnd(itemID: "x", stopReason: nil))
        XCTAssertEqual(store.items.first, .message(message("x", "old")))
    }

    func testTextThatComesAfterTheWholeMessageIsDropped() async {
        let store = makeStore()
        store.route(.messageStart(itemID: "x", role: .remote))
        store.route(.messageDelta(itemID: "x", text: "who"))
        store.route(.messageReceived(message("x", "whole")))
        store.route(.messageDelta(itemID: "x", text: "le"))
        await waitForFlush()
        store.route(.messageEnd(itemID: "x", stopReason: "end_turn"))
        XCTAssertEqual(store.items, [.message(message("x", "whole"))])
        XCTAssertFalse(store.isStreaming)
    }

    func testAMessageOrTextWithTheIDOfAnotherKindIsDropped() {
        let store = makeStore()
        store.route(.imageAdded(photo))
        let before = (store.items, entries)
        store.route(.messageStart(itemID: "x", role: .agent))
        store.route(.messageDelta(itemID: "x", text: "a"))
        store.route(.thoughtDelta(itemID: "x", text: "a"))
        store.route(.messageEnd(itemID: "x", stopReason: "end_turn"))
        XCTAssertEqual(store.items, before.0)
        XCTAssertEqual(entries, before.1)
        XCTAssertFalse(store.isStreaming)
    }

    func testAThoughtThatGoesOnAfterItWasClosedStaysOne() {
        let store = makeStore()
        store.route(.thoughtDelta(itemID: "t", text: "one"))
        store.route(.permissionRequest(PermissionRequest(id: "p", toolCallID: nil, title: "Allow?", options: [])))
        store.route(.thoughtDelta(itemID: "t", text: " two"))
        store.route(.messageStart(itemID: "m", role: .agent))
        XCTAssertEqual(store.items.map(\.id), ["t", "m"])
        guard case .thought(let thought) = store.items[0] else { return XCTFail("not a thought") }
        XCTAssertEqual(thought.text, "one two")
        XCTAssertFalse(thought.isStreaming)
        XCTAssertEqual(entries, ["thought t", "thought t"])
    }

    func testTextOfAThoughtThatComesAfterItsTurnIsDropped() {
        let ends: [(String, (ChatStore) -> Void)] = [
            ("the end", { $0.route(.messageEnd(itemID: "m", stopReason: "end_turn")) }),
            ("a switch", { _ in self.switchTransport() }),
            ("a close", { $0.teardown() }),
        ]
        for (name, end) in ends {
            let store = makeStore()
            store.route(.thoughtDelta(itemID: "t", text: "one"))
            end(store)
            let items = store.items
            entries = []
            store.route(.thoughtDelta(itemID: "t", text: " two"))
            XCTAssertFalse(store.isStreaming, name)

            store.route(.thoughtDelta(itemID: "u", text: "next"))   // of the next turn
            store.route(.thoughtDelta(itemID: "t", text: " two"))
            store.route(.messageEnd(itemID: "n", stopReason: "end_turn"))
            XCTAssertEqual(Array(store.items.dropLast()), items, name)
            XCTAssertEqual(entries, ["thought u"], name)
        }
    }

    // MARK: - Tool calls

    private func call(_ id: String, _ title: String, _ status: ToolCallModel.Status) -> ToolCallModel {
        ToolCallModel(id: id, title: title, kind: .read, status: status, contentText: "")
    }

    private func update(_ id: String, _ status: ToolCallModel.Status) -> ChatEvent {
        .toolCallUpdate(ToolCallUpdate(id: id, status: status))
    }

    func testAToolCallWithTheIDOfAnOpenOneTakesItsPlace() {
        let store = makeStore()
        store.route(.toolCall(call("t", "one", .pending)))
        store.route(.messageReceived(message("m")))
        store.route(.toolCall(call("t", "two", .inProgress)))
        XCTAssertEqual(store.items, [.toolCall(call("t", "two", .inProgress)), .message(message("m"))])

        store.route(update("t", .completed))
        XCTAssertEqual(store.items.first, .toolCall(call("t", "two", .completed)))
        XCTAssertEqual(entries, ["message m", "toolCall t"])
    }

    func testAToolCallWithTheIDOfAnEndedOneGetsACardOfItsOwn() {
        let store = makeStore()
        store.route(.toolCall(call("t", "one", .completed)))
        store.route(.toolCall(call("t", "two", .pending)))
        store.route(.permissionRequest(PermissionRequest(id: "p", toolCallID: "t", title: "Allow?", options: [])))
        XCTAssertEqual(store.pendingPermissions.map(\.toolCallID), ["t-2"])
        store.route(.toolCall(call("t", "two again", .inProgress)))
        store.route(update("t", .failed))
        store.route(.toolCall(call("t", "three", .completed)))
        XCTAssertEqual(store.items, [
            .toolCall(call("t", "one", .completed)),
            .toolCall(call("t-2", "two again", .failed)),
            .toolCall(call("t-3", "three", .completed)),
        ])
        XCTAssertEqual(entries, ["toolCall t", "toolCall t-2", "toolCall t-3"])
    }

    func testAToolCallWithTheIDThatTheStoreGaveToAnotherOneGetsACardOfItsOwn() {
        let store = makeStore()
        store.route(.toolCall(call("t", "one", .completed)))
        store.route(.toolCall(call("t", "two", .pending)))
        store.route(.toolCall(call("t-2", "other", .pending)))
        store.route(update("t", .completed))
        store.route(update("t-2", .failed))
        XCTAssertEqual(store.items, [
            .toolCall(call("t", "one", .completed)),
            .toolCall(call("t-2", "two", .completed)),
            .toolCall(call("t-2-2", "other", .failed)),
        ])
    }

    func testAnotherTransportStartsAnewWithTheIDsOfToolCalls() {
        let store = makeStore()
        store.route(.toolCall(call("t", "one", .completed)))
        store.route(.toolCall(call("t", "two", .completed)))
        switchTransport()
        store.route(.permissionRequest(PermissionRequest(id: "p", toolCallID: "t", title: "Allow?", options: [])))
        XCTAssertEqual(store.pendingPermissions.map(\.toolCallID), ["t"])
        store.route(.toolCall(call("t", "three", .completed)))
        XCTAssertEqual(store.items.map(\.id), ["t", "t-2", "t-3"])
    }

    func testAToolCallAfterARestoreIsMatchedWithWhatWasRestored() {
        let store = makeStore()
        store.route(.toolCall(call("t", "one", .completed)))
        store.route(.toolCall(call("t", "two", .completed)))
        let saved: [String: Any] = ["type": "toolCall", "toolCall": [
            "id": "t", "title": "restored", "kind": "read", "status": "in_progress", "contentText": ""]]
        store.reconcileRestoredContent(["version": 2, "items": [saved]])
        store.route(update("t", .completed))
        store.route(.toolCall(call("t", "new", .completed)))
        XCTAssertEqual(store.items, [.toolCall(call("t", "restored", .completed)), .toolCall(call("t-2", "new", .completed))])
    }

    // MARK: - Permission requests

    private func request(_ id: String, _ title: String) -> ChatEvent {
        .permissionRequest(PermissionRequest(id: id, toolCallID: nil, title: title, options: []))
    }

    /// An answer names only the id, so with two of one id the answer to the first would count for the second too.
    func testARequestWithAWaitingIDTakesThePlaceOfTheFirst() {
        let store = makeStore()
        store.route(request("p", "List the files?"))
        store.route(request("q", "Read a file?"))
        store.route(request("p", "Delete the files?"))
        XCTAssertEqual(store.pendingPermissions.map(\.title), ["Delete the files?", "Read a file?"])
        store.respondToPermission("p", optionID: nil)
        XCTAssertEqual(store.pendingPermissions.map(\.id), ["q"])
    }

    func testStopDropsTheRequestsBeforeTheHostHearsOfIt() {
        let store = makeStore()
        store.route(request("p", "Allow?"))
        store.route(request("q", "Allow?"))
        var waiting: [Int] = []
        onStop = { [weak store] in waiting.append(store?.pendingPermissions.count ?? -1) }
        store.stop()
        XCTAssertEqual(waiting, [0])
        XCTAssertTrue(store.isStreaming, "the turn goes on until its transport ends it")

        // The agent waits for this one, and it can be stopped again.
        store.route(request("late", "Allow?"))
        XCTAssertEqual(store.pendingPermissions.map(\.id), ["late"])
        store.stop()
        XCTAssertEqual(waiting, [0, 0])
    }

    // MARK: - Ids of another kind

    func testAToolCallWithTheIDOfAnotherKindIsDropped() {
        let store = makeStore()
        store.route(.messageReceived(message("x")))
        store.route(.toolCall(call("x", "one", .completed)))
        XCTAssertEqual(store.items, [.message(message("x"))])
        XCTAssertEqual(entries, ["message x"])
        XCTAssertFalse(store.isStreaming)
    }

    func testAnImageOfAnAgentWithAnIDThatIsThereTakesItsPlaceOrIsDropped() {
        let store = makeStore()
        store.route(.image(itemID: "x", role: .remote, image: photo.image))
        store.route(.image(itemID: "x", role: .remote, image: photo.image))
        XCTAssertEqual(store.items, [.image(photo)])
        XCTAssertEqual(entries, ["image x"])

        store.route(.messageReceived(message("m")))
        store.route(.image(itemID: "m", role: .agent, image: photo.image))
        XCTAssertEqual(store.items, [.image(photo), .message(message("m"))])
        XCTAssertEqual(entries, ["image x", "message m"])
    }

    func testAStreamingMessageThatGetsAnotherIDKeepsItsTextAndEnds() async {
        let store = makeStore()
        store.route(.messageStart(itemID: "x", role: .agent))
        store.route(.messageDelta(itemID: "x", text: "one"))
        store.route(.messageIDConfirmed(localID: "x", serverID: "y"))
        await waitForFlush()
        XCTAssertEqual(text(of: store), "one")

        store.route(.messageDelta(itemID: "y", text: " two"))
        store.route(.messageEnd(itemID: "y", stopReason: "end_turn"))
        XCTAssertEqual(store.items, [.message(message("y", "one two", role: .agent))])
        XCTAssertEqual(entries, ["messageIdConfirmed y", "message y"])
    }

    func testAStreamingMessageThatTheServerHasDeliveredAlreadyLeavesNoTextBehind() async {
        let store = makeStore()
        store.route(.messageStart(itemID: "x", role: .agent))
        store.route(.messageDelta(itemID: "x", text: "half"))
        store.route(.messageReceived(message("y", "whole")))
        store.route(.messageIDConfirmed(localID: "x", serverID: "y"))
        store.route(.messageDelta(itemID: "x", text: "new"))   // the old id is free again
        store.route(.messageEnd(itemID: "x", stopReason: "end_turn"))
        XCTAssertEqual(store.items, [.message(message("y", "whole")), .message(message("x", "new", role: .agent))])
    }

    // MARK: - Ids

    /// Whom each message quotes.
    private func quotes(in store: ChatStore) -> [String?] {
        store.items.map { if case .message(let message) = $0 { message.replyTo?.itemID } else { nil } }
    }

    func testASentMessageHasTheTimeOfSendingUntilTheServerGivesOne() {
        let (sent, given) = ("2026-08-21T06:55:12Z", "2026-08-21T06:55:10Z")
        func times(in store: ChatStore) -> [String?] {
            store.items.map { if case .message(let message) = $0 { message.timestamp } else { nil } }
        }
        func delivered(_ id: String, _ time: String?) -> ChatEvent {
            .messageReceived(ChatMessage(id: id, role: .local, text: "a", isStreaming: false, timestamp: time, status: .sent))
        }
        for fromServer in [nil, given] {
            // Under the id of the chat, after the id has changed, and as an item of its own before that.
            let store = makeStore()
            store.now = { ChatTimestamp.parse(sent)! }
            store.send("a")
            XCTAssertEqual(times(in: store), [sent])
            store.route(delivered("user-1", fromServer))
            XCTAssertEqual(times(in: store), [fromServer ?? sent])

            store.send("a")
            store.route(.messageIDConfirmed(localID: "user-2", serverID: "x"))
            XCTAssertEqual(times(in: store).last, sent)
            store.route(delivered("x", fromServer))
            XCTAssertEqual(times(in: store).last, fromServer ?? sent)

            store.send("a")
            store.route(delivered("y", fromServer))
            store.route(.messageIDConfirmed(localID: "user-3", serverID: "y"))
            XCTAssertEqual(store.items.map(\.id), ["user-1", "x", "y"])
            XCTAssertEqual(times(in: store).last, fromServer ?? sent)
            store.teardown()
        }
    }

    func testASentMessageIsNotEarlierThanTheNewestTime() {
        let newest = "2026-08-22T00:00:01Z"
        for clock in ["2026-08-21T23:59:58Z", "2026-08-22T00:00:05Z"] {
            let store = makeStore()
            store.now = { ChatTimestamp.parse(clock)! }
            for (id, time) in [("a", newest), ("b", "2026-08-20T10:00:00Z")] {
                store.route(.messageReceived(ChatMessage(id: id, role: .remote, text: "a", isStreaming: false, timestamp: time)))
            }
            store.send("b")
            XCTAssertEqual(store.items.last?.timestamp, max(clock, newest))
            store.teardown()
        }
    }

    func testATimeMoreThanAnHourAheadDoesNotDateASentMessage() {
        let clock = "2026-08-22T00:00:00Z"
        for (ahead, expected) in [("2026-08-22T01:00:00Z", "2026-08-22T01:00:00Z"), ("2026-08-22T01:00:01Z", "2026-08-22T00:30:00Z"),
                                  ("2099-01-01T00:00:00Z", "2026-08-22T00:30:00Z")] {
            let store = makeStore()
            store.now = { ChatTimestamp.parse(clock)! }
            for (id, time) in [("a", "2026-08-22T00:30:00Z"), ("b", ahead)] {
                store.route(.messageReceived(ChatMessage(id: id, role: .remote, text: "a", isStreaming: false, timestamp: time)))
            }
            store.send("c")
            XCTAssertEqual(store.items.last?.timestamp, expected, "with \(ahead)")
            store.teardown()
        }
    }

    func testAnItemOfTheConversationBeforeHasNoEntry() {
        for loadsAnother in [true, false] {
            let store = makeStore()
            entries = []
            onFinalized = { [weak self] in
                self?.onFinalized = nil
                if loadsAnother {
                    store.reconcileRestoredContent(["version": 2, "items": [["type": "system", "id": "s", "text": "another conversation"]]])
                } else {
                    self?.switchTransport()
                }
            }
            store.route(.messageReceived(message("m")))
            XCTAssertEqual(store.items.map(\.id), [loadsAnother ? "s" : "m"])
            XCTAssertEqual(entries, loadsAnother ? [] : ["message m"])
            store.teardown()
        }
    }

    func testASentMessageOfTheConversationBeforeHasNoEntry() {
        for loadsAnother in [true, false] {
            let store = makeStore()
            entries = []
            onFinalized = { [weak self] in
                self?.onFinalized = nil
                if loadsAnother {
                    store.reconcileRestoredContent(["version": 2, "items": [["type": "system", "id": "s", "text": "another conversation"]]])
                } else {
                    self?.switchTransport()
                }
            }
            store.send("a")
            XCTAssertEqual(store.items.map(\.id), [loadsAnother ? "s" : "user-1"])
            XCTAssertEqual(entries, loadsAnother ? [] : ["message user-1"])
            store.teardown()
        }
    }

    func testARestoredMessageWithoutATimeStaysWithoutOne() {
        let store = makeStore()
        store.reconcileRestoredContent(["version": 2, "items": [["type": "message", "message": ["id": "m", "role": "local", "text": "a"]]]])
        guard case .message(let message)? = store.items.first else { return XCTFail("expected the message") }
        XCTAssertNil(message.timestamp)
    }

    func testAQuoteFollowsTheIDOfItsMessage() async {
        for isDeliveredAlready in [false, true] {
            transports = []
            entries = []
            let store = makeStore()
            store.send("a")
            store.send("b", replyTo: "user-1")
            store.send("c", replyTo: "user-1")
            store.send("d", replyTo: "user-2")
            XCTAssertEqual(quotes(in: store), [nil, "user-1", "user-1", "user-2"])
            if isDeliveredAlready { store.route(.messageReceived(message("y", "a", role: .local))) }
            entries = []
            var quotesInTheFirstEntry: [String?] = []
            onEntry = { [weak self] _ in
                self?.onEntry = nil
                quotesInTheFirstEntry = self?.quotes(in: store) ?? []
            }

            store.route(.messageIDConfirmed(localID: "user-1", serverID: "y"))
            XCTAssertEqual(quotes(in: store), quotesInTheFirstEntry, "all are changed before the host hears of any")
            XCTAssertEqual(quotes(in: store), isDeliveredAlready ? ["y", "y", "user-2", nil] : [nil, "y", "y", "user-2"])
            // The item of the server has no time, and gets the one of sending.
            XCTAssertEqual(entries, ["messageIdConfirmed y"] + (isDeliveredAlready ? ["message y updated"] : [])
                + ["message user-2 updated", "message user-3 updated"])

            // What was begun before.
            store.route(.reactionsChanged(itemID: "y", reactions: [Reaction(emoji: "+", count: 1, mine: true)]))
            store.route(.messageStatusChanged(itemID: "y", status: .failed))
            store.send("e", replyTo: "user-1")
            XCTAssertEqual(quotes(in: store).last, "y")
            store.editMessage(itemID: "user-1", newText: "new")
            store.deleteMessage(itemID: "user-1")
            store.toggleReaction(itemID: "user-1", emoji: "+")
            store.resendMessage(itemID: "user-1")
            await settle { transports[0].commands.count == 9 }
            XCTAssertEqual(transports[0].commands.suffix(5), [
                "message user-5 to y", "\(ChatCommand.editMessage(itemID: "y", newText: "new"))",
                "\(ChatCommand.deleteMessage(itemID: "y"))",
                "\(ChatCommand.toggleReaction(itemID: "y", emoji: "+", add: false))", "resend y",
            ])
            store.teardown()
        }
    }

    func testAnotherConversationDoesNotGetTheIDsOfTheOneBefore() {
        let store = makeStore()
        store.send("a")
        store.send("b", replyTo: "user-1")
        onEntry = { [weak self] line in
            guard line == "messageIdConfirmed y" else { return }
            self?.onEntry = nil
            store.reconcileRestoredContent(["version": 2, "items": [
                ["type": "message", "message": ["id": "user-2", "role": "remote", "text": "hi",
                                                "replyTo": ["itemID": "user-1", "excerpt": "old"]] as [String: Any]] as [String: Any],
                ["type": "message", "message": ["id": "y", "role": "remote", "text": "hi"]],
            ]])
        }
        store.route(.messageIDConfirmed(localID: "user-1", serverID: "y"))
        XCTAssertEqual(store.items.map(\.id), ["user-2", "y"])
        XCTAssertEqual(quotes(in: store), ["user-1", nil])
        XCTAssertEqual(entries.last, "messageIdConfirmed y", "nothing in the other conversation has changed")

        store.send("c", replyTo: "user-1")
        XCTAssertEqual(quotes(in: store), ["user-1", nil, nil], "nothing has this id here")
    }

    func testTheStoreDoesNotGiveOutAnIDThatWasReceivedOrConfirmed() {
        let store = makeStore()
        store.route(.messageReceived(message("user-7")))
        store.send("a")
        XCTAssertEqual(store.items.last?.id, "user-8")

        store.route(.messageIDConfirmed(localID: "user-8", serverID: "user-20"))
        store.send("b")
        XCTAssertEqual(store.items.last?.id, "user-21")
    }

    func testAnIDWithAHugeNumberDoesNotMoveTheStoresNumbers() {
        let store = makeStore()
        store.route(.messageReceived(message("user-\(Int.max)")))
        store.send("a")
        XCTAssertEqual(store.items.last?.id, "user-1")
    }

    // MARK: - The connection

    private func pageRequests(_ transport: Int) -> Int {
        transports[transport].commands.filter { $0.hasPrefix("load") }.count
    }

    func testALostConnectionForgetsTheRequestedPage() async {
        for state in [ChatConnectionState.reconnecting, .offline] {
            transports = []
            let store = makeStore()
            store.route(.messageReceived(message("top")))
            store.route(.connectionStateChanged(.connected))
            store.setNearTop(true)
            store.route(.connectionStateChanged(.connected))
            XCTAssertTrue(store.isLoadingEarlier)
            store.route(.connectionStateChanged(state))
            XCTAssertFalse(store.isLoadingEarlier, "\(state)")
            store.route(.connectionStateChanged(.connected))
            await settle { transports[0].commands.count == 2 }
            XCTAssertEqual(transports[0].commands, ["load top", "load top"])
            store.teardown()
        }
    }

    func testOlderItemsAreAskedForOnlyWhileThereIsAConnection() async {
        let store = makeStore()
        store.route(.messageReceived(message("top")))
        for state in [ChatConnectionState.connecting, .reconnecting, .offline] {
            store.route(.connectionStateChanged(state))
            store.setNearTop(true)
            await settle()
            XCTAssertEqual(pageRequests(0), 0, "\(state)")
            XCTAssertFalse(store.isLoadingEarlier, "\(state)")
        }
        store.route(.connectionStateChanged(.connected))
        store.route(.connectionStateChanged(.connected))
        await settle { pageRequests(0) == 1 }
        XCTAssertEqual(pageRequests(0), 1)

        store.route(.historyPage(items: [], hasMore: true))
        store.setNearTop(false)
        store.route(.connectionStateChanged(.connected))
        await settle()
        XCTAssertEqual(pageRequests(0), 1, "the reader has moved on")

        store.setNearTop(true)
        store.reconcileRestoredContent(["version": 2, "items": [["type": "system", "id": "s", "text": "another conversation"]]])
        store.route(.connectionStateChanged(.connected))
        await settle { pageRequests(0) == 2 }
        XCTAssertEqual(store.items.map(\.id), ["s"])
        XCTAssertEqual(pageRequests(0), 2, "it opens at its end")
    }

    func testATransportThatDoesNotReportItsConnectionIsAskedWhenItBegins() async {
        for closes in [false, true] {
            transports = []
            let store = makeStore(capabilities: ChatTransportCapabilities(paging: true))
            store.route(.messageReceived(message("top")))
            store.setNearTop(true)
            if closes {
                store.teardown()
                store.start()
            } else {
                switchTransport()
            }
            await settle { transports.allSatisfy { !$0.commands.isEmpty } }
            XCTAssertEqual(transports.map(\.commands), [["load top"], ["load top"]], "closes: \(closes)")
            XCTAssertTrue(store.isLoadingEarlier)
            store.teardown()
        }
    }
}
