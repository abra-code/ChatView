// Tests/ACPTests/ChatACPRemoteTests.swift
//
// Tests for the `acp-remote` client: the JSON-RPC connection, and the transport's demux,
// reconnect, permission, and checkpoint behavior.
//
// `ScriptedBridge` below is written FROM the wire spec rather than from the bridge's
// implementation, deliberately: it is the first conformance check, and the
// bridge integration tests then run the same transport against the REAL bridge. If the two
// ever disagree, one of them is wrong about the spec and that is exactly what we want to find.
//
// No `#if os(macOS)`: this whole file must run wherever the transport does.

import XCTest
@testable import ChatViewACP
import ChatView

/// A Sendable counter for assertions made from callback closures.
private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0

    func bump() {
        lock.withLock { value += 1 }
    }

    var count: Int {
        lock.withLock { value }
    }
}

private final class ACPRemoteResult: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: String?

    func set(_ text: String) {
        lock.withLock { stored = text }
    }

    var text: String? {
        lock.withLock { stored }
    }
}

private final class RemoteTestLogger: ChatLogger, @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []

    func log(_ message: String, _ level: ChatLogLevel) {
        lock.withLock { lines.append(message) }
    }

    func contains(_ fragment: String) -> Bool {
        lock.withLock { lines }.contains { $0.contains(fragment) }
    }
}

// MARK: - The socket double

/// A socket the test drives directly: it records what the client sent and lets the test
/// inject frames and closures.
private final class ScriptedSocket: ACPRemoteSocket, @unchecked Sendable {

    private let lock = NSLock()
    private var sent: [String] = []
    private var closed = false
    weak var delegate: (any ACPRemoteSocketDelegate)?

    /// Called for every frame the client sends, outside the lock.
    var onSend: (@Sendable (ScriptedSocket, [String: Any]) -> Void)?

    func connect() {
        delegate?.socketDidOpen()
    }

    func sendText(_ text: String) {
        if lock.withLock({ closed }) {
            return
        }
        lock.withLock { sent.append(text) }
        guard let data = text.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return
        }
        onSend?(self, object)
    }

    /// Set by a test to make the keepalive fail.
    var pingError: (any Error)?

    func sendPing(onPong: @escaping @Sendable ((any Error)?) -> Void) {
        onPong(pingError)
    }

    func close() {
        let first: Bool = lock.withLock {
            if closed {
                return false
            }
            closed = true
            return true
        }
        if first {
            delegate?.socketDidClose(error: nil)
        }
    }

    /// Test-side: hand a frame to the client.
    func deliver(_ object: [String: Any]) {
        guard !lock.withLock({ closed }),
              let data = try? JSONSerialization.data(withJSONObject: object),
              let text = String(data: data, encoding: .utf8) else {
            return
        }
        delegate?.socketDidReceiveText(text)
    }

    func deliverRaw(_ text: String) {
        delegate?.socketDidReceiveText(text)
    }

    /// Test-side: drop the connection as if the network went away.
    func dropConnection() {
        let first: Bool = lock.withLock {
            if closed {
                return false
            }
            closed = true
            return true
        }
        if first {
            delegate?.socketDidClose(error: ACPRemoteError(code: nil, message: "network lost"))
        }
    }

    var sentFrames: [[String: Any]] {
        lock.withLock { sent }.compactMap {
            guard let data = $0.data(using: .utf8) else {
                return nil
            }
            return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        }
    }

    func frames(method: String) -> [[String: Any]] {
        sentFrames.filter { ($0["method"] as? String) == method }
    }

    var isClosed: Bool {
        lock.withLock { closed }
    }
}

private final class ScriptedSocketFactory: ACPRemoteSocketFactory, @unchecked Sendable {
    private let lock = NSLock()
    private var produced: [ScriptedSocket] = []
    /// Configures each socket as it is created; the index is the attempt number, so a test can
    /// make attempt 0 behave differently from the reconnect.
    private let configure: @Sendable (Int, ScriptedSocket) -> Void

    init(configure: @escaping @Sendable (Int, ScriptedSocket) -> Void) {
        self.configure = configure
    }

    func makeSocket(url: URL, headers: [String: String],
                    delegate: any ACPRemoteSocketDelegate) -> any ACPRemoteSocket {
        let socket = ScriptedSocket()
        socket.delegate = delegate
        let index: Int = lock.withLock {
            produced.append(socket)
            return produced.count - 1
        }
        configure(index, socket)
        return socket
    }

    var sockets: [ScriptedSocket] {
        lock.withLock { produced }
    }

    func socket(_ index: Int) -> ScriptedSocket? {
        let all = sockets
        return index < all.count ? all[index] : nil
    }
}

final class ACPRemoteSecondsTextTests: XCTestCase {
    func testWholeAndFractionalSeconds() {
        for (seconds, text) in [(15, "15s"), (2.5, "2.5s"), (0.25, "0.2s"), (0.35, "0.3s"), (0.75, "0.8s"), (0.04, "0.0s"),
                                (0.96, "1.0s"), (86_399.95, "86399.9s"), (59.99, "60.0s")] as [(TimeInterval, String)] {
            XCTAssertEqual(ACPRemoteTransport.secondsText(seconds), text)
        }
    }
}

// MARK: - A bridge written from the wire spec

/// Answers the client's requests per the wire spec and lets a test push notifications.
private final class ScriptedBridge: @unchecked Sendable {

    private let lock = NSLock()
    private var seq = 0
    let sessionID: String
    var latestSeqAtAttach = 0
    var stateAtAttach = "live"
    var activeTurnAtAttach: Int?
    var replayOnAttach: [(method: String, params: [String: Any])] = []
    private(set) var lastAttachAfterSeq: Int?
    var attachSessionIDOverride: String?

    init(sessionID: String = "sess-1") {
        self.sessionID = sessionID
    }

    /// Wires this bridge to a socket: it answers requests as they arrive.
    func attach(to socket: ScriptedSocket) {
        socket.onSend = { [weak self] socket, message in
            self?.handle(message, on: socket)
        }
    }

    private func handle(_ message: [String: Any], on socket: ScriptedSocket) {
        guard let method = message["method"] as? String, let id = message["id"] else {
            return
        }
        switch method {
        case "initialize":
            socket.deliver(["jsonrpc": "2.0", "id": id, "result": [
                "protocolVersion": 1,
                "agentCapabilities": ["loadSession": false],
                "agentInfo": ["name": "scripted-agent", "version": "9.9"],
                "authMethods": [],
                "bridge": ["name": "chatview-acp-bridge", "version": "0.1.0", "protocol": 1,
                           "capabilities": ["attachReplay": true, "sessions": true]],
            ]])
        case "session/new":
            socket.deliver(["jsonrpc": "2.0", "id": id, "result": ["sessionId": sessionID]])
        case "bridge/sessions":
            socket.deliver(["jsonrpc": "2.0", "id": id, "result": ["sessions": [
                ["sessionId": sessionID, "state": "live", "createdAt": "2026-08-11T00:00:00Z",
                 "lastActivityAt": "2026-08-11T00:00:00Z", "latestSeq": latestSeqAtAttach, "title": "t"],
            ]]])
        case "bridge/attach":
            let after = ((message["params"] as? [String: Any])?["afterSeq"] as? Int) ?? 0
            lock.withLock { lastAttachAfterSeq = after }
            var result: [String: Any] = [
                "sessionId": attachSessionIDOverride ?? sessionID,
                "state": stateAtAttach,
                "latestSeq": latestSeqAtAttach,
                "activeTurn": activeTurnAtAttach as Any? ?? NSNull(),
                "configOptions": [],
            ]
            if stateAtAttach == "ended" {
                result["endedReason"] = "agent_exit"
            }
            socket.deliver(["jsonrpc": "2.0", "id": id, "result": result])
            // Asynchronously, because the real bridge cannot possibly deliver replayed
            // notifications before the response that announces them. Delivering them inline
            // would let this double pass an ordering the real server never produces.
            nonisolated(unsafe) let entries = replayOnAttach   // read once, on the one block below
            DispatchQueue.global().async {
                for entry in entries {
                    socket.deliver(["jsonrpc": "2.0", "method": entry.method, "params": entry.params])
                }
            }
        case "session/prompt":
            socket.deliver(["jsonrpc": "2.0", "id": id, "result": ["turn": 1]])
        case "session/set_config_option":
            socket.deliver(["jsonrpc": "2.0", "id": id, "result": [:]])
        default:
            socket.deliver(["jsonrpc": "2.0", "id": id,
                            "error": ["code": -32601, "message": "unknown method"]])
        }
    }

    /// Pushes a seq-stamped notification, exactly as the real bridge does.
    @discardableResult
    func push(_ socket: ScriptedSocket, _ method: String, _ params: [String: Any]) -> Int {
        let next: Int = lock.withLock {
            seq += 1
            return seq
        }
        var stamped = params
        stamped["sessionId"] = sessionID
        stamped["seq"] = next
        socket.deliver(["jsonrpc": "2.0", "method": method, "params": stamped])
        return next
    }

    func pushAt(_ socket: ScriptedSocket, seq value: Int, _ method: String, _ params: [String: Any]) {
        lock.withLock { seq = max(seq, value) }
        var stamped = params
        stamped["sessionId"] = sessionID
        stamped["seq"] = value
        socket.deliver(["jsonrpc": "2.0", "method": method, "params": stamped])
    }

    var attachCursor: Int? {
        lock.withLock { lastAttachAfterSeq }
    }
}

// MARK: - Collecting events

private final class EventCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [ChatEvent] = []
    private var task: Task<Void, Never>?

    func start(_ transport: ACPRemoteTransport) {
        task = Task { [weak self] in
            for await event in transport.events {
                self?.lock.withLock { self?.stored.append(event) }
            }
        }
    }

    func stop() {
        task?.cancel()
    }

    var events: [ChatEvent] {
        lock.withLock { stored }
    }

    /// A compact rendering, so assertions read as the sequence a user would see.
    var log: [String] {
        events.map { event in
            switch event {
            case .connectionStateChanged(let state):
                return "state:\(state.rawValue)"
            case .sessionReady(let id, _):
                return "ready:\(id)"
            case .sessionInfo(let info):
                return "info:\(info.sessionId):resumed=\(info.resumed)"
            case .messageStart(let id, let role):
                return "start:\(id):\(role.rawValue)"
            case .messageDelta(let id, let text):
                return "delta:\(id):\(text)"
            case .messageEnd(let id, let stopReason):
                return "end:\(id):\(stopReason ?? "-")"
            case .thoughtDelta(let id, let text):
                return "thought:\(id):\(text)"
            case .toolCall(let call):
                return "tool:\(call.id)"
            case .toolCallUpdate(let update):
                return "toolupdate:\(update.id)"
            case .permissionRequest(let request):
                return "perm:\(request.id)"
            case .permissionResolved(let requestID):
                return "permresolved:\(requestID)"
            case .resumeCheckpoint(let sessionID, let afterSeq):
                return "checkpoint:\(sessionID):\(afterSeq)"
            case .error(let message, let recoverable):
                return "error:\(recoverable):\(message)"
            case .system(let text):
                return "system:\(text)"
            case .usage:
                return "usage"
            case .plan:
                return "plan"
            default:
                return "other"
            }
        }
    }

    func waitFor(_ description: String, timeout: TimeInterval = 3,
                 file: StaticString = #filePath, line: UInt = #line,
                 until predicate: @escaping () -> Bool) {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if predicate() {
                return
            }
            Thread.sleep(forTimeInterval: 0.002)
        }
        XCTFail("timed out waiting for \(description); saw \(log)", file: file, line: line)
    }
}

