// Tests/ChatViewTests/ChatConfigInjectionTests.swift
//
// Tests for the host-injected operational-config seam (states["config"]). The Chat
// element takes its protocol + transport NOT from the document but from a runtime
// injection into states["config"] (the same @Published states channel as the
// states["content"] restore). The store DEFERS building the transport until the config
// first resolves to a VIABLE one; after that an IDENTICAL injection is deduped while a
// DIFFERENT viable one re-configures in place (tear down + attach + re-prime from the
// loaded items - the host-driven model switch). Until configured the element is inert
// (isConfigured == false, no transport); readOnly never builds a transport.

import XCTest
@_spi(ChatViewHost) @testable import ChatView

private final class InjectionTestLogger: ChatLogger {
    func log(_ message: String, _ level: ChatLogLevel) {}
}

/// A fake ChatContentSource that drives states["config"] (and states["content"]) the way the
/// engine's ViewModel does: assigning `config` delivers it to observers, and a new observer receives
/// the current value immediately (matching the @Published semantics the store relies on).
@MainActor
private final class FakeConfigSource: ChatContentSource {
    var content: Any? {
        didSet { contentObservers.values.forEach { $0(content) } }
    }
    var config: Any? {
        didSet { configObservers.values.forEach { $0(config) } }
    }
    private var contentObservers: [Int: (Any?) -> Void] = [:]
    private var configObservers: [Int: (Any?) -> Void] = [:]
    private var nextID = 0

    init(config: Any? = nil) {
        self.config = config
    }

    func observeChatContent(_ handler: @escaping (Any?) -> Void) -> ChatObservation {
        nextID += 1
        let id = nextID
        contentObservers[id] = handler
        handler(content)
        return ChatObservation { MainActor.assumeIsolated { self.contentObservers[id] = nil } }
    }

    func observeChatConfig(_ handler: @escaping (Any?) -> Void) -> ChatObservation {
        nextID += 1
        let id = nextID
        configObservers[id] = handler
        handler(config)
        return ChatObservation { MainActor.assumeIsolated { self.configObservers[id] = nil } }
    }
}

/// A mutable build counter shared with a test factory so a test can prove how many times the
/// transport was built (the freeze: a frozen element must not rebuild on a later config change).
private final class BuildCounter: @unchecked Sendable {
    var count = 0
    /// The `model` of every config a factory was called with, in order - which is the only
    /// outside-visible record of WHICH configs were applied and in what sequence.
    var models: [String] = []
}

/// A no-op transport a test factory returns; its event stream never emits (the store just drains it).
/// It records every primeHistory payload so a test can assert the store's restore -> prime wiring.
private final class FakeInjectTransport: ChatTransport, @unchecked Sendable {
    let events: AsyncStream<ChatEvent>
    private let continuation: AsyncStream<ChatEvent>.Continuation
    private let lock = NSLock()
    private var _primed: [[ChatMessage]] = []
    private var _reserved: [[String]] = []
    /// Every primeHistory call's payload, in order (the store primes on attach and on each restore).
    var primedHistories: [[ChatMessage]] { lock.withLock { _primed } }
    /// Every reserveIDs call's id list, in order (the store reserves alongside each prime).
    var reservedIDs: [[String]] { lock.withLock { _reserved } }
    let capabilities: ChatTransportCapabilities
    init(capabilities: ChatTransportCapabilities = ChatTransportCapabilities()) {
        self.capabilities = capabilities
        var captured: AsyncStream<ChatEvent>.Continuation!
        self.events = AsyncStream { captured = $0 }
        self.continuation = captured
    }
    func start() async {}
    private var _commands: [ChatCommand] = []
    var commands: [ChatCommand] { lock.withLock { _commands } }
    func send(_ command: ChatCommand) async { lock.withLock { _commands.append(command) } }
    func stop() async { continuation.finish() }
    func primeHistory(_ messages: [ChatMessage]) { lock.withLock { _primed.append(messages) } }
    func reserveIDs(seen ids: [String]) { lock.withLock { _reserved.append(ids) } }
}

/// Captures the transport instance a factory builds, so a test can inspect it afterwards.
private final class TransportBox: @unchecked Sendable {
    var transport: FakeInjectTransport?
}

/// Collects the JSON envelopes carried by `.entry` host events - the channel a persisting host
/// journals from, and the one a re-configuration mid-answer must not leave a hole in.
private final class InjectionEntrySink: @unchecked Sendable {
    private let lock = NSLock()
    private var jsons: [String] = []
    /// What a persisting host does INSIDE the entry it is handed: writes a state back. The entry
    /// channel is synchronous, so whatever this does happens in the middle of the branch that
    /// fired it.
    var onEntry: ((String) -> Void)?
    /// How many `.messageFinalized` events came with the entries.
    var finalizedCount = 0
    /// Called with every host event, before anything else is done with it.
    var onEvent: ((ChatHostEvent) -> Void)?
    func add(_ json: String) {
        lock.withLock { jsons.append(json) }
        onEntry?(json)
    }
    func rawJSONs() -> [String] { lock.withLock { jsons } }
    /// The `"type":"..."` of every envelope, in the order they fired.
    func types() -> [String] {
        rawJSONs().compactMap { json in
            guard let data = json.data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                return nil
            }
            return object["type"] as? String
        }
    }
}

/// Remembers what was scheduled and never runs it.
@MainActor
private final class RecordingScheduler: ChatScheduler {
    private(set) var keys: [String] = []
    let now = Date(timeIntervalSince1970: 0)
    func schedule(_ key: String, after delay: TimeInterval, _ body: @escaping @MainActor () -> Void) {
        keys.append(key)
    }
    func cancel(_ key: String) { keys.removeAll { $0 == key } }
}

@MainActor
final class ChatConfigInjectionTests: XCTestCase {

    private func makeStore(properties: [String: Any] = [:], source: FakeConfigSource,
                          entrySink: InjectionEntrySink? = nil,
                          scheduler: RecordingScheduler? = nil) -> ChatStore {
        let logger = InjectionTestLogger()
        var configuration = ChatConfiguration(dictionary: properties, logger: logger)
        configuration.emitsEntryEvents = entrySink != nil
        var hostEvents: ChatHostEventSink?
        if let entrySink {
            hostEvents = { event in
                entrySink.onEvent?(event)
                if case .entry(let json) = event {
                    entrySink.add(json)
                } else if case .messageFinalized = event {
                    entrySink.finalizedCount += 1
                }
            }
        }
        return ChatStore(config: configuration, logger: logger, contentSource: source,
                         scheduler: scheduler, hostEvents: hostEvents)
    }

    // NOTE: ChatStore holds `contentSource` WEAKLY (the engine's ViewModel owns the store's lifetime,
    // not vice versa - a strong ref would retain-cycle). So every test must keep a STRONG local `source`
    // alive across start(), exactly as the engine keeps the ViewModel alive; passing the fake inline
    // would let it deallocate before the subscription fires.

    func testInertWithNoConfigInjected() {
        let source = FakeConfigSource()   // no states["config"]
        let store = makeStore(source: source)
        store.start()
        XCTAssertFalse(store.isConfigured, "with no states[\"config\"] injected, the element stays inert (no transport)")
    }

    func testLocalConfigBuildsTransport() {
        let source = FakeConfigSource(config: ["protocol": "local"])
        let store = makeStore(source: source)
        store.start()
        XCTAssertTrue(store.isConfigured, "an injected local config builds the built-in transport")
        store.teardown()
    }

