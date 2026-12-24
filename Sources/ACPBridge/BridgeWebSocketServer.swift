// Sources/ACPBridge/BridgeWebSocketServer.swift
//
// The network half of the bridge: an NWListener speaking WebSocket, and one
// BridgeClientConnection per attached client carrying JSON-RPC 2.0, one message per TEXT
// frame.
//
// The framing deliberately mirrors ACPConnection.handleLine - method+id is a request,
// method alone is a notification, id alone is a response - because the bridge is a
// JSON-RPC proxy in both directions and two different dispatch shapes in one process would
// be a standing source of bugs. The difference is only what carries the bytes: newline
// framing over a pipe there, TEXT frames here.

#if os(macOS)

import Foundation
import Network
import ChatView
import ChatViewACP

/// One connected client. Owns its socket, its outbound request ids, and the continuations
/// waiting on their answers.
package final class BridgeClientConnection: @unchecked Sendable {

    package let id = UUID()

    private let connection: NWConnection
    private let logger: any ChatLogger
    private let queue: DispatchQueue

    private let lock = NSLock()
    private var nextRequestID = 1
    private var pending: [Int: CheckedContinuation<[String: Any], any Error>] = [:]
    private var closed = false

    /// Set by the server once the connection is accepted. Inbound messages are handed over
    /// verbatim; this class does no protocol interpretation of its own.
    package var onMessage: (@Sendable (BridgeClientConnection, [String: Any]) -> Void)?
    package var onClose: (@Sendable (BridgeClientConnection) -> Void)?
    /// The server's own cleanup, kept separate from `onClose` so a consumer assigning that
    /// property cannot unregister the connection from the server's table.
    var onCloseInternal: (@Sendable (BridgeClientConnection) -> Void)?

    init(connection: NWConnection, logger: any ChatLogger, queue: DispatchQueue) {
        self.connection = connection
        self.logger = logger
        self.queue = queue
    }

    func start() {
        connection.stateUpdateHandler = { [weak self] state in
            guard let self else {
                return
            }
            switch state {
            case .ready:
                // Network answers a refused client with an error and then keeps the connection open.
                if self.isRefused {
                    self.close()
                }
            case .failed(let error):
                self.logger.log("acp-bridge: client \(self.id) failed: \(error)", .warning)
                self.close()
            case .cancelled:
                self.close()
            default:
                break
            }
        }
        connection.start(queue: queue)
        receiveNext()
    }

    /// A mark on the answer to a client the server refuses. It is read back here, as the handler that refuses is not told
    /// which connection it answers, and it is not sent.
    static let refusal = (name: "Bridge-Refused", value: "1")

    private var isRefused: Bool {
        let metadata = connection.metadata(definition: NWProtocolWebSocket.definition) as? NWProtocolWebSocket.Metadata
        return metadata?.additionalServerHeaders?.contains { name, _ in name == Self.refusal.name } ?? false
    }

    private func receiveNext() {
        connection.receiveMessage { [weak self] content, context, _, error in
            guard let self else {
                return
            }
            if let error {
                self.logger.log("acp-bridge: client \(self.id) receive error: \(error)", .warning)
                self.close()
                return
            }
            let metadata = context?.protocolMetadata(definition: NWProtocolWebSocket.definition)
                as? NWProtocolWebSocket.Metadata
            if metadata?.opcode == .close {
                self.close()
                return
            }
            // Binary frames are ignored rather than treated as an error: the spec says TEXT
            // only, and a client library that sends a stray ping payload should not lose its
            // session over it.
            if metadata?.opcode == .text, let content, !content.isEmpty {
                self.dispatch(content)
            }
            self.receiveNext()
        }
    }

    private func dispatch(_ data: Data) {
        guard let object = try? JSONSerialization.jsonObject(with: data) else {
            sendError(id: nil, code: -32700, message: "parse error")
            return
        }
        // No batching: a JSON array is a well-formed request the bridge chooses not to serve.
        guard let message = object as? [String: Any] else {
            sendError(id: nil, code: -32600, message: "batched requests are not supported")
            return
        }

        // A response to something the bridge asked (session/request_permission). Resume the
        // waiter under the lock and outside it call nothing - a continuation resumed while
        // holding a lock can re-enter this class on the same thread.
        if message["method"] == nil, let responseID = message["id"] as? Int {
            let continuation: CheckedContinuation<[String: Any], any Error>? = lock.withLock {
                pending.removeValue(forKey: responseID)
            }
            guard let continuation else {
                logger.log("acp-bridge: client \(id) answered unknown request id \(responseID)", .warning)
                return
            }
            if let error = message["error"] as? [String: Any] {
                continuation.resume(throwing: ACPConnectionError(code: error["code"] as? Int,
                                                                 message: (error["message"] as? String) ?? "client error"))
            } else {
                continuation.resume(returning: (message["result"] as? [String: Any]) ?? [:])
            }
            return
        }

        onMessage?(self, message)
    }

    // MARK: - Outbound

    /// Returns why the message cannot be sent, or nil. On a closed connection it is dropped, and that is nil too.
    @discardableResult
    package func send(_ object: [String: Any]) -> ACPConnectionError? {
        guard JSONSerialization.isValidJSONObject(object),
              let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) else {
            logger.log("acp-bridge: refusing to send an unserializable message to client \(id)", .error)
            return ACPConnectionError(code: nil, message: "the message cannot be written as JSON")
        }
        // The client would close the connection over it, reconnect, and ask for the same again.
        guard data.count <= ACPBridgeProtocol.maximumMessageSize else {
            logger.log("acp-bridge: refusing to send a message of \(data.count) bytes to client \(id)", .error)
            return ACPConnectionError(code: nil, message:
                "the message is longer than \(ACPBridgeProtocol.maximumMessageText)")
        }
        sendRaw(data)
        return nil
    }

    /// Sends bytes that are already a serialized JSON-RPC message. Replay uses this so a
    /// replayed notification is byte-identical to the one a live client received.
    package func sendRaw(_ data: Data) {
        if lock.withLock({ closed }) {
            return
        }
        let metadata = NWProtocolWebSocket.Metadata(opcode: .text)
        let context = NWConnection.ContentContext(identifier: "text", metadata: [metadata])
        connection.send(content: data, contentContext: context, isComplete: true,
                        completion: .contentProcessed { [weak self] error in
            if let error, let self {
                self.logger.log("acp-bridge: send to client \(self.id) failed: \(error)", .warning)
                self.close()
            }
        })
    }

    /// Takes the boxed id rather than a bare `Any?` on purpose. The unboxed form is what a
    /// caller reaches for by reflex after the id has been through a JSONRPCID, and passing the
    /// BOX by mistake produces an unserializable envelope that fails at runtime instead of at
    /// compile time. Making the box the only accepted type removes the trap.
    package func sendResult(id messageID: JSONRPCID, result: [String: Any]) {
        guard let value = messageID.value else {
            return
        }
        if let failure = send(["jsonrpc": "2.0", "id": value, "result": result]) {
            sendError(id: messageID, code: -32003, message: "The answer cannot be sent: \(failure.message)")
        }
    }

    package func sendError(id messageID: JSONRPCID, code: Int, message: String) {
        var envelope: [String: Any] = ["jsonrpc": "2.0", "error": ["code": code, "message": message]]
        envelope["id"] = messageID.value ?? NSNull()
        // An agent's error text or a name the client sent can make it too long, and the request would wait forever.
        if let failure = send(envelope) {
            envelope["error"] = ["code": code, "message": "The error cannot be sent: \(failure.message)"]
            send(envelope)
        }
    }

    package func sendError(id messageID: Any?, code: Int, message: String) {
        sendError(id: JSONRPCID(messageID), code: code, message: message)
    }

    /// Asks the client something and waits for its answer (only `session/request_permission`
    /// today). Throws if the socket closes first, so a caller never parks forever on a phone
    /// that went away.
    package func request(_ method: String, _ params: [String: Any]) async throws -> [String: Any] {
        let requestID: Int = try lock.withLock {
            if closed {
                throw ACPConnectionError(code: nil, message: "client disconnected")
            }
            let next = nextRequestID
            nextRequestID += 1
            return next
        }
        return try await withCheckedThrowingContinuation { continuation in
            let refused: Bool = lock.withLock {
                if closed {
                    return true
                }
                pending[requestID] = continuation
                return false
            }
            if refused {
                continuation.resume(throwing: ACPConnectionError(code: nil, message: "client disconnected"))
                return
            }
            // Not sent, so no answer will come: fail it here, unless a close already did.
            if let failure = send(["jsonrpc": "2.0", "id": requestID, "method": method, "params": params]),
               let waiting = lock.withLock({ pending.removeValue(forKey: requestID) }) {
                waiting.resume(throwing: failure)
            }
        }
    }

    package func close() {
        // The `closed` latch is the ONLY thing deciding who runs the teardown. An earlier
        // version also consulted `waiters` and `connection.state`, which let two concurrent
        // closers both pass (each seeing no waiters and a not-yet-cancelled connection) and
        // fire `onClose` twice - besides reading NWConnection.state off its own queue.
        let teardown: (ran: Bool, waiters: [CheckedContinuation<[String: Any], any Error>]) = lock.withLock {
            if closed {
                return (false, [])
            }
            closed = true
            let all = Array(pending.values)
            pending.removeAll()
            return (true, all)
        }
        guard teardown.ran else {
            return
        }
        for waiter in teardown.waiters {
            waiter.resume(throwing: ACPConnectionError(code: nil, message: "client disconnected"))
        }
        connection.cancel()
        // Both hooks fire. `onCloseInternal` belongs to the server (it drops the connection
        // from its table); `onClose` belongs to whoever accepted it. Collapsing them into one
        // settable property means the consumer's assignment silently replaces the server's
        // bookkeeping, and every connection then leaks for the bridge's lifetime.
        onCloseInternal?(self)
        onClose?(self)
    }

    package func closeAfterAuthFailure() {
        // 4401 is the bridge's "your token is wrong" close code; a client uses it to stop
        // retrying with the same credentials instead of hammering the listener.
        sendError(id: nil, code: -32000, message: "authentication failed")
        queue.asyncAfter(deadline: .now() + 0.1) { [weak self] in
            self?.close()
        }
    }
}