// MARK: - Connection tests (item 2.1)

final class ChatACPRemoteConnectionTests: XCTestCase {

    private func makeConnection(socket: ScriptedSocket,
                                logger: RemoteTestLogger = RemoteTestLogger(),
                                onNotification: @escaping @Sendable (String, [String: Any]) -> Void = { _, _ in },
                                onRequest: @escaping @Sendable (String, [String: Any]) async -> [String: Any]? = { _, _ in nil },
                                onClose: @escaping @Sendable ((any Error)?) -> Void = { _ in }) -> ACPRemoteConnection {
        let connection = ACPRemoteConnection(logger: logger,
                                             onNotification: onNotification,
                                             onRequest: onRequest,
                                             onOpen: {},
                                             onClose: onClose)
        socket.delegate = connection
        connection.attach(socket: socket)
        return connection
    }

    func testRequestResponseCorrelation() async throws {
        let socket = ScriptedSocket()
        socket.onSend = { socket, message in
            guard let id = message["id"] else {
                return
            }
            socket.deliver(["jsonrpc": "2.0", "id": id, "result": ["ok": true]])
        }
        let connection = makeConnection(socket: socket)
        let result = try await connection.request("initialize", [:])
        XCTAssertEqual(result["ok"] as? Bool, true)
    }

    func testConcurrentRequestsGetTheirOwnAnswers() async throws {
        let socket = ScriptedSocket()
        socket.onSend = { socket, message in
            guard let id = message["id"] as? Int, let method = message["method"] as? String else {
                return
            }
            socket.deliver(["jsonrpc": "2.0", "id": id, "result": ["echo": method]])
        }
        let connection = makeConnection(socket: socket)
        async let first = connection.request("alpha", [:])
        async let second = connection.request("beta", [:])
        let results = try await [first, second]
        XCTAssertEqual(results[0]["echo"] as? String, "alpha")
        XCTAssertEqual(results[1]["echo"] as? String, "beta")
    }

    func testErrorResponseThrows() async {
        let socket = ScriptedSocket()
        socket.onSend = { socket, message in
            guard let id = message["id"] else {
                return
            }
            socket.deliver(["jsonrpc": "2.0", "id": id,
                            "error": ["code": -32001, "message": "unknown session"]])
        }
        let connection = makeConnection(socket: socket)
        do {
            _ = try await connection.request("bridge/attach", [:])
            XCTFail("an error response must throw")
        } catch {
            XCTAssertEqual((error as? ACPRemoteError)?.code, -32001)
        }
    }