    func testMissingProtocolDefaultsToLocal() {
        let source = FakeConfigSource(config: ["transport": ["echo": true]])
        let store = makeStore(source: source)
        store.start()
        XCTAssertTrue(store.isConfigured, "a config object without a protocol defaults to local and is viable")
        store.teardown()
    }

    func testReadOnlyNeverBuildsTransportEvenWhenConfigInjected() {
        let source = FakeConfigSource(config: ["protocol": "local"])
        let store = makeStore(properties: ["readOnly": true], source: source)
        store.start()
        XCTAssertFalse(store.isConfigured, "readOnly is a viewer mode: no transport even when a config is injected")
    }

    func testNotYetViableConfigDefersThenBuildsOnCompleterConfig() {
        struct MissingKey: Error {}
        let name = "inject-test-needs-key-\(UUID().uuidString)"
        ChatTransportRegistry.shared.register(name) { config, _ in
            guard config.settings["key"] != nil else { throw MissingKey() }
            return FakeInjectTransport()
        }
        let source = FakeConfigSource(config: ["protocol": name])   // registered but incomplete -> not viable
        let store = makeStore(source: source)
        store.start()
        XCTAssertFalse(store.isConfigured, "a registered-but-incomplete config does not build or freeze; the element stays inert")

        source.config = ["protocol": name, "transport": ["key": "v"]]   // the host completes the config
        XCTAssertTrue(store.isConfigured, "when a completer config arrives, the deferred transport builds")
        store.teardown()
    }

    func testIdenticalConfigReinjectionIsIgnored() {
        let counter = BuildCounter()
        let name = "inject-test-dedup-\(UUID().uuidString)"
        ChatTransportRegistry.shared.register(name) { _, _ in
            counter.count += 1
            return FakeInjectTransport()
        }
        let source = FakeConfigSource(config: ["protocol": name, "transport": ["key": "v"]])
        let store = makeStore(source: source)
        store.start()
        XCTAssertTrue(store.isConfigured)
        XCTAssertEqual(counter.count, 1, "the first viable config builds the transport once")

        // The observation re-delivers on every states change: an IDENTICAL config must not rebuild.
        source.config = ["protocol": name, "transport": ["key": "v"]]
        XCTAssertEqual(counter.count, 1, "re-injecting the same resolved config is a no-op")
        store.teardown()
    }

    func testChangedConfigReconfiguresAndReprimesFromItems() {
        let counter = BuildCounter()
        let box = TransportBox()
        let name = "inject-test-reconfig-\(UUID().uuidString)"
        ChatTransportRegistry.shared.register(name) { _, _ in
            counter.count += 1
            let transport = FakeInjectTransport()
            box.transport = transport
            return transport
        }
        let source = FakeConfigSource(config: ["protocol": name, "transport": ["model": "A"]])
        let store = makeStore(source: source)
        store.start()
        source.content = ChatTranscript(items: [
            .message(ChatMessage(id: "u1", role: .local, text: "q", isStreaming: false)),
        ])
        XCTAssertEqual(counter.count, 1)

        // A DIFFERENT viable config re-configures in place (the host-driven model switch):
        // a new transport is built, and attach() re-primes it from the loaded items so the
        // conversation carries over.
        source.config = ["protocol": name, "transport": ["model": "B"]]
        XCTAssertEqual(counter.count, 2, "a changed config tears down the old transport and builds the new one")
        XCTAssertEqual(box.transport?.primedHistories.last?.map(\.id), ["u1"],
                       "the re-configured transport is seeded with the loaded conversation")
        store.teardown()
    }

    // MARK: - Restore primes the transport wire history (continue-in seam)

    private func registerPrimingTransport(_ box: TransportBox) -> String {
        let name = "prime-test-\(UUID().uuidString)"
        ChatTransportRegistry.shared.register(name) { _, _ in
            let transport = FakeInjectTransport()
            box.transport = transport
            return transport
        }
        return name
    }

    func testRestorePrimesTheTransportWithLoadedMessages() {
        let box = TransportBox()
        let source = FakeConfigSource(config: ["protocol": registerPrimingTransport(box)])
        let store = makeStore(source: source)
        store.start()   // builds + attaches the transport (primes an empty history)
        XCTAssertTrue(store.isConfigured)

        source.content = ChatTranscript(items: [
            .message(ChatMessage(id: "u1", role: .local, text: "earlier question", isStreaming: false)),
            .thought(ChatMessage(id: "t1", role: .agent, text: "thinking", isStreaming: false)),
            .message(ChatMessage(id: "a1", role: .agent, text: "earlier answer", isStreaming: false)),
        ])

        let primed = box.transport?.primedHistories.last ?? []
        XCTAssertEqual(primed.map(\.id), ["u1", "a1"],
                       "restoring a transcript primes the transport with its MESSAGE items (thoughts/tool cards omitted)")
        XCTAssertEqual(primed.map(\.role), [.local, .agent])

        let reserved = box.transport?.reservedIDs.last ?? []
        XCTAssertEqual(reserved, ["u1", "t1", "a1"],
                       "restore reserves EVERY loaded id (including the thought t1, which primeHistory omits) so a continued turn cannot reuse one")
        store.teardown()
    }

    func testNewChatClearPrimesAnEmptyWire() {
        let box = TransportBox()
        let source = FakeConfigSource(config: ["protocol": registerPrimingTransport(box)])
        let store = makeStore(source: source)
        store.start()
        source.content = ChatTranscript(items: [.message(ChatMessage(id: "u1", role: .local, text: "q", isStreaming: false))])
        XCTAssertEqual(box.transport?.primedHistories.last?.count, 1)
        // A New Chat injects an empty transcript -> the transport is primed with an empty wire.
        source.content = ChatTranscript(items: [])
        XCTAssertEqual(box.transport?.primedHistories.last?.count, 0,
                       "a cleared transcript primes an empty wire history, so the next turn starts fresh")
        store.teardown()
    }

    // MARK: - The transient "prime" directive (Read Only restore: display without context)

    /// The injected transcript JSON with a "prime" key riding on it, as MLXChat's restore
    /// scripts emit it (the key is transient: ChatTranscript's codec drops it, so it never
    /// reaches persistence). `prime` is true / false / the string "defer" / nil (key omitted).
    private func transcriptJSON(items: [ChatItem], prime: Any?) throws -> String {
        let data = try JSONEncoder().encode(ChatTranscript(items: items))
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        if let prime {
            object["prime"] = prime
        }
        let out = try JSONSerialization.data(withJSONObject: object)
        return try XCTUnwrap(String(data: out, encoding: .utf8))
    }

    private let restoreItems: [ChatItem] = [
        .message(ChatMessage(id: "u1", role: .local, text: "earlier question", isStreaming: false)),
        .message(ChatMessage(id: "a1", role: .agent, text: "earlier answer", isStreaming: false)),
    ]

    func testPrimeFalseRestoreDisplaysItemsButPrimesEmpty() throws {
        let box = TransportBox()
        let source = FakeConfigSource(config: ["protocol": registerPrimingTransport(box)])
        let store = makeStore(source: source)
        store.start()

        source.content = try transcriptJSON(items: restoreItems, prime: false)
        XCTAssertEqual(store.items.count, 2, "a Read Only restore still displays the transcript")
        XCTAssertEqual(box.transport?.primedHistories.last?.count, 0,
                       "\"prime\": false seeds an EMPTY wire history (fresh context) while the transcript displays")
        XCTAssertEqual(box.transport?.reservedIDs.last, ["u1", "a1"],
                       "id reservation is collision safety, independent of the prime directive")
        store.teardown()
    }