/// Carries a listener start failure back out of the state handler, which runs on the network
/// queue while `start` is blocked on a semaphore.
private final class StartFailureBox: @unchecked Sendable {
    private let lock = NSLock()
    private var error: (any Error)?

    func set(_ error: any Error) {
        lock.withLock { self.error = error }
    }

    func take() -> (any Error)? {
        lock.withLock { error }
    }
}

/// Accepts client connections and hands each one to `onConnection`.
package final class BridgeWebSocketServer: @unchecked Sendable {

    private let logger: any ChatLogger
    private let queue = DispatchQueue(label: "com.abracode.chatview.acp-bridge.net")
    private var listener: NWListener?
    private let lock = NSLock()
    private var connections: [UUID: BridgeClientConnection] = [:]

    package var onConnection: (@Sendable (BridgeClientConnection) -> Void)?

    package init(logger: any ChatLogger) {
        self.logger = logger
    }

    /// Starts listening and returns the bound port. Pass 0 to let the OS choose one, which is
    /// what the tests do so they never collide with a developer's running bridge.
    ///
    /// With `allowedOrigins`, the page of any other website is refused before the connection opens, so it cannot even
    /// try a token. A browser always names the page's origin and a page cannot change it; an app sends none and is not
    /// limited by the list.
    package func start(host: String, port: UInt16, allowedOrigins: BridgeOriginList? = nil) throws -> UInt16 {
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        // BIND to the configured host, do not merely prefer it. `acceptLocalOnly` means "local
        // LINK" (the LAN), not loopback, and handing NWListener only a port binds every
        // interface - so a config that said 127.0.0.1 was in fact reachable from the whole
        // network. This token is tool execution on this machine; that default has to be right.
        parameters.requiredLocalEndpoint = .hostPort(host: NWEndpoint.Host(host),
                                                     port: NWEndpoint.Port(rawValue: port) ?? .any)
        let websocket = NWProtocolWebSocket.Options()
        websocket.autoReplyPing = true
        websocket.maximumMessageSize = ACPBridgeProtocol.maximumMessageSize
        if let allowedOrigins {
            websocket.setClientRequestHandler(queue) { [logger] _, headers in
                let origins = headers.filter { $0.name.lowercased() == "origin" }.map(\.value)
                if let refused = origins.first(where: { !allowedOrigins.contains($0) }) {
                    // The value is the client's, and Network reads its bytes as Latin-1. It is cut and everything but
                    // printable ASCII is escaped, so that it cannot write lines (NEL, U+2028) or terminal controls
                    // (ESC, CSI) of its own in the log.
                    let shown = refused.unicodeScalars.prefix(200).map { scalar in
                        (0x20..<0x7F).contains(scalar.value) && scalar != "\"" && scalar != "\\"
                            ? String(scalar) : "\\u{\(String(scalar.value, radix: 16))}"
                    }.joined()
                    logger.log("acp-bridge: refused a page of \"\(shown)\", which is not in allowedOrigins", .warning)
                    return NWProtocolWebSocket.Response(status: .reject, subprotocol: nil,
                                                        additionalHeaders: [BridgeClientConnection.refusal])
                }
                return NWProtocolWebSocket.Response(status: .accept, subprotocol: nil)
            }
        }
        parameters.defaultProtocolStack.applicationProtocols.insert(websocket, at: 0)

        let listener = try NWListener(using: parameters)
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else {
                return
            }
            let client = BridgeClientConnection(connection: connection, logger: self.logger, queue: self.queue)
            client.onCloseInternal = { [weak self] closing in
                self?.lock.withLock { _ = self?.connections.removeValue(forKey: closing.id) }
            }
            self.lock.withLock { self.connections[client.id] = client }
            self.onConnection?(client)
            client.start()
        }

        let ready = DispatchSemaphore(value: 0)
        let startFailure = StartFailureBox()
        listener.stateUpdateHandler = { state in
            switch state {
            case .ready:
                ready.signal()
            case .failed(let error):
                startFailure.set(error)
                ready.signal()
            default:
                break
            }
        }
        listener.start(queue: queue)
        self.listener = listener

        if ready.wait(timeout: .now() + 10) == .timedOut {
            listener.cancel()
            throw ACPConnectionError(code: nil, message: "the bridge listener did not become ready within 10 seconds")
        }
        if let error = startFailure.take() {
            listener.cancel()
            throw error
        }
        guard let bound = listener.port?.rawValue else {
            listener.cancel()
            throw ACPConnectionError(code: nil, message: "the bridge listener reported no port")
        }
        return bound
    }

    /// Test seam: how many connections the server still holds. A number that never falls
    /// after clients disconnect is the connection leak this exists to pin.
    package var connectionCount: Int {
        lock.withLock { connections.count }
    }

    package func stop() {
        let all: [BridgeClientConnection] = lock.withLock {
            let values = Array(connections.values)
            connections.removeAll()
            return values
        }
        for client in all {
            client.close()
        }
        listener?.cancel()
        listener = nil
    }
}

#endif