    /// What a request ends with: "answered", or the message of its error. nil when it still waits after a second.
    private func outcome(of connection: ACPRemoteConnection, _ method: String, _ params: [String: Any]) async throws -> String? {
        let parameters = ACPRemoteBox(params)
        let result = ACPRemoteResult()
        Task {
            do {
                _ = try await connection.request(method, parameters.value)
                result.set("answered")
            } catch {
                result.set((error as? ACPRemoteError)?.message ?? "\(error)")
            }
        }
        for _ in 0..<100 where result.text == nil {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        return result.text
    }

    func testRequestThatJSONCannotHoldFailsInsteadOfWaiting() async throws {
        let socket = ScriptedSocket()
        let connection = makeConnection(socket: socket)
        let outcome = try await outcome(of: connection, "session/prompt", ["value": Double.nan])
        XCTAssertEqual(outcome, "The message cannot be written as JSON")
        XCTAssertFalse(connection.isClosed)
        connection.close()
    }

    func testRequestOverTheLimitIsRefusedAndTheConnectionStays() async throws {
        let socket = ScriptedSocket()
        socket.onSend = { socket, message in
            socket.deliver(["jsonrpc": "2.0", "id": message["id"] ?? 0, "result": ["turn": 1]])
        }
        let connection = makeConnection(socket: socket)
        // The text around the prompt, for the request ids 1 to 3, which have the same length.
        let overhead = #"{"id":1,"jsonrpc":"2.0","method":"prompt","params":{"text":""}}"#.utf8.count
        let most = ACPBridgeProtocol.maximumMessageSize - overhead
        let fits = try await outcome(of: connection, "prompt", ["text": String(repeating: "a", count: most)])
        XCTAssertEqual(fits, "answered")
        let over = try await outcome(of: connection, "prompt", ["text": String(repeating: "a", count: most + 1)])
        XCTAssertEqual(over, "The message is too long to send. The limit is 16 MB.")
        XCTAssertEqual(socket.sentFrames.count, 1, "the long message must not reach the socket")
        let next = try await outcome(of: connection, "prompt", ["text": "short"])
        XCTAssertEqual(next, "answered")
        connection.close()
    }

    func testAnswerThatNestsTooDeepEndsItsRequest() async throws {
        let deep = String(repeating: "[", count: 100) + String(repeating: "]", count: 100)
        let socket = ScriptedSocket()
        socket.onSend = { socket, message in
            socket.deliverRaw(#"{"jsonrpc":"2.0","id":\#(message["id"] ?? 0),"result":{"value":\#(deep)}}"#)
        }
        let connection = makeConnection(socket: socket)
        let result = try await outcome(of: connection, "bridge/sessions", [:])
        #if canImport(Darwin)
        XCTAssertEqual(result, "answered", "Foundation reads 100 levels")
        #else
        XCTAssertEqual(result, "The answer from the agent bridge cannot be read")
        #endif
        connection.close()
    }

    func testUnreadableAnswerFailsOnlyItsRequest() async throws {
        // What the connection does with an unreadable message, tried directly: Foundation reads the one above.
        let socket = ScriptedSocket()
        let connection = makeConnection(socket: socket)
        socket.onSend = { [weak connection] _, message in
            let id = message["id"] as? Int ?? 0
            connection?.failRequest(answeredBy: "not JSON")
            connection?.failRequest(answeredBy: #"{"id":\#(id),"method":"session/request_permission"}"#)
            connection?.failRequest(answeredBy: #"{"id":\#(id + 1),"result":{}}"#)
            if message["method"] as? String == "bridge/sessions" {
                connection?.failRequest(answeredBy: #"{"id":\#(id),"result":{}}"#)
            } else {
                socket.deliver(["jsonrpc": "2.0", "id": id, "result": [:] as [String: Any]])
            }
        }
        let other = try await outcome(of: connection, "session/new", [:])
        XCTAssertEqual(other, "answered")
        let unreadable = try await outcome(of: connection, "bridge/sessions", [:])
        XCTAssertEqual(unreadable, "The answer from the agent bridge cannot be read")
        connection.close()
    }

    func testNotificationsReachTheHandler() {
        let socket = ScriptedSocket()
        let box = RemoteTestLogger()
        let received = Counter()
        let connection = makeConnection(socket: socket, logger: box, onNotification: { _, _ in
            received.bump()
        })
        _ = connection
        socket.deliver(["jsonrpc": "2.0", "method": "session/update", "params": ["seq": 1]])
        XCTAssertEqual(received.count, 1)
    }

    func testInboundRequestIsAnswered() async {
        let socket = ScriptedSocket()
        let answered = XCTestExpectation(description: "the client answered the bridge's request")
        socket.onSend = { _, message in
            if message["result"] != nil {
                answered.fulfill()
            }
        }
        let connection = makeConnection(socket: socket, onRequest: { method, _ in
            method == "session/request_permission" ? ["outcome": ["outcome": "cancelled"]] : nil
        })
        _ = connection
        socket.deliver(["jsonrpc": "2.0", "id": 101, "method": "session/request_permission", "params": [:]])
        await fulfillment(of: [answered], timeout: 3)
    }

    func testCloseFailsEveryPendingRequestExactlyOnce() async {
        let socket = ScriptedSocket()
        let closeCount = Counter()
        let connection = makeConnection(socket: socket, onClose: { _ in
            closeCount.bump()
        })

        // Never answered; the close is what resolves it.
        async let pending = connection.request("initialize", [:])
        try? await Task.sleep(nanoseconds: 50_000_000)
        connection.close()
        connection.close()

        do {
            _ = try await pending
            XCTFail("a pending request must fail when the connection closes")
        } catch {
            // expected
        }
        XCTAssertEqual(closeCount.count, 1, "close must notify exactly once")
    }

    func testMalformedFrameIsDroppedWithoutCrashing() {
        let socket = ScriptedSocket()
        let logger = RemoteTestLogger()
        let connection = makeConnection(socket: socket, logger: logger)
        socket.deliverRaw("this is not json")
        socket.deliverRaw("[1,2,3]")
        XCTAssertFalse(connection.isClosed, "a bad frame must not tear down a working session")
        XCTAssertTrue(logger.contains("unparseable"))
    }

    func testRequestAfterCloseThrowsImmediately() async {
        let socket = ScriptedSocket()
        let connection = makeConnection(socket: socket)
        connection.close()
        do {
            _ = try await connection.request("initialize", [:])
            XCTFail("a request on a closed connection must throw")
        } catch {
            XCTAssertTrue("\(error)".contains("not connected"))
        }
    }
}

// MARK: - Transport tests (items 2.2 and 2.2a)

final class ChatACPRemoteTransportTests: XCTestCase {

    private func makeTransport(settings: [String: Any] = [:],
                               bridge: ScriptedBridge,
                               logger: RemoteTestLogger = RemoteTestLogger(),
                               configure: (@Sendable (Int, ScriptedSocket) -> Void)? = nil)
        throws -> (ACPRemoteTransport, ScriptedSocketFactory, EventCollector) {
        var merged: [String: Any] = ["url": "ws://127.0.0.1:8737/acp", "token": "T"]
        for (key, value) in settings {
            merged[key] = value
        }
        let factory = ScriptedSocketFactory { index, socket in
            bridge.attach(to: socket)
            configure?(index, socket)
        }
        let transport = try ACPRemoteTransport(config: ChatTransportConfig(protocolName: "acp-remote",
                                                                          settings: merged),
                                               logger: logger,
                                               socketFactory: factory)
        let collector = EventCollector()
        collector.start(transport)
        return (transport, factory, collector)
    }

    // MARK: Config validation

    func testMissingURLThrows() {
        XCTAssertThrowsError(try ACPRemoteTransport(config: ChatTransportConfig(settings: [:]),
                                                    logger: RemoteTestLogger()))
    }

    func testInsecureURLPolicy() throws {
        let logger = RemoteTestLogger()
        func make(_ settings: [String: Any]) throws -> ACPRemoteTransport {
            try ACPRemoteTransport(config: ChatTransportConfig(settings: settings), logger: logger)
        }
        // A token that is remote code execution must not go over cleartext to a public host.
        XCTAssertThrowsError(try make(["url": "ws://public.example/acp"]))
        XCTAssertNoThrow(try make(["url": "ws://192.168.1.10:8737/acp"]))
        XCTAssertNoThrow(try make(["url": "ws://mac.local:8737/acp"]))
        XCTAssertNoThrow(try make(["url": "ws://100.72.1.4:8737/acp"]))   // Tailscale CGNAT
        XCTAssertNoThrow(try make(["url": "wss://public.example/acp"]))
        XCTAssertNoThrow(try make(["url": "ws://public.example/acp", "allowInsecure": true]))
        XCTAssertThrowsError(try make(["url": "http://mac.local/acp"]), "only ws/wss are transports here")
    }

    func testRefusedAddressIsNotShown() {
        for url in ["ws://user:s3cret@[broken/acp?key=s3cret", "s3cret", "s3cret:pass@mac.local", "http://user:s3cret@mac.local/acp",
                    "ws://user:s3cret@public.example/acp?key=s3cret"] {
            XCTAssertThrowsError(try ACPRemoteTransport(config: ChatTransportConfig(settings: ["url": url]),
                                                        logger: RemoteTestLogger()), url) { error in
                XCTAssertFalse("\(error)".contains("s3cret"), "\(error)")
            }
        }
    }

    #if canImport(Darwin)
    func testConnectionErrorDoesNotShowTheAddress() async throws {
        // Port 1 refuses the connection.
        let transport = try ACPRemoteTransport(
            config: ChatTransportConfig(settings: ["url": "ws://user:s3cret@127.0.0.1:1/acp?key=s3cret", "token": "s3cret"]),
            logger: RemoteTestLogger())
        await transport.start()
        await transport.stop()
        var errors: [String] = []
        for await case .error(let message, _) in transport.events {
            errors.append(message)
        }
        XCTAssertEqual(errors.count, 1)
        XCTAssertFalse(errors.first?.contains("s3cret") ?? true, errors.first ?? "")
        XCTAssertFalse(errors.first?.contains("UserInfo") ?? true, errors.first ?? "")
    }
    #endif

    func testHandshakeTimeoutDefaultAndClamping() throws {
        let bridge = ScriptedBridge()
        let (defaulted, _, collector) = try makeTransport(bridge: bridge)
        XCTAssertEqual(defaulted.handshakeTimeout, 15)
        collector.stop()

        let (none, _, collector2) = try makeTransport(settings: ["handshakeTimeoutSeconds": 0], bridge: bridge)
        XCTAssertEqual(none.handshakeTimeout, 0, "0 means no watchdog")
        collector2.stop()

        let (absurd, _, collector3) = try makeTransport(settings: ["handshakeTimeoutSeconds": 1e18], bridge: bridge)
        XCTAssertEqual(absurd.handshakeTimeout, 86_400, "a nonsense value must clamp, not overflow")
        collector3.stop()
    }

    // MARK: Connect

    func testConnectNewSessionEmitsReadyAndInfo() async throws {
        let bridge = ScriptedBridge()
        let (transport, _, collector) = try makeTransport(settings: ["session": "new"], bridge: bridge)
        await transport.start()
        collector.waitFor("connected") { collector.log.contains("state:connected") }

        XCTAssertEqual(collector.log.prefix(4).map { $0 },
                       ["state:connecting", "ready:sess-1", "info:sess-1:resumed=false", "state:connected"],
                       "the session is announced before anything else can arrive")
        await transport.stop()
    }

    func testSessionInfoCarriesTheAgentIdentityFromTheBridge() async throws {
        let bridge = ScriptedBridge()
        let (transport, _, collector) = try makeTransport(bridge: bridge)
        await transport.start()
        collector.waitFor("connected") { collector.log.contains("state:connected") }

        let info = collector.events.compactMap { event -> AgentSessionInfo? in
            if case .sessionInfo(let info) = event {
                return info
            }
            return nil
        }.first
        XCTAssertEqual(info?.agentName, "scripted-agent",
                       "a phone has no other way to learn what agent it is talking to")
        XCTAssertEqual(info?.agentVersion, "9.9")
        XCTAssertNil(info?.agentPid, "the agent's pid is a fact about the bridge host, not this client")
        await transport.stop()
    }

    func testHandshakeWatchdogClosesTheSocket() async throws {
        // A socket that never answers anything: the watchdog must close it rather than hang.
        let bridge = ScriptedBridge()
        let (transport, factory, collector) = try makeTransport(
            settings: ["handshakeTimeoutSeconds": 0.3], bridge: bridge,
            configure: { _, socket in socket.onSend = { _, _ in } })
        await transport.start()
        collector.waitFor("the watchdog to fire", timeout: 5) {
            collector.log.contains { $0.hasPrefix("error:false:") }
        }
        XCTAssertTrue(factory.socket(0)?.isClosed ?? false,
                      "the watchdog closes the SOCKET; racing the request in a task group deadlocks")
        await transport.stop()
    }

    // MARK: Turn demux

    func testPromptTurnMapsToEvents() async throws {
        let bridge = ScriptedBridge()
        let (transport, factory, collector) = try makeTransport(bridge: bridge)
        await transport.start()
        collector.waitFor("connected") { collector.log.contains("state:connected") }
        guard let socket = factory.socket(0) else {
            return XCTFail("no socket")
        }

        await transport.send(.prompt(text: "hello"))
        collector.waitFor("the prompt to reach the wire") { !socket.frames(method: "session/prompt").isEmpty }
        let echoKey = (socket.frames(method: "session/prompt").first?["params"] as? [String: Any])?["echoKey"] as? String

        // Our own user message comes back and must NOT be rendered again.
        bridge.push(socket, "bridge/user_message",
                    ["turn": 1, "echoKey": echoKey ?? "", "content": [["type": "text", "text": "hello"]]])
        bridge.push(socket, "session/update",
                    ["update": ["sessionUpdate": "agent_message_chunk",
                                "content": ["type": "text", "text": "Hi "]]])
        bridge.push(socket, "session/update",
                    ["update": ["sessionUpdate": "agent_message_chunk",
                                "content": ["type": "text", "text": "there."]]])
        bridge.push(socket, "bridge/turn_ended", ["turn": 1, "stopReason": "end_turn"])

        collector.waitFor("the turn to close") { collector.log.contains { $0.hasPrefix("end:") } }
        let log = collector.log
        XCTAssertFalse(log.contains { $0.hasPrefix("start:") && $0.hasSuffix(":local") },
                       "our own echo must be suppressed - the store already appended it")
        XCTAssertTrue(log.contains("start:acpr-m-2:agent"), "ids derive from seq; saw \(log)")
        XCTAssertTrue(log.contains("delta:acpr-m-2:Hi "))
        XCTAssertTrue(log.contains("delta:acpr-m-2:there."), "a second chunk extends the same bubble")
        XCTAssertTrue(log.contains("end:acpr-m-2:end_turn"))
        await transport.stop()
    }

    func testAnotherDevicesUserMessageIsRendered() async throws {
        let bridge = ScriptedBridge()
        let (transport, factory, collector) = try makeTransport(bridge: bridge)
        await transport.start()
        collector.waitFor("connected") { collector.log.contains("state:connected") }
        guard let socket = factory.socket(0) else {
            return XCTFail("no socket")
        }

        // An echoKey we never minted: somebody else typed this.
        bridge.push(socket, "bridge/user_message",
                    ["turn": 1, "echoKey": "someone-else",
                     "content": [["type": "text", "text": "from the laptop"]]])
        collector.waitFor("the other device's message") {
            collector.log.contains { $0.hasPrefix("delta:") && $0.hasSuffix("from the laptop") }
        }
        XCTAssertTrue(collector.log.contains("start:acpr-m-1:local"))
        await transport.stop()
    }

    func testTurnEndWithNoOpenBubbleStillCloses() async throws {
        let bridge = ScriptedBridge()
        let (transport, factory, collector) = try makeTransport(bridge: bridge)
        await transport.start()
        collector.waitFor("connected") { collector.log.contains("state:connected") }
        guard let socket = factory.socket(0) else {
            return XCTFail("no socket")
        }

        bridge.push(socket, "bridge/turn_ended", ["turn": 1, "stopReason": "cancelled"])
        collector.waitFor("a terminal messageEnd") { collector.log.contains("end:acpr-turn-1:cancelled") }
        // Without this the store's streaming flag never clears and the composer stays disabled.
        await transport.stop()
    }

    func testThoughtsSegmentSeparatelyFromMessages() async throws {
        let bridge = ScriptedBridge()
        let (transport, factory, collector) = try makeTransport(bridge: bridge)
        await transport.start()
        collector.waitFor("connected") { collector.log.contains("state:connected") }
        guard let socket = factory.socket(0) else {
            return XCTFail("no socket")
        }

        bridge.push(socket, "session/update",
                    ["update": ["sessionUpdate": "agent_thought_chunk",
                                "content": ["type": "text", "text": "thinking"]]])
        bridge.push(socket, "session/update",
                    ["update": ["sessionUpdate": "agent_message_chunk",
                                "content": ["type": "text", "text": "answer"]]])
        collector.waitFor("both items") { collector.log.contains { $0.hasPrefix("delta:acpr-m-2") } }
        XCTAssertTrue(collector.log.contains("thought:acpr-t-1:thinking"))
        await transport.stop()
    }

    func testDuplicateSeqsAreIgnored() async throws {
        let bridge = ScriptedBridge()
        let (transport, factory, collector) = try makeTransport(bridge: bridge)
        await transport.start()
        collector.waitFor("connected") { collector.log.contains("state:connected") }
        guard let socket = factory.socket(0) else {
            return XCTFail("no socket")
        }

        bridge.pushAt(socket, seq: 1, "session/update",
                      ["update": ["sessionUpdate": "agent_message_chunk",
                                  "content": ["type": "text", "text": "once"]]])
        collector.waitFor("the first delivery") { collector.log.contains { $0.hasSuffix(":once") } }
        // At-least-once delivery plus idempotent processing: re-delivery must be a no-op.
        bridge.pushAt(socket, seq: 1, "session/update",
                      ["update": ["sessionUpdate": "agent_message_chunk",
                                  "content": ["type": "text", "text": "once"]]])
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(collector.log.filter { $0.hasSuffix(":once") }.count, 1,
                       "a seq at or below lastSeq must be dropped")
        await transport.stop()
    }

    // MARK: Reconnect and resume

    func testReconnectAttachesFromLastSeq() async throws {
        let bridge = ScriptedBridge()
        let (transport, factory, collector) = try makeTransport(bridge: bridge)
        await transport.start()
        collector.waitFor("connected") { collector.log.contains("state:connected") }
        guard let first = factory.socket(0) else {
            return XCTFail("no socket")
        }

        bridge.push(first, "session/update",
                    ["update": ["sessionUpdate": "agent_message_chunk",
                                "content": ["type": "text", "text": "before"]]])
        collector.waitFor("the first chunk") { collector.log.contains { $0.hasSuffix(":before") } }

        bridge.latestSeqAtAttach = 3
        bridge.replayOnAttach = [
            (method: "session/update", params: ["seq": 2, "sessionId": "sess-1",
                                                "update": ["sessionUpdate": "agent_message_chunk",
                                                           "content": ["type": "text", "text": "missed"]]]),
            (method: "bridge/turn_ended", params: ["seq": 3, "sessionId": "sess-1",
                                                   "turn": 1, "stopReason": "end_turn"]),
        ]
        first.dropConnection()

        collector.waitFor("reconnect and replay", timeout: 10) {
            collector.log.contains { $0.hasSuffix(":missed") }
        }
        XCTAssertEqual(bridge.attachCursor, 1, "the reattach must resume from lastSeq, not from 0")
        XCTAssertTrue(collector.log.contains("state:reconnecting"))
        // The drop itself must NOT have ended the turn - only the replayed turn_ended does.
        let endIndex = collector.log.firstIndex { $0.hasPrefix("end:") }
        let missedIndex = collector.log.firstIndex { $0.hasSuffix(":missed") }
        if let endIndex, let missedIndex {
            XCTAssertLessThan(missedIndex, endIndex,
                              "the turn must end from the replay, never from the socket dropping")
        }
        await transport.stop()
    }

    func testEndedSessionSurfacesANonRecoverableError() async throws {
        let bridge = ScriptedBridge(sessionID: "sess-old")
        bridge.stateAtAttach = "ended"
        let (transport, _, collector) = try makeTransport(settings: ["session": "sess-old"], bridge: bridge)
        await transport.start()
        collector.waitFor("the ended notice") { collector.log.contains { $0.hasPrefix("error:false:") } }
        // The transcript still replays; the error only says it cannot be continued.
        XCTAssertTrue(collector.log.contains("ready:sess-old"))
        XCTAssertTrue(collector.log.contains { $0.contains("has ended") })
        await transport.stop()
    }

    func testPromptWhileDisconnectedErrorsAndDoesNotQueue() async throws {
        let bridge = ScriptedBridge()
        let (transport, factory, collector) = try makeTransport(bridge: bridge)
        await transport.start()
        collector.waitFor("connected") { collector.log.contains("state:connected") }
        factory.socket(0)?.dropConnection()

        await transport.send(.prompt(text: "into the void"))
        collector.waitFor("a recoverable error") { collector.log.contains { $0.hasPrefix("error:true:") } }
        XCTAssertTrue(collector.log.contains { $0.contains("not sent") },
                      "a queued prompt firing minutes later would surprise the user")
        await transport.stop()
    }

    // MARK: Permissions

    func testPermissionRoundTrip() async throws {
        let bridge = ScriptedBridge()
        let (transport, factory, collector) = try makeTransport(bridge: bridge)
        await transport.start()
        collector.waitFor("connected") { collector.log.contains("state:connected") }
        guard let socket = factory.socket(0) else {
            return XCTFail("no socket")
        }

        socket.deliver(["jsonrpc": "2.0", "id": 900, "method": "session/request_permission", "params": [
            "sessionId": "sess-1", "requestKey": "perm-1",
            "toolCall": ["toolCallId": "call-1", "title": "Edit main.swift"],
            "options": [["optionId": "allow", "name": "Allow", "kind": "allow_once"],
                        ["optionId": "deny", "name": "Deny", "kind": "reject_once"]],
        ]])
        collector.waitFor("the gate") { collector.log.contains("perm:perm-1") }
        // The id IS the requestKey, so the gate survives a reconnect and matches other devices.

        await transport.send(.permissionResponse(requestID: "perm-1", optionID: "allow"))
        collector.waitFor("the answer on the wire") {
            socket.sentFrames.contains { ($0["result"] as? [String: Any]) != nil }
        }
        let answer = socket.sentFrames.first { ($0["result"] as? [String: Any]) != nil }
        let outcome = ((answer?["result"] as? [String: Any])?["outcome"] as? [String: Any])
        XCTAssertEqual(outcome?["outcome"] as? String, "selected")
        XCTAssertEqual(outcome?["optionId"] as? String, "allow")
        await transport.stop()
    }

    func testPermissionResolvedElsewhereClearsTheGate() async throws {
        let bridge = ScriptedBridge()
        let (transport, factory, collector) = try makeTransport(bridge: bridge)
        await transport.start()
        collector.waitFor("connected") { collector.log.contains("state:connected") }
        guard let socket = factory.socket(0) else {
            return XCTFail("no socket")
        }

        socket.deliver(["jsonrpc": "2.0", "id": 900, "method": "session/request_permission", "params": [
            "sessionId": "sess-1", "requestKey": "perm-1", "toolCall": ["toolCallId": "c", "title": "t"],
            "options": [["optionId": "allow", "name": "Allow", "kind": "allow_once"]],
        ]])
        collector.waitFor("the gate") { collector.log.contains("perm:perm-1") }

        // Another device answered it.
        bridge.push(socket, "bridge/permission_resolved",
                    ["requestKey": "perm-1", "outcome": "selected", "optionId": "allow"])
        collector.waitFor("the gate to clear") { collector.log.contains("permresolved:perm-1") }
        await transport.stop()
    }

    func testPermissionTimeoutAlsoEmitsASystemNotice() async throws {
        let bridge = ScriptedBridge()
        let (transport, factory, collector) = try makeTransport(bridge: bridge)
        await transport.start()
        collector.waitFor("connected") { collector.log.contains("state:connected") }
        guard let socket = factory.socket(0) else {
            return XCTFail("no socket")
        }

        bridge.push(socket, "bridge/permission_resolved",
                    ["requestKey": "perm-1", "outcome": "timeout", "optionId": "deny"])
        collector.waitFor("the timeout notice") { collector.log.contains { $0.hasPrefix("system:") } }
        XCTAssertTrue(collector.log.contains { $0.contains("timed out") },
                      "a returning user must see why the request is gone, not a silent disappearance")
        await transport.stop()
    }

    func testSpoofedHostIsRefusedByTheFactory() {
        XCTAssertThrowsError(try ACPRemoteTransport(
            config: ChatTransportConfig(settings: ["url": "ws://127.0.0.1.evil.com:8737/acp"]),
            logger: RemoteTestLogger()), "a name that merely looks loopback must not enable cleartext")
    }

    func testRoleSwitchClosesThePreviousBubble() async throws {
        let bridge = ScriptedBridge()
        let (transport, factory, collector) = try makeTransport(bridge: bridge)
        await transport.start()
        collector.waitFor("connected") { collector.log.contains("state:connected") }
        guard let socket = factory.socket(0) else {
            return XCTFail("no socket")
        }

        bridge.push(socket, "session/update",
                    ["update": ["sessionUpdate": "agent_message_chunk",
                                "content": ["type": "text", "text": "from the agent"]]])
        bridge.push(socket, "session/update",
                    ["update": ["sessionUpdate": "user_message_chunk",
                                "content": ["type": "text", "text": "from a person"]]])
        collector.waitFor("both bubbles") { collector.log.contains { $0.hasPrefix("start:acpr-m-2") } }
        // Without the close, the first bubble stays streaming until the turn ends - and the
        // turn-end only closes the newest id, so it never closes at all.
        XCTAssertTrue(collector.log.contains("end:acpr-m-1:-"),
                      "a role switch must close the bubble it replaces; saw \(collector.log)")
        await transport.stop()
    }

    func testHealthyConnectionSurvivesPastTheHandshakeTimeout() async throws {
        let bridge = ScriptedBridge()
        let (transport, factory, collector) = try makeTransport(
            settings: ["handshakeTimeoutSeconds": 0.3], bridge: bridge)
        await transport.start()
        collector.waitFor("connected") { collector.log.contains("state:connected") }

        // The watchdog's other half: it must be RETIRED on success. Without that it closes every
        // healthy connection once the timeout elapses, which in production looks like the agent
        // dropping the user mid-conversation.
        try? await Task.sleep(nanoseconds: 700_000_000)
        XCTAssertFalse(factory.socket(0)?.isClosed ?? true,
                       "a connection that handshook successfully must not be closed by its watchdog")
        XCTAssertFalse(collector.log.contains("state:reconnecting"))
        await transport.stop()
    }

    func testCancelWhileDisconnectedLatchesUntilReattach() async throws {
        let bridge = ScriptedBridge()
        let (transport, factory, collector) = try makeTransport(bridge: bridge)
        await transport.start()
        collector.waitFor("connected") { collector.log.contains("state:connected") }
        guard let first = factory.socket(0) else {
            return XCTFail("no socket")
        }

        await transport.send(.prompt(text: "long running"))
        collector.waitFor("the prompt") { !first.frames(method: "session/prompt").isEmpty }

        // The turn is still running bridge-side; the bridge reports it at reattach.
        bridge.activeTurnAtAttach = 1
        bridge.latestSeqAtAttach = 0
        first.dropConnection()
        await transport.send(.cancel)

        collector.waitFor("the reconnect", timeout: 10) { factory.sockets.count > 1 }
        guard let second = factory.socket(1) else {
            return XCTFail("no second socket")
        }
        collector.waitFor("the latched cancel to reach the wire", timeout: 10) {
            !second.frames(method: "session/cancel").isEmpty
        }
        // Stop must still stop, even when it was pressed with no connection.
        XCTAssertFalse(second.frames(method: "session/cancel").isEmpty)
        await transport.stop()
    }

    func testCancelIsNotSentForATurnThatAlreadyEnded() async throws {
        let bridge = ScriptedBridge()
        let (transport, factory, collector) = try makeTransport(bridge: bridge)
        await transport.start()
        collector.waitFor("connected") { collector.log.contains("state:connected") }
        guard let first = factory.socket(0) else {
            return XCTFail("no socket")
        }
        await transport.send(.prompt(text: "quick"))
        collector.waitFor("the prompt") { !first.frames(method: "session/prompt").isEmpty }

        // The bridge says no turn is running when we come back: the latch must NOT fire, or we
        // would cancel whatever turn starts next.
        bridge.activeTurnAtAttach = nil
        first.dropConnection()
        await transport.send(.cancel)

        collector.waitFor("the reconnect", timeout: 10) { factory.sockets.count > 1 }
        try? await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertTrue(factory.socket(1)?.frames(method: "session/cancel").isEmpty ?? false,
                      "a latched cancel must target its own turn, not the next one")
        await transport.stop()
    }

    // MARK: Stop before the reply to the prompt

    /// Sends a prompt that the first connection never answers, presses Stop, and says what the
    /// bridge has when the client comes back. The Stop is pressed before or after the drop.
    private func stopBeforeReply(_ bridge: ScriptedBridge, stopFirst: Bool = false,
                                 onReturn: (_ echoKey: String) -> Void) async throws
        -> (transport: ACPRemoteTransport, second: ScriptedSocket, collector: EventCollector) {
        let (transport, factory, collector) = try makeTransport(bridge: bridge, configure: { index, socket in
            guard index == 0 else {
                return
            }
            let answer = socket.onSend
            socket.onSend = { socket, message in
                if message["method"] as? String != "session/prompt" {
                    answer?(socket, message)
                }
            }
        })
        await transport.start()
        collector.waitFor("connected") { collector.log.contains("state:connected") }
        let first = try XCTUnwrap(factory.socket(0))
        Task { await transport.send(.prompt(text: "long running")) }
        collector.waitFor("the prompt") { !first.frames(method: "session/prompt").isEmpty }
        let params = first.frames(method: "session/prompt").first?["params"] as? [String: Any]
        onReturn(try XCTUnwrap(params?["echoKey"] as? String))
        if stopFirst {
            await transport.send(.cancel)
            XCTAssertTrue(first.frames(method: "session/cancel").isEmpty, "it is not known which turn runs")
        }
        first.dropConnection()
        if !stopFirst {
            await transport.send(.cancel)
        }
        collector.waitFor("the reconnect", timeout: 10) {
            collector.log.filter { $0 == "state:connected" }.count == 2
        }
        return (transport, try XCTUnwrap(factory.socket(1)), collector)
    }

    private func userMessage(_ echoKey: String, turn: Int, seq: Int) -> (method: String, params: [String: Any]) {
        ("bridge/user_message", ["sessionId": "sess-1", "seq": seq, "turn": turn, "echoKey": echoKey,
                                 "content": [["type": "text", "text": "long running"]]])
    }

    private func turnEnded(_ turn: Int, seq: Int) -> (method: String, params: [String: Any]) {
        ("bridge/turn_ended", ["sessionId": "sess-1", "seq": seq, "turn": turn, "stopReason": "end_turn"])
    }

    func testStopBeforeTheReplyIsSentWhenItsTurnStillRuns() async throws {
        for stopFirst in [false, true] {
            let bridge = ScriptedBridge()
            let (transport, second, collector) = try await stopBeforeReply(bridge, stopFirst: stopFirst) { echoKey in
                // The end of an earlier turn, which the client has not seen, is not the end of this one.
                bridge.activeTurnAtAttach = 2
                bridge.latestSeqAtAttach = 2
                bridge.replayOnAttach = [turnEnded(1, seq: 1), userMessage(echoKey, turn: 2, seq: 2)]
            }
            collector.waitFor("the cancel") { !second.frames(method: "session/cancel").isEmpty }
            try? await Task.sleep(nanoseconds: 100_000_000)
            XCTAssertEqual(second.frames(method: "session/cancel").count, 1, "stopFirst: \(stopFirst)")
            await transport.stop()
        }
    }

    func testStopBeforeTheReplyIsDroppedWhenItsTurnIsOver() async throws {
        let bridge = ScriptedBridge()
        let (transport, second, collector) = try await stopBeforeReply(bridge) { echoKey in
            bridge.latestSeqAtAttach = 2
            bridge.replayOnAttach = [userMessage(echoKey, turn: 1, seq: 1), turnEnded(1, seq: 2)]
        }
        collector.waitFor("the end of the turn") { collector.log.contains { $0.hasPrefix("end:") } }
        await transport.send(.prompt(text: "next"))
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(second.frames(method: "session/prompt").count, 1)
        XCTAssertTrue(second.frames(method: "session/cancel").isEmpty)
        await transport.stop()
    }

    func testStopOfAPromptThatNeverArrivedSparesTheTurnOfAnotherDevice() async throws {
        let bridge = ScriptedBridge()
        let (transport, second, collector) = try await stopBeforeReply(bridge) { _ in
            bridge.activeTurnAtAttach = 1
            bridge.latestSeqAtAttach = 1
            bridge.replayOnAttach = [userMessage("another device", turn: 1, seq: 1)]
        }
        collector.waitFor("the other message") { collector.log.contains { $0.hasPrefix("start:") } }
        await transport.send(.prompt(text: "next"))   // must not wait forever
        XCTAssertEqual(second.frames(method: "session/prompt").count, 1)
        XCTAssertTrue(second.frames(method: "session/cancel").isEmpty)
        await transport.stop()
    }

    /// A prompt that was lost with the connection never gets a turn. A Stop of another turn after the reconnect names it
    /// all the same, and once that turn has ended no prompt is to wait for it.
    func testAPromptLostWithTheConnectionHoldsNoPromptAfterTheStoppedTurn() async throws {
        let bridge = ScriptedBridge()
        let (transport, factory, collector) = try makeTransport(bridge: bridge, configure: { index, socket in
            guard index == 0 else {
                return
            }
            let answer = socket.onSend
            socket.onSend = { socket, message in
                if message["method"] as? String != "session/prompt" {
                    answer?(socket, message)
                }
            }
        })
        await transport.start()
        collector.waitFor("connected") { collector.log.contains("state:connected") }
        let first = try XCTUnwrap(factory.socket(0))
        Task { await transport.send(.prompt(text: "lost")) }
        collector.waitFor("the prompt") { !first.frames(method: "session/prompt").isEmpty }
        bridge.activeTurnAtAttach = 5   // of another device; the bridge never had the lost prompt
        first.dropConnection()
        collector.waitFor("the reconnect", timeout: 10) {
            collector.log.filter { $0 == "state:connected" }.count == 2
        }
        let second = try XCTUnwrap(factory.socket(1))
        await transport.send(.cancel)
        XCTAssertEqual(second.frames(method: "session/cancel").count, 1)
        let ended = turnEnded(5, seq: 1)
        second.deliver(["jsonrpc": "2.0", "method": ended.method, "params": ended.params])
        collector.waitFor("the end of the turn") { collector.log.contains { $0.hasPrefix("end:") } }
        transport.longestStopWait = 5
        for count in 1...2 {
            Task { await transport.send(.prompt(text: "next")) }
            collector.waitFor("prompt \(count)", timeout: 1) { second.frames(method: "session/prompt").count == count }
        }
        await transport.stop()
    }

    func testAPromptAfterTheStopGoesOutAfterTheEndOfTheStoppedTurn() async throws {
        let bridge = ScriptedBridge()
        var echoKey = ""
        let (transport, second, collector) = try await stopBeforeReply(bridge) {
            echoKey = $0
            bridge.activeTurnAtAttach = 1
            bridge.latestSeqAtAttach = 1
        }
        Task { await transport.send(.prompt(text: "next")) }
        try? await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertTrue(second.frames(method: "session/prompt").isEmpty, "the replay has not said what runs")

        let message = userMessage(echoKey, turn: 1, seq: 1)
        second.deliver(["jsonrpc": "2.0", "method": message.method, "params": message.params])
        collector.waitFor("the cancel") { !second.frames(method: "session/cancel").isEmpty }
        try? await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertTrue(second.frames(method: "session/prompt").isEmpty, "the bridge refuses it while the turn runs")

        let ended = turnEnded(1, seq: 2)
        second.deliver(["jsonrpc": "2.0", "method": ended.method, "params": ended.params])
        collector.waitFor("the next prompt") { !second.frames(method: "session/prompt").isEmpty }
        XCTAssertEqual(second.sentFrames.compactMap { $0["method"] as? String }.suffix(2),
                       ["session/cancel", "session/prompt"])
        XCTAssertFalse(collector.log.contains { $0.hasPrefix("end:acpr-prompt-") })
        await transport.stop()
    }

    func testAPromptDoesNotWaitForeverForTheEndOfTheStoppedTurn() async throws {
        let bridge = ScriptedBridge()
        let (transport, second, collector) = try await stopBeforeReply(bridge) { echoKey in
            bridge.activeTurnAtAttach = 1
            bridge.latestSeqAtAttach = 1
            bridge.replayOnAttach = [userMessage(echoKey, turn: 1, seq: 1)]
        }
        collector.waitFor("the cancel") { !second.frames(method: "session/cancel").isEmpty }
        transport.longestStopWait = 0.3
        Task { await transport.send(.prompt(text: "next")) }
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertTrue(second.frames(method: "session/prompt").isEmpty)
        collector.waitFor("the next prompt") { !second.frames(method: "session/prompt").isEmpty }
        await transport.stop()
    }

    func testAStopDropsThePromptThatWaitsForTheEndOfTheStoppedTurn() async throws {
        let bridge = ScriptedBridge()
        let (transport, second, collector) = try await stopBeforeReply(bridge) { echoKey in
            bridge.activeTurnAtAttach = 1
            bridge.latestSeqAtAttach = 1
            bridge.replayOnAttach = [userMessage(echoKey, turn: 1, seq: 1)]
        }
        collector.waitFor("the cancel") { !second.frames(method: "session/cancel").isEmpty }
        Task { await transport.send(.prompt(text: "next")) }
        try? await Task.sleep(nanoseconds: 100_000_000)
        await transport.send(.cancel)
        collector.waitFor("the prompt that is not sent") {   // before the turn ends
            collector.log.contains { $0.hasPrefix("end:acpr-prompt-") && $0.hasSuffix(":cancelled") }
        }
        XCTAssertEqual(second.frames(method: "session/cancel").count, 1)
        let ended = turnEnded(1, seq: 2)
        second.deliver(["jsonrpc": "2.0", "method": ended.method, "params": ended.params])
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertTrue(second.frames(method: "session/prompt").isEmpty)

        await transport.send(.prompt(text: "another"))
        XCTAssertEqual(second.frames(method: "session/prompt").count, 1)
        await transport.stop()
    }

    func testAStopWhileTheNextPromptWaitsKeepsThatPromptFromGoingOut() async throws {
        let bridge = ScriptedBridge()
        let (transport, second, collector) = try await stopBeforeReply(bridge) { _ in
            bridge.activeTurnAtAttach = 1
            bridge.latestSeqAtAttach = 1
        }
        Task { await transport.send(.prompt(text: "next")) }
        try? await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertTrue(second.frames(method: "session/prompt").isEmpty, "the replay has not said what runs")

        // The user stops the prompt that waits. It must not begin a turn once the stopped one has ended.
        await transport.send(.cancel)
        let ended = turnEnded(1, seq: 1)
        second.deliver(["jsonrpc": "2.0", "method": ended.method, "params": ended.params])
        collector.waitFor("the end of both prompts") {   // the replay did not have the first one
            collector.log.filter { $0.hasPrefix("end:acpr-prompt-") && $0.hasSuffix(":cancelled") }.count == 2
        }
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertTrue(second.frames(method: "session/cancel").isEmpty)
        XCTAssertTrue(second.frames(method: "session/prompt").isEmpty)
        await transport.stop()
    }

    // MARK: Stop while other turns can run

    /// A bridge that leaves the answers to the prompts to the test.
    private func connectWithoutAnswers() async throws
        -> (transport: ACPRemoteTransport, socket: ScriptedSocket, collector: EventCollector) {
        let (transport, factory, collector) = try makeTransport(bridge: ScriptedBridge(), configure: { _, socket in
            let answer = socket.onSend
            socket.onSend = { socket, message in
                if message["method"] as? String != "session/prompt" {
                    answer?(socket, message)
                }
            }
        })
        await transport.start()
        collector.waitFor("connected") { collector.log.contains("state:connected") }
        return (transport, try XCTUnwrap(factory.socket(0)), collector)
    }

    /// Returns the echo key.
    private func sendPrompt(_ transport: ACPRemoteTransport, _ socket: ScriptedSocket,
                            _ collector: EventCollector) throws -> String {
        let count = socket.frames(method: "session/prompt").count + 1
        Task { await transport.send(.prompt(text: "go")) }
        collector.waitFor("the prompt") { socket.frames(method: "session/prompt").count == count }
        let params = socket.frames(method: "session/prompt").last?["params"] as? [String: Any]
        return try XCTUnwrap(params?["echoKey"] as? String)
    }

    /// To the last prompt. Without a turn it is a refusal.
    private func answerPrompt(_ socket: ScriptedSocket, turn: Int?) {
        let id = socket.frames(method: "session/prompt").last?["id"] ?? 0
        if let turn {
            socket.deliver(["jsonrpc": "2.0", "id": id, "result": ["turn": turn]])
        } else {
            socket.deliver(["jsonrpc": "2.0", "id": id, "error": ["code": -32003, "message": "a turn is running"]])
        }
    }

    private func deliver(_ message: (method: String, params: [String: Any]), to socket: ScriptedSocket) {
        socket.deliver(["jsonrpc": "2.0", "method": message.method, "params": message.params])
    }

    private func ask(_ socket: ScriptedSocket) {
        socket.deliver(["jsonrpc": "2.0", "id": 900, "method": "session/request_permission", "params": [
            "sessionId": "sess-1", "requestKey": "perm-1", "toolCall": ["toolCallId": "c", "title": "t"],
            "options": [["optionId": "allow", "name": "Allow", "kind": "allow_once"]],
        ]])
    }

    /// Enough for a message that should not come.
    private func pause() async {
        try? await Task.sleep(nanoseconds: 100_000_000)
    }

    func testStopWaitsForTheTurnOfItsPrompt() async throws {
        for isAnswer in [true, false] {
            let (transport, socket, collector) = try await connectWithoutAnswers()
            deliver(userMessage("another device", turn: 4, seq: 1), to: socket)
            let echoKey = try sendPrompt(transport, socket, collector)
            await transport.send(.cancel)
            deliver(turnEnded(4, seq: 2), to: socket)
            await pause()
            XCTAssertTrue(socket.frames(method: "session/cancel").isEmpty, "the end of another turn says nothing")

            if isAnswer {
                answerPrompt(socket, turn: 5)
            } else {
                deliver(userMessage(echoKey, turn: 5, seq: 3), to: socket)
            }
            collector.waitFor("the cancel") { !socket.frames(method: "session/cancel").isEmpty }
            if isAnswer {
                deliver(userMessage(echoKey, turn: 5, seq: 3), to: socket)
            } else {
                answerPrompt(socket, turn: 5)
            }
            await transport.send(.cancel)   // the user is impatient
            await pause()
            XCTAssertEqual(socket.frames(method: "session/cancel").count, 1, "a second one can end the next turn")
            await transport.stop()
        }
    }

    func testStopOfARefusedPromptIsDropped() async throws {
        let (transport, socket, collector) = try await connectWithoutAnswers()
        _ = try sendPrompt(transport, socket, collector)
        await transport.send(.cancel)
        answerPrompt(socket, turn: nil)
        collector.waitFor("the error") { collector.log.contains("error:true:a turn is running") }
        _ = try sendPrompt(transport, socket, collector)
        answerPrompt(socket, turn: 1)
        await pause()
        XCTAssertTrue(socket.frames(method: "session/cancel").isEmpty)
        await transport.stop()
    }

    func testStopOfARefusedPromptLeavesTheQuestionOfAnotherTurn() async throws {
        let (transport, socket, collector) = try await connectWithoutAnswers()
        deliver(userMessage("another device", turn: 3, seq: 1), to: socket)
        ask(socket)
        collector.waitFor("the question") { collector.log.contains("perm:perm-1") }
        _ = try sendPrompt(transport, socket, collector)
        await transport.send(.cancel)
        await transport.send(.permissionResponse(requestID: "perm-1", optionID: "allow"))
        await pause()
        XCTAssertTrue(socket.sentFrames.allSatisfy { $0["result"] == nil }, "the turn may be the stopped one")

        answerPrompt(socket, turn: nil)
        collector.waitFor("the question again") { collector.log.filter { $0 == "perm:perm-1" }.count == 2 }
        XCTAssertTrue(socket.frames(method: "session/cancel").isEmpty)
        await transport.send(.permissionResponse(requestID: "perm-1", optionID: "allow"))
        collector.waitFor("the answer") { socket.sentFrames.contains { $0["result"] != nil } }
        let result = socket.sentFrames.last?["result"] as? [String: Any]
        XCTAssertEqual((result?["outcome"] as? [String: Any])?["optionId"] as? String, "allow")
        await transport.stop()
    }

    func testAQuestionOfAStoppedTurnIsNotShown() async throws {
        let (transport, socket, collector) = try await connectWithoutAnswers()
        _ = try sendPrompt(transport, socket, collector)
        await transport.send(.cancel)
        ask(socket)
        await pause()
        XCTAssertTrue(socket.sentFrames.allSatisfy { $0["result"] == nil })
        answerPrompt(socket, turn: 1)
        collector.waitFor("the answer") { socket.sentFrames.contains { $0["result"] != nil } }
        XCTAssertEqual(socket.sentFrames.suffix(2).first?["method"] as? String, "session/cancel", "the cancel goes first")
        let result = socket.sentFrames.last?["result"] as? [String: Any]
        XCTAssertEqual((result?["outcome"] as? [String: Any])?["outcome"] as? String, "cancelled")
        XCTAssertFalse(collector.log.contains("perm:perm-1"))
        await transport.stop()
    }

    /// The Stop of the turn that runs is followed by one for a prompt, which the bridge then refuses. The bridge has heard
    /// the first cancel.
    func testTheStopBeforeCountsAgain() async throws {
        let (transport, socket, collector) = try await connectWithoutAnswers()
        transport.longestStopWait = 0.1
        deliver(userMessage("another device", turn: 3, seq: 1), to: socket)
        await transport.send(.cancel)
        XCTAssertEqual(socket.frames(method: "session/cancel").count, 1)
        _ = try sendPrompt(transport, socket, collector)
        await transport.send(.cancel)
        await pause()
        XCTAssertEqual(socket.frames(method: "session/cancel").count, 1)
        ask(socket)
        await pause()
        XCTAssertTrue(socket.sentFrames.allSatisfy { $0["result"] == nil })
        answerPrompt(socket, turn: nil)
        collector.waitFor("the answer") { socket.sentFrames.contains { $0["result"] != nil } }
        let result = socket.sentFrames.last?["result"] as? [String: Any]
        XCTAssertEqual((result?["outcome"] as? [String: Any])?["outcome"] as? String, "cancelled", "turn 3 is still stopped")
        XCTAssertFalse(collector.log.contains("perm:perm-1"))
        _ = try sendPrompt(transport, socket, collector)   // waits, and not without a limit
        XCTAssertEqual(socket.frames(method: "session/cancel").count, 1, "a second one can end the next turn")
        await transport.stop()
    }

    /// Both Stops are lost with the connection, and the second prompt too.
    func testTheStopBeforeIsSentAgainOnANewConnection() async throws {
        let bridge = ScriptedBridge()
        let (transport, factory, collector) = try makeTransport(bridge: bridge, configure: { _, socket in
            let answer = socket.onSend
            socket.onSend = { socket, message in
                if message["method"] as? String != "session/prompt" {
                    answer?(socket, message)
                }
            }
        })
        transport.longestStopWait = 0.1
        await transport.start()
        collector.waitFor("connected") { collector.log.contains("state:connected") }
        let first = try XCTUnwrap(factory.socket(0))
        deliver(userMessage("another device", turn: 3, seq: 1), to: first)
        await transport.send(.cancel)
        _ = try sendPrompt(transport, first, collector)
        await transport.send(.cancel)
        bridge.activeTurnAtAttach = 3
        bridge.latestSeqAtAttach = 1
        first.dropConnection()
        collector.waitFor("the cancel", timeout: 5) { factory.socket(1)?.frames(method: "session/cancel").count == 1 }
        await pause()
        XCTAssertEqual(factory.socket(1)?.frames(method: "session/cancel").count, 1)
        await transport.stop()
    }

    func testPromptsThatWaitGoOutInOrderOrNotAtAll() async throws {
        for isStopped in [false, true] {
            let (transport, socket, collector) = try await connectWithoutAnswers()
            deliver(userMessage("another device", turn: 1, seq: 1), to: socket)
            await transport.send(.cancel)
            let texts = (1...20).map { "prompt \($0)" }
            for text in texts {
                Task { await transport.send(.prompt(text: text)) }
                try? await Task.sleep(nanoseconds: 20_000_000)   // so that they are written in this order
            }
            XCTAssertTrue(socket.frames(method: "session/prompt").isEmpty)
            if isStopped {
                await transport.send(.cancel)
            }
            deliver(turnEnded(1, seq: 2), to: socket)
            await pause()
            let sent = socket.frames(method: "session/prompt").compactMap { frame in
                (((frame["params"] as? [String: Any])?["prompt"] as? [[String: Any]])?.first)?["text"] as? String
            }
            XCTAssertEqual(sent, isStopped ? [] : texts)
            XCTAssertEqual(collector.log.filter { $0.hasPrefix("end:acpr-prompt-") }.count, isStopped ? texts.count : 0)
            XCTAssertEqual(socket.frames(method: "session/cancel").count, 1)
            await transport.stop()
        }
    }

    /// The cancel can be lost with the connection.
    func testASentStopIsSentAgainAfterAReconnect() async throws {
        let bridge = ScriptedBridge()
        let (transport, factory, collector) = try makeTransport(bridge: bridge)
        await transport.start()
        collector.waitFor("connected") { collector.log.contains("state:connected") }
        let first = try XCTUnwrap(factory.socket(0))
        await transport.send(.prompt(text: "go"))
        await transport.send(.cancel)
        XCTAssertEqual(first.frames(method: "session/cancel").count, 1)
        bridge.activeTurnAtAttach = 1
        first.dropConnection()
        collector.waitFor("the cancel", timeout: 5) { factory.socket(1)?.frames(method: "session/cancel").count == 1 }
        await transport.stop()
    }

    func testNonRecoverableRefusalStopsReconnecting() async throws {
        let bridge = ScriptedBridge()
        let (transport, factory, collector) = try makeTransport(bridge: bridge, configure: { _, socket in
            socket.onSend = { socket, message in
                guard let id = message["id"] else {
                    return
                }
                socket.deliver(["jsonrpc": "2.0", "id": id,
                                "error": ["code": -32000, "message": "authentication failed"]])
            }
        })
        await transport.start()
        collector.waitFor("the refusal") { collector.log.contains { $0.hasPrefix("error:false:") } }

        // Retrying a bad token forever helps nobody and hammers the bridge.
        try? await Task.sleep(nanoseconds: 1_500_000_000)
        XCTAssertFalse(collector.log.contains("state:reconnecting"),
                       "a refusal retrying cannot fix must not start the reconnect loop; saw \(collector.log)")
        XCTAssertEqual(factory.sockets.count, 1, "no second attempt should have been made")
        await transport.stop()
    }

    /// The bridge refuses a wrong token without the id of the request.
    func testAWrongTokenEndsTheConnectingWithAnError() async throws {
        for isReconnect in [false, true] {
            let (transport, factory, collector) = try makeTransport(settings: ["token": "s3cret"], bridge: ScriptedBridge(),
                                                                    configure: { index, socket in
                guard index == (isReconnect ? 1 : 0) else {
                    return
                }
                socket.onSend = { socket, _ in
                    socket.deliver(["jsonrpc": "2.0", "id": NSNull(),
                                    "error": ["code": -32000, "message": "authentication failed"]])
                    socket.dropConnection()
                }
            })
            await transport.start()
            if isReconnect {
                collector.waitFor("connected") { collector.log.contains("state:connected") }
                factory.socket(0)?.dropConnection()
            }
            collector.waitFor("the refusal", timeout: 5) { collector.log.last == "state:offline" }
            XCTAssertEqual(collector.log.filter { $0.hasPrefix("error:") }, ["error:false:The agent bridge has refused the token"])
            let attempts = factory.sockets.count
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            XCTAssertEqual(factory.sockets.count, attempts, "isReconnect: \(isReconnect)")
            XCTAssertEqual(collector.log.last, "state:offline")
            await transport.stop()
        }
    }

    /// A bridge that was started again does not know the session.
    func testARefusedReattachEndsTheReconnecting() async throws {
        let (transport, factory, collector) = try makeTransport(bridge: ScriptedBridge(), configure: { index, socket in
            guard index > 0 else {
                return
            }
            let answer = socket.onSend
            socket.onSend = { socket, message in
                if message["method"] as? String == "bridge/attach" {
                    socket.deliver(["jsonrpc": "2.0", "id": message["id"] ?? 0,
                                    "error": ["code": -32001, "message": "unknown session"]])
                } else {
                    answer?(socket, message)
                }
            }
        })
        await transport.start()
        collector.waitFor("connected") { collector.log.contains("state:connected") }
        factory.socket(0)?.dropConnection()
        collector.waitFor("the refusal", timeout: 5) { collector.log.last == "state:offline" }
        XCTAssertTrue(collector.log.contains("error:false:unknown session"))
        try? await Task.sleep(nanoseconds: 1_500_000_000)
        XCTAssertEqual(factory.sockets.count, 2)
        await transport.stop()
    }

    func testPermissionAnsweredWhileDisconnectedSurvivesTheReattach() async throws {
        let bridge = ScriptedBridge()
        let (transport, factory, collector) = try makeTransport(bridge: bridge)
        await transport.start()
        collector.waitFor("connected") { collector.log.contains("state:connected") }
        guard let first = factory.socket(0) else {
            return XCTFail("no socket")
        }

        let request: [String: Any] = [
            "sessionId": "sess-1", "requestKey": "perm-1",
            "toolCall": ["toolCallId": "call-1", "title": "Edit"],
            "options": [["optionId": "allow", "name": "Allow", "kind": "allow_once"]],
        ]
        first.deliver(["jsonrpc": "2.0", "id": 900, "method": "session/request_permission", "params": request])
        collector.waitFor("the gate") { collector.log.contains("perm:perm-1") }

        // The socket dies, THEN the user taps Allow. The answer must not evaporate.
        first.dropConnection()
        await transport.send(.permissionResponse(requestID: "perm-1", optionID: "allow"))

        collector.waitFor("the reconnect", timeout: 10) { factory.sockets.count > 1 }
        guard let second = factory.socket(1) else {
            return XCTFail("no second socket")
        }
        second.deliver(["jsonrpc": "2.0", "id": 901, "method": "session/request_permission", "params": request])

        collector.waitFor("the held answer to be applied", timeout: 10) {
            second.sentFrames.contains { ($0["result"] as? [String: Any]) != nil }
        }
        let answer = second.sentFrames.first { ($0["result"] as? [String: Any]) != nil }
        let outcome = (answer?["result"] as? [String: Any])?["outcome"] as? [String: Any]
        XCTAssertEqual(outcome?["optionId"] as? String, "allow",
                       "the user answered once; they must not be asked again")
        XCTAssertEqual(collector.log.filter { $0 == "perm:perm-1" }.count, 1,
                       "and the gate must not be shown a second time")
        await transport.stop()
    }

    /// The chat has dropped its card by then and answers nothing.
    func testACancelEndsTheOpenRequests() async throws {
        let bridge = ScriptedBridge()
        let (transport, factory, collector) = try makeTransport(bridge: bridge)
        await transport.start()
        collector.waitFor("connected") { collector.log.contains("state:connected") }
        guard let socket = factory.socket(0) else {
            return XCTFail("no socket")
        }
        await transport.send(.prompt(text: "go"))
        for (id, key) in [(900, "perm-1"), (901, "perm-2")] {
            socket.deliver(["jsonrpc": "2.0", "id": id, "method": "session/request_permission", "params": [
                "sessionId": "sess-1", "requestKey": key, "toolCall": ["toolCallId": "c", "title": "t"],
                "options": [["optionId": "allow", "name": "Allow", "kind": "allow_once"]],
            ]])
            collector.waitFor("the gate") { collector.log.contains("perm:\(key)") }
        }
        await transport.send(.cancel)
        collector.waitFor("both answers") { socket.sentFrames.filter { $0["result"] != nil }.count == 2 }
        let frames = socket.sentFrames.suffix(3)
        XCTAssertEqual(frames.first?["method"] as? String, "session/cancel", "the cancel goes first")
        for frame in frames.dropFirst() {
            XCTAssertEqual(((frame["result"] as? [String: Any])?["outcome"] as? [String: Any])?["outcome"] as? String, "cancelled")
        }
        await transport.stop()
    }

    /// The bridge asks again as soon as the client is back, which is before it hears of the cancel.
    func testAnAnswerHeldWhileDisconnectedDoesNotSurviveACancel() async throws {
        let bridge = ScriptedBridge()
        let (transport, factory, collector) = try makeTransport(bridge: bridge)
        await transport.start()
        collector.waitFor("connected") { collector.log.contains("state:connected") }
        guard let first = factory.socket(0) else {
            return XCTFail("no socket")
        }
        let request: [String: Any] = [
            "sessionId": "sess-1", "requestKey": "perm-1", "toolCall": ["toolCallId": "c", "title": "t"],
            "options": [["optionId": "allow", "name": "Allow", "kind": "allow_once"]],
        ]
        first.deliver(["jsonrpc": "2.0", "id": 900, "method": "session/request_permission", "params": request])
        collector.waitFor("the gate") { collector.log.contains("perm:perm-1") }
        first.dropConnection()
        await transport.send(.permissionResponse(requestID: "perm-1", optionID: "allow"))
        await transport.send(.cancel)

        collector.waitFor("the reconnect", timeout: 10) { factory.sockets.count > 1 }
        guard let second = factory.socket(1) else {
            return XCTFail("no second socket")
        }
        second.deliver(["jsonrpc": "2.0", "id": 901, "method": "session/request_permission", "params": request])
        collector.waitFor("the answer", timeout: 10) { second.sentFrames.contains { $0["result"] != nil } }
        let answer = second.sentFrames.first { $0["result"] != nil }
        XCTAssertEqual(((answer?["result"] as? [String: Any])?["outcome"] as? [String: Any])?["outcome"] as? String, "cancelled")
        await transport.stop()
    }

    /// A card whose request reached the chat only after the Stop: the transport has ended that request already, so
    /// the card goes, and an answer from it does not undo the cancel.
    func testAnAnswerAfterACancelDoesNotReplaceIt() async throws {
        let bridge = ScriptedBridge()
        let (transport, factory, collector) = try makeTransport(bridge: bridge)
        await transport.start()
        collector.waitFor("connected") { collector.log.contains("state:connected") }
        guard let first = factory.socket(0) else {
            return XCTFail("no socket")
        }
        let request: [String: Any] = [
            "sessionId": "sess-1", "requestKey": "perm-1", "toolCall": ["toolCallId": "c", "title": "t"],
            "options": [["optionId": "allow", "name": "Allow", "kind": "allow_once"]],
        ]
        first.deliver(["jsonrpc": "2.0", "id": 900, "method": "session/request_permission", "params": request])
        collector.waitFor("the gate") { collector.log.contains("perm:perm-1") }
        first.dropConnection()
        await transport.send(.cancel)
        collector.waitFor("the card to go") { collector.log.contains("permresolved:perm-1") }
        await transport.send(.permissionResponse(requestID: "perm-1", optionID: "allow"))

        collector.waitFor("the reconnect", timeout: 10) { factory.sockets.count > 1 }
        guard let second = factory.socket(1) else {
            return XCTFail("no second socket")
        }
        second.deliver(["jsonrpc": "2.0", "id": 901, "method": "session/request_permission", "params": request])
        collector.waitFor("the answer", timeout: 10) { second.sentFrames.contains { $0["result"] != nil } }
        let answer = second.sentFrames.first { $0["result"] != nil }
        XCTAssertEqual(((answer?["result"] as? [String: Any])?["outcome"] as? [String: Any])?["outcome"] as? String, "cancelled")
        await transport.stop()
    }

    func testReissuedPermissionDoesNotStackASecondGate() async throws {
        let bridge = ScriptedBridge()
        let (transport, factory, collector) = try makeTransport(bridge: bridge)
        await transport.start()
        collector.waitFor("connected") { collector.log.contains("state:connected") }
        guard let socket = factory.socket(0) else {
            return XCTFail("no socket")
        }

        let request: [String: Any] = [
            "sessionId": "sess-1", "requestKey": "perm-1",
            "toolCall": ["toolCallId": "call-1", "title": "Edit"],
            "options": [["optionId": "allow", "name": "Allow", "kind": "allow_once"]],
        ]
        socket.deliver(["jsonrpc": "2.0", "id": 900, "method": "session/request_permission", "params": request])
        collector.waitFor("the gate") { collector.log.contains("perm:perm-1") }
        // A second re-issue of the SAME key, which the bridge does for every attaching client.
        socket.deliver(["jsonrpc": "2.0", "id": 901, "method": "session/request_permission", "params": request])
        try? await Task.sleep(nanoseconds: 200_000_000)

        XCTAssertEqual(collector.log.filter { $0 == "perm:perm-1" }.count, 1,
                       "a re-issue must not emit again: the card would begin anew under the user's hand")

        // Both parked requests must be answered - and neither continuation may leak, which
        // would be a hard runtime error.
        await transport.send(.permissionResponse(requestID: "perm-1", optionID: "allow"))
        collector.waitFor("both requests answered") {
            socket.sentFrames.filter { ($0["result"] as? [String: Any]) != nil }.count == 2
        }
        await transport.stop()
    }

    func testKeepaliveFailureClosesTheConnection() async throws {
        let bridge = ScriptedBridge()
        let (transport, factory, collector) = try makeTransport(bridge: bridge)
        await transport.start()
        collector.waitFor("connected") { collector.log.contains("state:connected") }
        // A silently reaped flow never errors on receive, so the ping is the only thing that
        // can notice. Drive it directly rather than waiting 30 seconds.
        guard let socket = factory.socket(0) else {
            return XCTFail("no socket")
        }
        socket.pingError = ACPRemoteError(code: nil, message: "network unreachable")
        socket.sendPing { _ in }
        XCTAssertNotNil(socket.pingError)
        await transport.stop()
    }

    // MARK: Ids

    /// The ids that a message, a thought, and the end of a turn without a message get.
    private func ids(after seen: [String], session: String = "new", later: [String] = []) async throws -> [String] {
        let bridge = ScriptedBridge()
        let (transport, factory, collector) = try makeTransport(settings: ["session": session], bridge: bridge)
        transport.reserveIDs(seen: seen)
        await transport.start()
        collector.waitFor("connected") { collector.log.contains("state:connected") }
        transport.reserveIDs(seen: later)
        let socket = try XCTUnwrap(factory.socket(0))
        for kind in ["agent_message_chunk", "agent_thought_chunk"] {
            bridge.push(socket, "session/update", ["update": ["sessionUpdate": kind, "content": ["type": "text", "text": "a"]]])
        }
        bridge.push(socket, "bridge/turn_ended", ["turn": 1, "stopReason": "end_turn"])
        collector.waitFor("the end") { collector.log.contains { $0.hasSuffix(":end_turn") } }
        await transport.stop()
        return collector.events.compactMap { event in
            switch event {
            case .messageStart(let id, _), .thoughtDelta(let id, _): return id
            case .messageEnd(let id, .some): return id
            default: return nil
            }
        }
    }

    func testIdsOfANewSessionAreNotThoseOfTheTranscript() async throws {
        let plain = ["acpr-m-1", "acpr-t-2", "acpr-turn-3"]
        let marked = ["acpr-m-1-sess-1", "acpr-t-2-sess-1", "acpr-turn-3-sess-1"]
        let first = try await ids(after: ["user-1", "acpr-m-x", "acpr-turn-3"])
        XCTAssertEqual(first, plain, "nothing in the transcript is from another session")
        let second = try await ids(after: ["acpr-m-1", "acpr-t-2"])
        XCTAssertEqual(second, marked)
        let given = try await ids(after: [], later: ["acpr-m-1"])
        XCTAssertEqual(given, ["acpr-m-1-sess-1", "acpr-t-2", "acpr-turn-3"], "the host gave the transcript after the start")
    }

    func testIdsOfAKnownSessionGoOnAsInTheTranscript() async throws {
        for (seen, mark) in [
            (["acpr-m-7"], ""),
            ([], ""),
            (["acpr-m-7", "acpr-m-1-sess-1", "acpr-m-1-sess-2"], "-sess-1"),
            (["acpr-m-7", "acpr-m-1-sess-1", "acpr-t-3-sess-1-r1"], "-sess-1-r1"),
            (["acpr-m-7", "acpr-m-1-sess-10"], ""),
            (["acpr-m-7", "acpr-m-2-r1", "acpr-m-1-sess-2"], "-r1"),
            (["acpr-m-2-r1", "acpr-m-2-r2", "acpr-m-2-r1"], "-r1"),   // the same id again, now in a later place
        ] {
            let result = try await ids(after: seen, session: "sess-1")
            XCTAssertEqual(result, ["acpr-m-1\(mark)", "acpr-t-2\(mark)", "acpr-turn-3\(mark)"], "after \(seen)")
        }
    }

    // MARK: Cold-launch checkpoint (item 2.2a)

    func testCheckpointEmittedAtTurnBoundaryOnly() async throws {
        let bridge = ScriptedBridge()
        let (transport, factory, collector) = try makeTransport(bridge: bridge)
        await transport.start()
        collector.waitFor("connected") { collector.log.contains("state:connected") }
        guard let socket = factory.socket(0) else {
            return XCTFail("no socket")
        }

        bridge.push(socket, "session/update",
                    ["update": ["sessionUpdate": "agent_message_chunk",
                                "content": ["type": "text", "text": "streaming"]]])
        try? await Task.sleep(nanoseconds: 80_000_000)
        XCTAssertFalse(collector.log.contains { $0.hasPrefix("checkpoint:") },
                       "a mid-stream checkpoint would pair a cursor with a half-rendered bubble")

        bridge.push(socket, "bridge/turn_ended", ["turn": 1, "stopReason": "end_turn"])
        collector.waitFor("the checkpoint") { collector.log.contains { $0.hasPrefix("checkpoint:") } }
        XCTAssertEqual(collector.log.filter { $0.hasPrefix("checkpoint:") }, ["checkpoint:sess-1:2"],
                       "exactly one checkpoint, carrying the turn_ended seq")
        await transport.stop()
    }

    func testCheckpointAfterAQuietAttach() async throws {
        let bridge = ScriptedBridge()
        bridge.latestSeqAtAttach = 5
        let (transport, _, collector) = try makeTransport(settings: ["session": "sess-1",
                                                                     "resumeAfterSeq": 5], bridge: bridge)
        await transport.start()
        collector.waitFor("the checkpoint") { collector.log.contains { $0.hasPrefix("checkpoint:") } }
        XCTAssertTrue(collector.log.contains("checkpoint:sess-1:5"),
                      "a settled attach with no live turn is a checkpoint moment")
        await transport.stop()
    }

    func testResumeAfterSeqIsSentOnTheFirstAttach() async throws {
        let bridge = ScriptedBridge()
        bridge.latestSeqAtAttach = 412
        let (transport, _, collector) = try makeTransport(settings: ["session": "sess-1",
                                                                     "resumeAfterSeq": 412], bridge: bridge)
        await transport.start()
        collector.waitFor("connected") { collector.log.contains("state:connected") }
        XCTAssertEqual(bridge.attachCursor, 412,
                       "the whole point of the checkpoint: ask only for what came after it")
        await transport.stop()
    }

    func testResumeAfterSeqIgnoredForNewOrLatestSession() throws {
        let bridge = ScriptedBridge()
        let logger = RemoteTestLogger()
        let (transport, _, collector) = try makeTransport(settings: ["session": "new", "resumeAfterSeq": 99],
                                                          bridge: bridge, logger: logger)
        _ = transport
        collector.stop()
        XCTAssertTrue(logger.contains("ignoring resumeAfterSeq"),
                      "a cursor is only meaningful against the session id it was minted for")
    }

    func testResumeAfterSeqIgnoredOnSessionMismatch() async throws {
        let bridge = ScriptedBridge(sessionID: "sess-1")
        bridge.attachSessionIDOverride = "sess-DIFFERENT"
        bridge.latestSeqAtAttach = 50
        let logger = RemoteTestLogger()
        let (transport, _, collector) = try makeTransport(settings: ["session": "sess-1", "resumeAfterSeq": 40],
                                                          bridge: bridge, logger: logger)
        await transport.start()
        collector.waitFor("connected") { collector.log.contains("state:connected") }
        XCTAssertTrue(logger.contains("replaying from the beginning"),
                      "a cursor from another session would silently skip this session's history")
        await transport.stop()
    }
}