    func testSameTranscriptWithFlippedPrimeFlagIsNotDeduped() throws {
        let box = TransportBox()
        let source = FakeConfigSource(config: ["protocol": registerPrimingTransport(box)])
        let store = makeStore(source: source)
        store.start()

        source.content = try transcriptJSON(items: restoreItems, prime: false)
        XCTAssertEqual(box.transport?.primedHistories.last?.count, 0)
        // The user reopens the SAME conversation, now choosing Resume: the identical
        // transcript with a flipped flag must re-apply, not be swallowed by the dedup.
        source.content = try transcriptJSON(items: restoreItems, prime: true)
        XCTAssertEqual(box.transport?.primedHistories.last?.map(\.id), ["u1", "a1"],
                       "re-injecting the same transcript with a flipped prime flag re-applies and primes the messages")
        store.teardown()
    }

    func testAbsentPrimeKeyDefaultsToPrimingMessages() throws {
        let box = TransportBox()
        let source = FakeConfigSource(config: ["protocol": registerPrimingTransport(box)])
        let store = makeStore(source: source)
        store.start()

        source.content = try transcriptJSON(items: restoreItems, prime: nil)
        XCTAssertEqual(box.transport?.primedHistories.last?.map(\.id), ["u1", "a1"],
                       "no prime key -> context follows display (the documented default), pinning existing behavior")
        store.teardown()
    }

    // MARK: - The "defer" directive (seamless browsing: display now, prime on the next send)

    func testDeferredRestorePrimesOnSendNotOnLoad() throws {
        let box = TransportBox()
        let source = FakeConfigSource(config: ["protocol": registerPrimingTransport(box)])
        let store = makeStore(source: source)
        store.start()
        let attachPrimes = box.transport?.primedHistories.count ?? 0

        source.content = try transcriptJSON(items: restoreItems, prime: "defer")
        XCTAssertEqual(store.items.count, 2, "a deferred restore still displays the transcript")
        XCTAssertEqual(box.transport?.primedHistories.count, attachPrimes,
                       "\"prime\": \"defer\" must not touch the agent on load - browsing is free")
        XCTAssertEqual(box.transport?.reservedIDs.last, ["u1", "a1"],
                       "id reservation still happens on a deferred restore (collision safety)")
        XCTAssertEqual(store.contextState, .pending, "the indicator reports the context loads on the next message")

        store.send("continue")
        XCTAssertEqual(box.transport?.primedHistories.last?.map(\.id), ["u1", "a1"],
                       "the first send replays the displayed conversation before the prompt")
        XCTAssertEqual(store.contextState, .synced)
        store.teardown()
    }

    func testBrowsingAwayAndBackSkipsTheRePrime() throws {
        let box = TransportBox()
        let source = FakeConfigSource(config: ["protocol": registerPrimingTransport(box)])
        let store = makeStore(source: source)
        store.start()

        source.content = try transcriptJSON(items: restoreItems, prime: true)   // conversation A, primed
        let primeCount = box.transport?.primedHistories.count
        let otherItems: [ChatItem] = [
            .message(ChatMessage(id: "x1", role: .local, text: "another conversation", isStreaming: false)),
        ]
        source.content = try transcriptJSON(items: otherItems, prime: "defer")  // browse B: agent untouched
        XCTAssertEqual(store.contextState, .pending)
        source.content = try transcriptJSON(items: restoreItems, prime: "defer") // back to A
        XCTAssertEqual(store.contextState, .synced,
                       "the agent still holds A, so returning to it is already synced")
        store.send("go on")
        XCTAssertEqual(box.transport?.primedHistories.count, primeCount,
                       "sending into the conversation the agent already holds fires no re-prime")
        store.teardown()
    }

    func testReconfigureAfterDeferredRestoreDefersToTheNextSend() throws {
        // The host-driven model switch after a deferred restore: the NEW transport (a fresh
        // agent) is not primed eagerly either - the conversation carries over on the next send.
        let counter = BuildCounter()
        let box = TransportBox()
        let name = "inject-test-reconfig-defer-\(UUID().uuidString)"
        ChatTransportRegistry.shared.register(name) { _, _ in
            counter.count += 1
            let transport = FakeInjectTransport()
            box.transport = transport
            return transport
        }
        let source = FakeConfigSource(config: ["protocol": name, "transport": ["model": "A"]])
        let store = makeStore(source: source)
        store.start()
        source.content = try transcriptJSON(items: restoreItems, prime: "defer")

        source.config = ["protocol": name, "transport": ["model": "B"]]
        XCTAssertEqual(counter.count, 2)
        XCTAssertEqual(box.transport?.primedHistories.count, 0,
                       "the re-configured transport is not primed eagerly under a deferred directive")
        XCTAssertEqual(store.contextState, .pending)
        store.send("carry on")
        XCTAssertEqual(box.transport?.primedHistories.last?.map(\.id), ["u1", "a1"],
                       "the switched agent inherits the conversation with the first send")
        store.teardown()
    }

    func testSupersededTurnTerminalDoesNotDowngradeARestoredContext() throws {
        // A restore lands while a turn is streaming: the restore path sets the truthful
        // context state, and the superseded turn's terminal messageEnd (stopReason
        // "cancelled", always the next terminal on the ordered event stream) must NOT
        // re-run the turn-end bookkeeping - it would downgrade a correct .synced to
        // .pending and force a wasted duplicate prime on the next send.
        let box = TransportBox()
        let source = FakeConfigSource(config: ["protocol": registerPrimingTransport(box)])
        let store = makeStore(source: source)
        store.start()

        store.route(.messageStart(itemID: "turn-1", role: .agent))   // a turn is in flight
        source.content = try transcriptJSON(items: restoreItems, prime: true)   // restore mid-turn
        XCTAssertEqual(store.contextState, .synced, "the resume restore primes and syncs")
        let primeCount = box.transport?.primedHistories.count

        store.route(.messageEnd(itemID: "turn-1", stopReason: "cancelled"))     // superseded turn resolves
        XCTAssertEqual(store.contextState, .synced,
                       "the superseded turn's terminal must not downgrade the restored state")
        store.send("continue")
        XCTAssertEqual(box.transport?.primedHistories.count, primeCount,
                       "no duplicate prime: the send after the restore trusts the synced snapshot")

        // A REAL cancellation (no restore in between) still marks the context unknown.
        store.route(.messageStart(itemID: "turn-2", role: .agent))
        store.route(.messageEnd(itemID: "turn-2", stopReason: "cancelled"))
        XCTAssertEqual(store.contextState, .pending,
                       "a genuinely cancelled turn leaves a partial exchange agent-side; the next send re-primes")
        store.teardown()
    }

    func testTransportBuiltAfterRestorePrimesFromLoadedItems() {
        // Content restored BEFORE a viable config exists: the transport does not exist yet, so the
        // restore cannot prime it. When the config later builds the transport, attach() must prime
        // it from the already-loaded items (else a continue would drop the pre-config history).
        let box = TransportBox()
        let name = registerPrimingTransport(box)
        let source = FakeConfigSource()                     // no config yet
        source.content = ChatTranscript(items: [
            .message(ChatMessage(id: "u1", role: .local, text: "before config", isStreaming: false)),
        ])
        let store = makeStore(source: source)
        store.start()                                       // loads content; no transport built yet
        XCTAssertNil(box.transport, "no transport is built until a viable config arrives")

        source.config = ["protocol": name]                  // now the transport builds + attaches
        let primed = box.transport?.primedHistories.last ?? []
        XCTAssertEqual(primed.map(\.id), ["u1"],
                       "attach() primes the freshly built transport from the transcript restored before it existed")
        store.teardown()
    }

    // MARK: - A re-configuration finalizes the turn it interrupts

    func testAConfigChangeMidAnswerFinalizesThePartialAnswerFirst() {
        // The host cannot see a turn in flight - nothing on its channel says so - and the agent
        // writing this answer is about to be SIGTERMed, so no messageEnd is ever coming for it.
        // What the user has already read has to survive into the journal and into what the new
        // agent is primed with, or the transcript and the record disagree about a switch the user
        // watched happen.
        let counter = BuildCounter()
        let box = TransportBox()
        let sink = InjectionEntrySink()
        let name = "inject-test-midanswer-\(UUID().uuidString)"
        ChatTransportRegistry.shared.register(name) { _, _ in
            counter.count += 1
            let transport = FakeInjectTransport()
            box.transport = transport
            return transport
        }
        let source = FakeConfigSource(config: ["protocol": name, "transport": ["model": "A"]])
        let store = makeStore(source: source, entrySink: sink)
        store.start()
        store.route(.messageStart(itemID: "a1", role: .agent))
        store.route(.messageDelta(itemID: "a1", text: "partial"))
        XCTAssertTrue(store.isStreaming, "the turn is in flight when the switch arrives")
        XCTAssertEqual(sink.types(), [], "nothing has been journaled yet: the answer is still streaming")

        source.config = ["protocol": name, "transport": ["model": "B"]]

        XCTAssertEqual(counter.count, 2, "the changed config still builds the new transport")
        guard case .message(let finalized)? = store.items.first(where: {
            if case .message(let message) = $0 { return message.id == "a1" }
            return false
        }) else {
            return XCTFail("the partial answer must still be in the transcript: \(store.items)")
        }
        XCTAssertEqual(finalized.text, "partial", "the buffered text is flushed into the item, not dropped")
        XCTAssertFalse(finalized.isStreaming, "and the item stops streaming: no spinner under the new transport")
        XCTAssertEqual(sink.types(), ["message"], "exactly one entry fires for the interrupted answer")
        XCTAssertTrue(sink.rawJSONs().first?.contains("partial") == true,
                      "the entry carries the text the user read: \(sink.rawJSONs())")
        XCTAssertFalse(store.isStreaming)
        XCTAssertFalse(store.awaitingReply)
        XCTAssertEqual(box.transport?.primedHistories.last?.map(\.id), ["a1"],
                       "the new transport is primed with the interrupted turn")
        XCTAssertEqual(box.transport?.primedHistories.last?.map(\.text), ["partial"],
                       "and with its TEXT: the id alone is there whether the answer was finalized or dropped")
        store.teardown()
    }

    func testAConfigChangeBetweenTurnsFiresNoEntry() {
        // The ordinary switch, and the one that must stay byte-identical to what it always did:
        // nothing is streaming, so nothing is finalized and no entry is invented.
        let box = TransportBox()
        let sink = InjectionEntrySink()
        let name = "inject-test-betweenturns-\(UUID().uuidString)"
        ChatTransportRegistry.shared.register(name) { _, _ in
            let transport = FakeInjectTransport()
            box.transport = transport
            return transport
        }
        let source = FakeConfigSource(config: ["protocol": name, "transport": ["model": "A"]])
        let store = makeStore(source: source, entrySink: sink)
        store.start()
        store.route(.messageStart(itemID: "a1", role: .agent))
        store.route(.messageDelta(itemID: "a1", text: "done"))
        store.route(.messageEnd(itemID: "a1", stopReason: "end_turn"))
        XCTAssertEqual(sink.types(), ["message"], "the finished turn journaled itself")

        source.config = ["protocol": name, "transport": ["model": "B"]]

        XCTAssertEqual(sink.types(), ["message"], "the switch adds no second entry for an already-closed turn")
        XCTAssertEqual(store.items.count, 1, "and invents no item")
        store.teardown()
    }

    func testAThoughtOnlyTurnIsClosedByAConfigChange() {
        // A thought has no end event of its own - it ends when the next item or the turn does -
        // so a switch during one is the case a message-shaped finalization would miss entirely.
        let sink = InjectionEntrySink()
        let name = "inject-test-thought-\(UUID().uuidString)"
        ChatTransportRegistry.shared.register(name) { _, _ in FakeInjectTransport() }
        let source = FakeConfigSource(config: ["protocol": name, "transport": ["model": "A"]])
        let store = makeStore(source: source, entrySink: sink)
        store.start()
        store.route(.thoughtDelta(itemID: "t1", text: "thinking it over"))

        source.config = ["protocol": name, "transport": ["model": "B"]]

        guard case .thought(let thought)? = store.items.first else {
            return XCTFail("the thought must still be in the transcript: \(store.items)")
        }
        XCTAssertEqual(thought.text, "thinking it over", "its buffered text is applied")
        XCTAssertFalse(thought.isStreaming, "and it stops streaming")
        XCTAssertEqual(sink.types(), ["thought"], "the thought's entry fires, once")
        store.teardown()
    }

    func testAnOpenToolCallIsFailedByAConfigChange() {
        // The card spins until something terminal reaches it, and the agent that would have sent
        // that update is gone. Failing it is the honest end: the call did happen, and it did not
        // finish.
        let sink = InjectionEntrySink()
        let name = "inject-test-toolcall-\(UUID().uuidString)"
        ChatTransportRegistry.shared.register(name) { _, _ in FakeInjectTransport() }
        let source = FakeConfigSource(config: ["protocol": name, "transport": ["model": "A"]])
        let store = makeStore(source: source, entrySink: sink)
        store.start()
        store.route(.toolCall(ToolCallModel(id: "tool1", title: "Read", kind: .read,
                                            status: .inProgress, contentText: "")))
        XCTAssertEqual(sink.types(), [], "a running call journals nothing yet")

        source.config = ["protocol": name, "transport": ["model": "B"]]

        guard case .toolCall(let call)? = store.items.first else {
            return XCTFail("the tool call must still be in the transcript: \(store.items)")
        }
        XCTAssertEqual(call.status, .failed, "the card stops spinning")
        XCTAssertFalse(call.contentText.isEmpty, "and says why")
        XCTAssertEqual(sink.types(), ["toolCall"], "its entry fires so the journal has the call")
        store.teardown()
    }

    func testAnInterruptedTurnIsClosedInTranscriptOrder() {
        // A persisting host folds entries in FIRST-SEEN order, so closing all the thoughts and
        // then all the tool calls would reopen the conversation with the tool card underneath the
        // answer that came after it on screen.
        let sink = InjectionEntrySink()
        let name = "inject-test-order-\(UUID().uuidString)"
        ChatTransportRegistry.shared.register(name) { _, _ in FakeInjectTransport() }
        let source = FakeConfigSource(config: ["protocol": name, "transport": ["model": "A"]])
        let store = makeStore(source: source, entrySink: sink)
        store.start()
        // A tool call still running with a thought opened after it - an ordinary ACP sequence, and
        // the one arrangement that tells an ordered close from a kind-ordered one. (A messageStart
        // cannot follow: routing one closes open thoughts on the spot, before any switch.)
        store.route(.toolCall(ToolCallModel(id: "tool1", title: "Read", kind: .read,
                                            status: .inProgress, contentText: "")))
        store.route(.thoughtDelta(itemID: "t1", text: "still going"))
        XCTAssertEqual(sink.types(), [], "neither has ended on its own")

        source.config = ["protocol": name, "transport": ["model": "B"]]

        XCTAssertEqual(sink.types(), ["toolCall", "thought"],
                       "the entries fire in the order the items sit in the transcript, not by kind")
        store.teardown()
    }

    func testTeardownMidAnswerFinalizesItToo() {
        // The view disappearing is the same abandonment as a switch - the transport is stopped and
        // the turn will never end - and the store outlives it, so the conversation the user comes
        // back to is the one this leaves behind.
        let sink = InjectionEntrySink()
        let name = "inject-test-teardown-\(UUID().uuidString)"
        ChatTransportRegistry.shared.register(name) { _, _ in FakeInjectTransport() }
        let source = FakeConfigSource(config: ["protocol": name, "transport": ["model": "A"]])
        let store = makeStore(source: source, entrySink: sink)
        store.start()
        store.route(.messageStart(itemID: "a1", role: .agent))
        store.route(.messageDelta(itemID: "a1", text: "half an answer"))

        store.teardown()

        guard case .message(let finalized)? = store.items.first else {
            return XCTFail("the partial answer must survive the teardown: \(store.items)")
        }
        XCTAssertEqual(finalized.text, "half an answer")
        XCTAssertFalse(finalized.isStreaming, "and must not come back still spinning")
        XCTAssertEqual(sink.types(), ["message"], "the host is told, once")
    }


    func testAHostRestoringFromAnEntryDoesNotClobberTheItemsItBringsBack() {
        // The entry channel is synchronous: a host that answers by re-injecting states["content"]
        // replaces `items` in the MIDDLE of the close. What was open when the pass started may be
        // finished by the time its turn comes - and a tool call that came back COMPLETED, with its
        // real output, must not be overwritten with "failed" and reported to the host as failed.
        let sink = InjectionEntrySink()
        let name = "inject-test-restore-\(UUID().uuidString)"
        ChatTransportRegistry.shared.register(name) { _, _ in FakeInjectTransport() }
        let source = FakeConfigSource(config: ["protocol": name, "transport": ["model": "A"]])
        let store = makeStore(source: source, entrySink: sink)
        store.start()
        store.route(.messageStart(itemID: "a1", role: .agent))
        store.route(.messageDelta(itemID: "a1", text: "partial"))
        store.route(.toolCall(ToolCallModel(id: "tool1", title: "Read", kind: .read,
                                            status: .inProgress, contentText: "")))
        // A SECOND open message, after the tool call, so the restore lands while items further
        // down the pass are still waiting their turn - which is where a stale verdict does its
        // damage.
        store.route(.messageStart(itemID: "a2", role: .agent))
        store.route(.messageDelta(itemID: "a2", text: "half of the second"))
        // The host answers the FIRST entry with the transcript as it has now persisted it: the
        // tool call completed, and both answers final.
        sink.onEntry = { json in
            guard json.contains("\"type\":\"message\"") else { return }
            MainActor.assumeIsolated {
                sink.onEntry = nil
                source.content = ChatTranscript(items: [
                    .message(ChatMessage(id: "a1", role: .agent, text: "partial", isStreaming: false)),
                    .toolCall(ToolCallModel(id: "tool1", title: "Read", kind: .read,
                                            status: .completed, contentText: "the real output")),
                    .message(ChatMessage(id: "a2", role: .agent, text: "the persisted answer", isStreaming: false)),
                ])
            }
        }

        source.config = ["protocol": name, "transport": ["model": "B"]]

        guard store.items.count == 3, case .toolCall(let call) = store.items[1],
              case .message(let second) = store.items[2] else {
            return XCTFail("the restored transcript must be what stands: \(store.items)")
        }
        XCTAssertEqual(call.status, .completed, "a call the restore brought back finished must not be failed by the close")
        XCTAssertEqual(call.contentText, "the real output", "nor have its output replaced by a reason")
        XCTAssertEqual(second.text, "the persisted answer",
                       "nor a message the restore brought back final be overwritten with a buffer from before it")
        XCTAssertEqual(sink.types(), ["message"], "and the host is told about none of it a second time")
        store.teardown()
    }

    func testAConfigInjectedFromInsideTheSwitchIsAppliedAfterIt() {
        // The config subscription re-delivers on EVERY states change, so a host that writes any
        // state from inside an entry lands back in reconcileConfig mid-branch. That injection is
        // held, not dropped: if it names a different transport, the element must end up on the one
        // the host asked for last.
        let counter = BuildCounter()
        let box = TransportBox()
        let sink = InjectionEntrySink()
        let name = "inject-test-reentrant-\(UUID().uuidString)"
        ChatTransportRegistry.shared.register(name) { config, _ in
            counter.count += 1
            counter.models.append(config.settings["model"] as? String ?? "?")
            let transport = FakeInjectTransport()
            box.transport = transport
            return transport
        }
        let source = FakeConfigSource(config: ["protocol": name, "transport": ["model": "A"]])
        let store = makeStore(source: source, entrySink: sink)
        store.start()
        store.route(.messageStart(itemID: "a1", role: .agent))
        store.route(.messageDelta(itemID: "a1", text: "partial"))
        sink.onEntry = { _ in
            MainActor.assumeIsolated {
                sink.onEntry = nil
                source.config = ["protocol": name, "transport": ["model": "C"]]
            }
        }

        source.config = ["protocol": name, "transport": ["model": "B"]]

        XCTAssertEqual(counter.models, ["A", "B", "C"],
                       "the config that arrived mid-switch is applied after it, not dropped: \(counter.models)")
        store.teardown()
    }


    func testAHostThatKeepsChangingTheConfigMidSwitchIsCappedRatherThanRecursing() {
        // Each held injection is applied from a LOOP, not from the frame that held it: applying one
        // fires entries into host code that can hold the next, so a recursive drain would grow the
        // stack with the host's chattiness. A host whose configs never repeat - a nonce in the
        // transport dict, so the dedup never catches it - would run that stack into the ground.
        let counter = BuildCounter()
        let sink = InjectionEntrySink()
        let name = "inject-test-runaway-\(UUID().uuidString)"
        ChatTransportRegistry.shared.register(name) { config, _ in
            counter.count += 1
            counter.models.append(config.settings["model"] as? String ?? "?")
            return FakeInjectTransport()
        }
        let source = FakeConfigSource(config: ["protocol": name, "transport": ["model": "A"]])
        let store = makeStore(source: source, entrySink: sink)
        store.start()
        store.route(.messageStart(itemID: "a1", role: .agent))
        store.route(.messageDelta(itemID: "a1", text: "partial"))
        // The host that never settles: every entry it is handed provokes a fresh transcript with
        // an open item in it AND a config it has never sent before.
        var round = 0
        sink.onEntry = { _ in
            MainActor.assumeIsolated {
                round += 1
                source.content = ChatTranscript(items: [
                    .message(ChatMessage(id: "r\(round)", role: .agent, text: "open", isStreaming: true)),
                ])
                source.config = ["protocol": name, "transport": ["model": "round-\(round)"]]
            }
        }

        source.config = ["protocol": name, "transport": ["model": "B"]]

        XCTAssertLessThanOrEqual(counter.count, 10,
                                 "the chase is capped: \(counter.count) transports built for \(counter.models)")
        XCTAssertGreaterThan(counter.count, 2, "and it does chase - the held injections are applied, not dropped")
        store.teardown()
    }
    // MARK: - A host that acts from inside an entry which an event handler fires before it is done

    /// Returns a started store on model "A" and the closure that switches it to another model.
    private func makeSwitchableStore(sink: InjectionEntrySink, scheduler: RecordingScheduler? = nil,
                                     capabilities: ChatTransportCapabilities = ChatTransportCapabilities())
        -> (store: ChatStore, source: FakeConfigSource, switchTo: (String) -> Void) {
        let name = "inject-test-handler-\(UUID().uuidString)"
        ChatTransportRegistry.shared.register(name) { _, _ in FakeInjectTransport(capabilities: capabilities) }
        let source = FakeConfigSource(config: ["protocol": name, "transport": ["model": "A"]])
        let store = makeStore(source: source, entrySink: sink, scheduler: scheduler)
        store.start()
        return (store, source, { source.config = ["protocol": name, "transport": ["model": $0]] })
    }

    /// Runs `answer` inside the next entry only.
    private func onNextEntry(of sink: InjectionEntrySink, _ answer: @escaping @MainActor () -> Void) {
        sink.onEntry = { _ in
            MainActor.assumeIsolated {
                sink.onEntry = nil
                answer()
            }
        }
    }

    /// The events that close an open thought before they add something of their own.
    private let eventsThatCloseAThought: [ChatEvent] = [
        .messageStart(itemID: "a2", role: .agent),
        .toolCall(ToolCallModel(id: "tool1", title: "Read", kind: .read, status: .inProgress, contentText: "")),
        .permissionRequest(PermissionRequest(id: "p1", toolCallID: nil, title: "Allow?", options: [])),
    ]

    func testASwitchFromTheThoughtThatAMessageEndClosesEndsTheTurnOnce() {
        let sink = InjectionEntrySink()
        let (store, source, switchTo) = makeSwitchableStore(sink: sink)
        store.route(.messageStart(itemID: "a1", role: .agent))
        store.route(.messageDelta(itemID: "a1", text: "answer"))
        store.route(.thoughtDelta(itemID: "t1", text: "hm"))
        onNextEntry(of: sink) { switchTo("B") }

        store.route(.messageEnd(itemID: "a1", stopReason: "cancelled"))

        XCTAssertEqual(sink.types(), ["thought", "message"])
        XCTAssertEqual(sink.finalizedCount, 1)
        // The old turn was canceled, which says nothing about the new session: it was primed with
        // this transcript.
        XCTAssertEqual(store.contextState, .synced)
        withExtendedLifetime(source) { store.teardown() }
    }

    func testASwitchFromTheMessageThatEndsItsTurnLeavesTheNewSessionAlone() {
        let sink = InjectionEntrySink()
        let (store, source, switchTo) = makeSwitchableStore(sink: sink)
        store.route(.messageStart(itemID: "a1", role: .agent))
        store.route(.messageDelta(itemID: "a1", text: "answer"))
        onNextEntry(of: sink) { switchTo("B") }

        store.route(.messageEnd(itemID: "a1", stopReason: "cancelled"))

        XCTAssertEqual(sink.types(), ["message"])
        XCTAssertEqual(sink.finalizedCount, 1)
        XCTAssertEqual(store.contextState, .synced)
        withExtendedLifetime(source) { store.teardown() }
    }

    func testASwitchOrTeardownFromTheThoughtThatAnEventClosesDropsTheEvent() {
        for tearsDown in [false, true] {
            let sink = InjectionEntrySink()
            let (store, source, switchTo) = makeSwitchableStore(sink: sink)
            for (round, event) in eventsThatCloseAThought.enumerated() {
                store.route(.thoughtDelta(itemID: "t\(round)", text: "hm"))
                onNextEntry(of: sink) { tearsDown ? store.teardown() : switchTo("B\(round)") }

                store.route(event)

                XCTAssertEqual(store.items.map(\.id), (0...round).map { "t\($0)" }, "\(event)")
                XCTAssertTrue(store.pendingPermissions.isEmpty, "\(event)")
                XCTAssertFalse(store.isStreaming, "\(event)")
                store.start()
            }
            withExtendedLifetime(source) { store.teardown() }
        }
    }

    func testASwitchFromAReceivedItemSchedulesNoReadMarkOnTheNewTransport() {
        let sink = InjectionEntrySink()
        let scheduler = RecordingScheduler()
        let (store, source, switchTo) = makeSwitchableStore(
            sink: sink, scheduler: scheduler, capabilities: ChatTransportCapabilities(readReceipts: true))
        let received: [ChatEvent] = [
            .messageReceived(ChatMessage(id: "m1", role: .remote, text: "hi", isStreaming: false)),
            .imageAdded(ChatImageItem(id: "i1", role: .remote, image: ChatImage(url: URL(string: "https://example.com/a.png")!))),
            .fileAdded(ChatFile(id: "f1", role: .remote, name: "a.pdf")),
            .memberEvent(MemberEvent(id: "e1", kind: .joined)),
            .callEvent(CallEvent(id: "c1", kind: .completed)),
        ]
        for (round, event) in received.enumerated() {
            onNextEntry(of: sink) { switchTo("B\(round)") }
            store.route(event)
            XCTAssertEqual(scheduler.keys, [], "\(event)")
        }
        store.route(.messageReceived(ChatMessage(id: "m2", role: .remote, text: "hi", isStreaming: false)))
        XCTAssertEqual(scheduler.keys.count, 1, "without a switch a received message schedules one")
        withExtendedLifetime(source) { store.teardown() }
    }

    private func ownMessage(_ id: String) -> ChatMessage {
        ChatMessage(id: id, role: .local, text: id, isStreaming: false, status: .sent)
    }

    private func statuses(_ store: ChatStore) -> [MessageStatus?] {
        store.items.map { item in
            guard case .message(let message) = item else { return nil }
            return message.status
        }
    }

    func testASwitchDuringAStatusWatermarkStopsIt() {
        let sink = InjectionEntrySink()
        let (store, source, switchTo) = makeSwitchableStore(sink: sink)
        ["o1", "o2", "o3"].forEach { store.route(.messageReceived(ownMessage($0))) }
        onNextEntry(of: sink) { switchTo("B") }

        store.route(.messageStatusWatermark(status: .read, upToItemID: "o3"))

        XCTAssertEqual(statuses(store), [.read, .sent, .sent])
        withExtendedLifetime(source) { store.teardown() }
    }

    func testARestoreDuringAStatusWatermarkAppliesItToTheSameMessagesOnly() {
        let sink = InjectionEntrySink()
        let (store, source, _) = makeSwitchableStore(sink: sink)
        ["o1", "o2", "o3"].forEach { store.route(.messageReceived(ownMessage($0))) }
        // Shorter than before, and with another message where o2 was.
        let restored = [ownMessage("o3"), ownMessage("o9")].map(ChatItem.message)
        onNextEntry(of: sink) { source.content = ChatTranscript(items: restored) }

        store.route(.messageStatusWatermark(status: .read, upToItemID: "o3"))

        XCTAssertEqual(statuses(store), [.read, .sent])
        store.teardown()
    }

    func testARestoreFromTheThoughtThatAMessageStartClosesKeepsTheEvent() {
        // Not a switch: the transport is the same one, and it still ends the message it has started.
        let sink = InjectionEntrySink()
        let (store, source, _) = makeSwitchableStore(sink: sink)
        store.route(.thoughtDelta(itemID: "t1", text: "hm"))
        let restored = ChatItem.message(ChatMessage(id: "r1", role: .agent, text: "restored", isStreaming: false))
        onNextEntry(of: sink) { source.content = ChatTranscript(items: [restored]) }

        store.route(.messageStart(itemID: "a2", role: .agent))
        store.route(.messageDelta(itemID: "a2", text: "late"))
        store.route(.messageEnd(itemID: "a2", stopReason: "cancelled"))

        XCTAssertEqual(store.items, [restored, .message(ChatMessage(id: "a2", role: .agent, text: "late", isStreaming: false))])
        XCTAssertFalse(store.isStreaming)
        XCTAssertEqual(store.contextState, .synced, "the end of a superseded turn does not count")
        store.teardown()
    }

    // MARK: - A host that acts from inside the entry of a call the user made

    /// A store whose transports are all kept, so a test can see what each one was given.
    private func makeRecordedStore(sink: InjectionEntrySink, properties: [String: Any] = [:],
                                   scheduler: RecordingScheduler? = nil,
                                   capabilities: @escaping @Sendable (String) -> ChatTransportCapabilities = { _ in ChatTransportCapabilities() })
        -> (store: ChatStore, source: FakeConfigSource, built: BuiltTransports, switchTo: (String) -> Void) {
        let name = "inject-test-recorded-\(UUID().uuidString)"
        let built = BuiltTransports()
        ChatTransportRegistry.shared.register(name) { config, _ in
            let transport = FakeInjectTransport(capabilities: capabilities(config.settings["model"] as? String ?? ""))
            built.all.append(transport)
            return transport
        }
        let source = FakeConfigSource(config: ["protocol": name, "transport": ["model": "A"]])
        let store = makeStore(properties: properties, source: source, entrySink: sink, scheduler: scheduler)
        store.start()
        return (store, source, built, { source.config = ["protocol": name, "transport": ["model": $0]] })
    }

    private final class BuiltTransports: @unchecked Sendable {
        var all: [FakeInjectTransport] = []
        var last: FakeInjectTransport { all[all.count - 1] }
        var lastPrimedIDs: [[String]] { last.primedHistories.map { $0.map(\.id) } }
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

    private func texts(_ transport: FakeInjectTransport) -> [String] {
        transport.commands.map { command in
            switch command {
            case .prompt(let text): return "prompt \(text)"
            case .cancel: return "cancel"
            case .resendMessage(let id): return "resend \(id)"
            default: return "\(command)"
            }
        }
    }

    private func restored(prime: Any, _ messages: [(id: String, text: String)]) -> [String: Any] {
        ["version": 1, "prime": prime, "items": messages.map {
            ["type": "message", "message": ["id": $0.id, "role": "agent", "text": $0.text]] as [String: Any]
        }]
    }

    func testASwitchFromTheSentMessageGivesItToTheNewAgentOnceAsThePrompt() async {
        let sink = InjectionEntrySink()
        let (store, source, built, switchTo) = makeRecordedStore(sink: sink)
        source.content = restored(prime: true, [("m0", "hi")])
        let isTheMoment: [(ChatHostEvent) -> Bool] = [
            { if case .send = $0 { return true } else { return false } },
            { if case .messageFinalized = $0 { return true } else { return false } },
            { if case .entry = $0 { return true } else { return false } },
        ]
        var known = ["m0"]
        for (round, matches) in isTheMoment.enumerated() {
            sink.onEvent = { event in
                guard matches(event) else { return }
                sink.onEvent = nil
                MainActor.assumeIsolated { switchTo("B\(round)") }
            }

            store.send("question \(round)")
            await settle { !texts(built.last).isEmpty }

            XCTAssertEqual(built.lastPrimedIDs, [known])
            XCTAssertEqual(texts(built.last), ["prompt question \(round)"])
            XCTAssertFalse(texts(built.all[built.all.count - 2]).contains("prompt question \(round)"))
            XCTAssertTrue(store.awaitingReply)
            XCTAssertEqual(store.contextState, .synced)
            known.append("user-\(round + 1)")   // from now on it is history like any other
        }
        store.teardown()
    }

    func testASwitchFromTheSentMessageHonorsThePrimeDirective() async {
        for (prime, primed, state) in [("defer" as Any, ["m0"], ChatContextState.synced), (false as Any, [], .fresh)] {
            let sink = InjectionEntrySink()
            let (store, source, built, switchTo) = makeRecordedStore(sink: sink)
            source.content = restored(prime: prime, [("m0", "hi")])
            onNextEntry(of: sink) { switchTo("B") }

            store.send("question")
            await settle { !texts(built.last).isEmpty }

            XCTAssertEqual(built.lastPrimedIDs, [primed], "\(prime)")
            XCTAssertEqual(texts(built.last), ["prompt question"], "\(prime)")
            XCTAssertEqual(store.contextState, state, "\(prime)")
            store.teardown()
        }
        // With nothing on screen but the message itself, an empty context is in sync.
        let sink = InjectionEntrySink()
        let (store, source, _, switchTo) = makeRecordedStore(sink: sink)
        source.content = restored(prime: false, [])
        onNextEntry(of: sink) { switchTo("B") }
        store.send("question")
        XCTAssertEqual(store.contextState, .synced)
        store.teardown()
    }

    func testARestoreFromTheSentMessageDoesNotPrimeItEither() async {
        // A host that writes the conversation back with the message it was just told about.
        for prime in [true as Any, "defer" as Any] {
            let sink = InjectionEntrySink()
            let (store, source, built, _) = makeRecordedStore(sink: sink)
            let content = restored(prime: prime, [("m0", "hi"), ("user-1", "question")])
            onNextEntry(of: sink) { source.content = content }

            store.send("question")
            await settle { !texts(built.last).isEmpty }

            XCTAssertEqual(built.lastPrimedIDs.last, ["m0"], "\(prime)")
            XCTAssertEqual(texts(built.last), ["prompt question"], "\(prime)")
            store.teardown()
        }
        // Another conversation may have a message of its own under the same id.
        let sink = InjectionEntrySink()
        let (store, source, built, _) = makeRecordedStore(sink: sink)
        let other = restored(prime: true, [("user-1", "something else")])
        onNextEntry(of: sink) { source.content = other }
        store.send("question")
        XCTAssertEqual(built.lastPrimedIDs.last, ["user-1"])
        store.teardown()
    }

    func testATeardownFromTheSentMessageLeavesNothingWaiting() async {
        let sink = InjectionEntrySink()
        let (store, source, built, _) = makeRecordedStore(sink: sink)
        onNextEntry(of: sink) { store.teardown() }

        store.send("question")

        XCTAssertFalse(store.awaitingReply)
        store.start()
        await settle()
        XCTAssertFalse(store.awaitingReply)
        XCTAssertEqual(built.lastPrimedIDs, [["user-1"]], "the message is kept as history")
        XCTAssertEqual(built.all.flatMap(texts), [])

        onNextEntry(of: sink) { store.teardown(); store.start() }
        store.send("again")
        await settle { !texts(built.last).isEmpty }
        XCTAssertEqual(built.lastPrimedIDs, [["user-1"]])
        XCTAssertEqual(texts(built.last), ["prompt again"])
        XCTAssertTrue(store.awaitingReply)
        withExtendedLifetime(source) { store.teardown() }
    }

    func testAReplyGoesAsAPlainPromptToANewTransportWithoutReplies() async {
        let sink = InjectionEntrySink()
        let (store, source, built, switchTo) = makeRecordedStore(
            sink: sink, properties: ["features": ["replies": true]],
            capabilities: { ChatTransportCapabilities(replies: $0 == "A") })
        source.content = restored(prime: true, [("m0", "hi")])
        onNextEntry(of: sink) { switchTo("B") }

        store.send("question", replyTo: "m0")
        await settle { !texts(built.last).isEmpty }

        guard case .message(let sent)? = store.items.last else { return XCTFail("no message") }
        XCTAssertEqual(sent.replyTo?.itemID, "m0")
        XCTAssertEqual(texts(built.last), ["prompt question"])
        store.teardown()
    }

    func testASendFromInsideTheEntryAndASwitchGiveEachMessageOnce() async {
        // The switch inside the inner message's entry: neither message is history yet.
        do {
            let sink = InjectionEntrySink()
            let (store, source, built, switchTo) = makeRecordedStore(sink: sink)
            source.content = restored(prime: true, [("m0", "hi")])
            onNextEntry(of: sink) {
                self.onNextEntry(of: sink) { switchTo("B") }
                store.send("second")
            }

            store.send("first")
            await settle { texts(built.last).count == 2 }

            XCTAssertEqual(built.lastPrimedIDs, [["m0"]])
            XCTAssertEqual(texts(built.last).sorted(), ["prompt first", "prompt second"])
            store.teardown()
        }
        // The switch after the inner send, still inside the outer entry: the inner message went to the old
        // transport, so the new one gets it as history, and the outer one as the prompt.
        let sink = InjectionEntrySink()
        let (store, source, built, switchTo) = makeRecordedStore(sink: sink)
        source.content = restored(prime: true, [("m0", "hi")])
        onNextEntry(of: sink) {
            store.send("second")
            switchTo("B")
        }

        store.send("first")
        await settle { !texts(built.last).isEmpty }

        XCTAssertEqual(built.lastPrimedIDs, [["m0", "user-2"]])
        XCTAssertEqual(texts(built.last), ["prompt first"])
        store.teardown()
    }

    func testASwitchFromTheStopEventDoesNotCancelTheNewSession() async {
        let sink = InjectionEntrySink()
        let (store, source, built, switchTo) = makeRecordedStore(sink: sink)
        store.stop()
        await settle { !texts(built.last).isEmpty }
        XCTAssertEqual(texts(built.last), ["cancel"])
        sink.onEvent = { _ in MainActor.assumeIsolated { switchTo("B") } }

        store.stop()
        await settle()

        XCTAssertEqual(built.all.count, 2)
        XCTAssertEqual(texts(built.last), [])
        sink.onEvent = nil
        withExtendedLifetime(source) { store.teardown() }
    }

    func testARetryDuringASwitchReachesTheNewTransportAndDuringATeardownFailsAgain() async {
        let sink = InjectionEntrySink()
        let (store, source, built, switchTo) = makeRecordedStore(sink: sink)
        store.route(.messageReceived(ChatMessage(id: "o1", role: .local, text: "o1", isStreaming: false, status: .failed)))
        onNextEntry(of: sink) { switchTo("B") }
        store.resendMessage(itemID: "o1")
        await settle { !texts(built.last).isEmpty }
        XCTAssertEqual(texts(built.last), ["resend o1"])
        XCTAssertEqual(statuses(store), [.sending])

        store.route(.messageStatusChanged(itemID: "o1", status: .failed))
        onNextEntry(of: sink) { store.teardown() }
        store.resendMessage(itemID: "o1")
        XCTAssertEqual(statuses(store), [.failed])
        withExtendedLifetime(source) {}
    }

    // MARK: - A text flush that was scheduled before the session ended

    func testAScheduledFlushDoesNotEmptyAFinishedMessageWhoseIDIsUsedAgain() async {
        let transcript = ChatTranscript(items: [.message(ChatMessage(id: "m1", role: .agent, text: "answer", isStreaming: false))])
        let endings: [(name: String, end: @MainActor (ChatStore, FakeConfigSource, (String) -> Void) -> Void)] = [
            ("switch", { _, _, switchTo in switchTo("B") }),
            ("restore", { _, source, _ in source.content = transcript }),
            ("teardown", { store, _, _ in store.teardown(); store.start() }),
        ]
        for (name, end) in endings {
            let (store, source, _, switchTo) = makeRecordedStore(sink: InjectionEntrySink())
            store.route(.messageStart(itemID: "m1", role: .agent))
            store.route(.messageDelta(itemID: "m1", text: "answer"))

            end(store, source, switchTo)
            store.route(.messageStart(itemID: "m1", role: .agent))
            try? await Task.sleep(nanoseconds: 150_000_000)   // the flush is due after 50 ms

            guard case .message(let finished) = store.items.first else { return XCTFail(name) }
            XCTAssertEqual(finished.text, "answer", name)
            store.teardown()
        }
    }

    // MARK: - Paging: a page that was asked for may never come once its session is gone

    /// A store that shows one message and can load earlier ones.
    private func makePagingStore() -> (store: ChatStore, source: FakeConfigSource, built: BuiltTransports, switchTo: (String) -> Void) {
        let made = makeRecordedStore(sink: InjectionEntrySink(), capabilities: { _ in ChatTransportCapabilities(paging: true) })
        made.store.route(.messageReceived(ChatMessage(id: "top", role: .remote, text: "hi", isStreaming: false)))
        return made
    }

    private func pageRequests(_ transport: FakeInjectTransport) -> [String] {
        transport.commands.compactMap { command in
            guard case .loadEarlier(let id, _) = command else { return nil }
            return id
        }
    }

    func testASwitchARestoreAndATeardownForgetTheRequestedPage() async {
        let endings: [(name: String, requests: [String], end: @MainActor (ChatStore, FakeConfigSource, (String) -> Void) -> Void)] = [
            ("switch", ["top"], { _, _, switchTo in switchTo("B") }),
            ("restore", ["top", "m0"], { _, source, _ in
                source.content = ChatTranscript(items: [.message(ChatMessage(id: "m0", role: .agent, text: "hi", isStreaming: false))])
            }),
            ("teardown", ["top"], { store, _, _ in store.teardown() }),
        ]
        for (name, requests, end) in endings {
            let (store, source, built, switchTo) = makePagingStore()
            store.setNearTop(true)
            await settle { !pageRequests(built.last).isEmpty }
            XCTAssertTrue(store.isLoadingEarlier, name)
            store.setNearTop(false)   // the next session would ask at once

            end(store, source, switchTo)

            XCTAssertFalse(store.isLoadingEarlier, name)
            store.start()
            store.setNearTop(true)
            await settle { pageRequests(built.last).count == requests.count }
            XCTAssertEqual(pageRequests(built.last), requests, name)
            store.teardown()
        }
    }

    func testTheEndOfTheHistoryHoldsForItsSessionAndConversationOnly() {
        let (store, source, _, switchTo) = makePagingStore()
        store.route(.historyPage(items: [], hasMore: false))
        store.teardown()
        store.start()
        XCTAssertFalse(store.hasEarlier, "the same session settings and conversation")

        switchTo("B")
        XCTAssertTrue(store.hasEarlier)

        store.route(.historyPage(items: [], hasMore: false))
        source.content = ChatTranscript(items: [.message(ChatMessage(id: "m0", role: .agent, text: "hi", isStreaming: false))])
        XCTAssertTrue(store.hasEarlier)
        store.teardown()
    }

    func testASwitchCancelsAScheduledReadMark() {
        let sink = InjectionEntrySink()
        let scheduler = RecordingScheduler()
        let (store, source, _, switchTo) = makeRecordedStore(
            sink: sink, scheduler: scheduler, capabilities: { _ in ChatTransportCapabilities(readReceipts: true) })
        store.route(.messageReceived(ChatMessage(id: "m1", role: .remote, text: "hi", isStreaming: false)))
        XCTAssertEqual(scheduler.keys.count, 1)

        switchTo("B")

        XCTAssertEqual(scheduler.keys, [])
        withExtendedLifetime(source) { store.teardown() }
    }
}
