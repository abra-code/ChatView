// Sources/ACP/ACPRemoteConnection.swift
//
// The client half of the bridge protocol: JSON-RPC 2.0 over one WebSocket, one message per
// TEXT frame.
//
// This is the network twin of ACPConnection, and the dispatch shape is deliberately identical
// (method+id is a request, method alone is a notification, id alone is a response) minus the
// line buffering, since a frame is already a message. Ungated: unlike ACPConnection there is
// no subprocess here, so this compiles and runs on iOS, which is the entire point.
//
// Two invariants carried over from the stdio transport, both learned the hard way:
//
// - a handshake watchdog must close the SOCKET, never race the request. Racing an await
//   against a timeout in a task group deadlocks; closing the transport underneath the
//   pending continuation makes it throw through the normal error path.
// - close-fails-everything, exactly once. A connection object is single-use: one per
//   attempt. Reconnect logic lives OUTSIDE it, in the transport.

#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif
import ChatView

/// What the two ends of the bridge protocol have to agree on.
package enum ACPBridgeProtocol {
    /// The largest message either end takes, in bytes. A longer one closes the connection.
    package static let maximumMessageSize = 16 * 1024 * 1024
    /// The same, for people.
    package static let maximumMessageText = "\(maximumMessageSize / (1024 * 1024)) MB"
}

/// The socket the connection talks through. A protocol, not a concrete
/// URLSessionWebSocketTask, so tests can drive the whole client without a server (and so a
/// host on a platform with a better socket can supply one).
protocol ACPRemoteSocket: AnyObject, Sendable {
    func connect()
    func sendText(_ text: String)
    /// Round-trips a keepalive. A silently reaped flow (NAT timeout, a phone changing networks)
    /// never delivers a receive error, so without this the client can sit in `.connected` on a
    /// dead socket indefinitely - which on a phone is the common case, not the rare one.
    func sendPing(onPong: @escaping @Sendable ((any Error)?) -> Void)
    func close()
}

protocol ACPRemoteSocketDelegate: AnyObject, Sendable {
    func socketDidOpen()
    func socketDidReceiveText(_ text: String)
    func socketDidClose(error: (any Error)?)
}

protocol ACPRemoteSocketFactory: Sendable {
    func makeSocket(url: URL,
                    headers: [String: String],
                    delegate: any ACPRemoteSocketDelegate) -> any ACPRemoteSocket
}

/// A JSON-RPC error returned by the bridge, or a connection failure.
struct ACPRemoteError: Error, CustomStringConvertible {
    let code: Int?
    let message: String
    /// The message has never gone out, as opposed to one whose answer is missing.
    var isNotSent = false

    /// The bridge uses this code also for what the agent reports, when nobody has signed in to it.
    static let tokenRefusedCode = -32000
    static let tokenRefused = ACPRemoteError(code: tokenRefusedCode, message: "The agent bridge has refused the token")

    var description: String {
        if let code {
            return "\(message) (code \(code))"
        }
        return message
    }
}

final class ACPRemoteConnection: @unchecked Sendable, ACPRemoteSocketDelegate {

    typealias NotificationHandler = @Sendable (String, [String: Any]) -> Void
    /// A request FROM the bridge (only `session/request_permission` today). Returning nil
    /// answers with "method not found".
    typealias RequestHandler = @Sendable (String, [String: Any]) async -> [String: Any]?
    typealias OpenHandler = @Sendable () -> Void
    typealias CloseHandler = @Sendable ((any Error)?) -> Void

    private let logger: any ChatLogger
    private let onNotification: NotificationHandler
    private let onRequest: RequestHandler
    private let onOpen: OpenHandler
    private let onClose: CloseHandler

    private let lock = ChatLock()
    private var socket: (any ACPRemoteSocket)?
    private var nextRequestID = 1
    private var pending: [Int: CheckedContinuation<[String: Any], any Error>] = [:]
    private var closed = false
    private var keepalive: Task<Void, Never>?
    private static let pingInterval: TimeInterval = 30

    init(logger: any ChatLogger,
         onNotification: @escaping NotificationHandler,
         onRequest: @escaping RequestHandler,
         onOpen: @escaping OpenHandler,
         onClose: @escaping CloseHandler) {
        self.logger = logger
        self.onNotification = onNotification
        self.onRequest = onRequest
        self.onOpen = onOpen
        self.onClose = onClose
    }

    /// Hands the connection its socket and starts it. Separate from `init` only because the
    /// socket factory needs the connection as its delegate.
    func attach(socket: any ACPRemoteSocket) {
        let refused: Bool = lock.withLock {
            if closed {
                return true
            }
            self.socket = socket
            return false
        }
        if refused {
            // Closed before we were even wired up: do not leave a live socket behind.
            socket.close()
            return
        }
        socket.connect()
        startKeepalive()
    }

    private func startKeepalive() {
        let task = Task { [weak self] in
            while let self, !self.isClosed {
                try? await Task.sleep(nanoseconds: UInt64(Self.pingInterval * 1_000_000_000))
                if Task.isCancelled || self.isClosed {
                    return
                }
                let socket: (any ACPRemoteSocket)? = self.lock.withLock { self.closed ? nil : self.socket }
                socket?.sendPing { [weak self] error in
                    guard let self, let error else {
                        return
                    }
                    self.logger.log("acp-remote: keepalive failed; treating the socket as dead", .warning)
                    self.close(error: error)
                }
            }
        }
        lock.withLock { keepalive = task }
    }

    // MARK: - ACPRemoteSocketDelegate

    func socketDidOpen() {
        onOpen()
    }

    func socketDidReceiveText(_ text: String) {
        guard let data = text.data(using: .utf8),
              let message = ChatHostValue.parse(data) as? [String: Any] else {
            // A frame we cannot parse is dropped, not fatal: forward compatibility beats
            // tearing down a working session over one bad message.
            logger.log("acp-remote: dropping an unparseable frame", .warning)
            failRequest(answeredBy: text)
            return
        }

        if let method = message["method"] as? String {
            if let requestID = message["id"] {
                handleInboundRequest(method: method, id: requestID,
                                     params: (message["params"] as? [String: Any]) ?? [:])
            } else {
                onNotification(method, (message["params"] as? [String: Any]) ?? [:])
            }
            return
        }

        guard let responseID = ChatHostValue.wholeNumber(message["id"]) else {
            // Whom the bridge does not let in it tells so without the id of the request, and closes the connection.
            if message["id"].map(ChatHostValue.isNull) ?? true,
               ChatHostValue.wholeNumber((message["error"] as? [String: Any])?["code"]) == ACPRemoteError.tokenRefusedCode {
                close(error: ACPRemoteError.tokenRefused)
            }
            return
        }
        let continuation: CheckedContinuation<[String: Any], any Error>? = lock.withLock {
            pending.removeValue(forKey: responseID)
        }
        guard let continuation else {
            logger.log("acp-remote: response for an unknown request id \(responseID)", .warning)
            return
        }
        if let error = message["error"] as? [String: Any] {
            continuation.resume(throwing: ACPRemoteError(code: ChatHostValue.wholeNumber(error["code"]),
                                                         message: (error["message"] as? String) ?? "bridge error"))
        } else {
            continuation.resume(returning: (message["result"] as? [String: Any]) ?? [:])
        }
    }

    /// Fails the request that an unreadable message answers. Outside Apple platforms a message that nests too deep is
    /// unreadable as a whole, but its id is not. No other answer will come, so the request would wait until the
    /// connection closes.
    func failRequest(answeredBy text: String) {
        guard let message = ChatHostValue.object(from: text, keys: ["id", "method"]), message["method"] == nil,
              let responseID = ChatHostValue.wholeNumber(message["id"]),
              let waiting = lock.withLock({ pending.removeValue(forKey: responseID) }) else {
            return
        }
        waiting.resume(throwing: ACPRemoteError(code: nil, message: "The answer from the agent bridge cannot be read"))
    }

    func socketDidClose(error: (any Error)?) {
        close(error: error ?? ACPRemoteError(code: nil, message: "the connection to the agent bridge closed"))
    }

    private func handleInboundRequest(method: String, id: Any, params: [String: Any]) {
        let boxedID = ACPRemoteBox(id)
        let boxedParams = ACPRemoteBox(params)
        Task { [weak self] in
            guard let self else {
                return
            }
            if let result = await self.onRequest(method, boxedParams.value) {
                self.send(["jsonrpc": "2.0", "id": boxedID.value, "result": result])
            } else {
                self.send(["jsonrpc": "2.0", "id": boxedID.value,
                           "error": ["code": -32601, "message": "method not found"]])
            }
        }
    }

    // MARK: - Outbound

    /// `onSent` is called when the message has been handed to the socket. It is not called on a closed connection.
    func request(_ method: String, _ params: [String: Any],
                 onSent: () -> Void = {}) async throws -> [String: Any] {
        let requestID: Int = try lock.withLock {
            if closed {
                throw ACPRemoteError(code: nil, message: "not connected to the agent bridge")
            }
            let next = nextRequestID
            nextRequestID += 1
            return next
        }
        // The continuation deliberately ignores task cancellation: closing the socket is what
        // resolves it. A cancellation-aware wait here would let a caller walk away
        // while the bridge still owes an answer, and the pending map would leak.
        return try await withCheckedThrowingContinuation { continuation in
            let refused: Bool = lock.withLock {
                if closed {
                    return true
                }
                pending[requestID] = continuation
                return false
            }
            if refused {
                continuation.resume(throwing: ACPRemoteError(code: nil, message: "not connected to the agent bridge"))
                return
            }
            // Not sent, so no answer will come: fail it here, unless a close already did.
            if let failure = send(["jsonrpc": "2.0", "id": requestID, "method": method, "params": params]),
               let waiting = lock.withLock({ pending.removeValue(forKey: requestID) }) {
                waiting.resume(throwing: failure)
            }
            onSent()
        }
    }

    func notify(_ method: String, _ params: [String: Any]) {
        send(["jsonrpc": "2.0", "method": method, "params": params])
    }

    /// Returns why the message cannot be sent, or nil. On a closed connection it is dropped, and that is nil too.
    @discardableResult
    private func send(_ object: [String: Any]) -> ACPRemoteError? {
        guard let data = ChatHostValue.json(object),
              let text = String(data: data, encoding: .utf8) else {
            logger.log("acp-remote: refusing to send an unserializable message", .error)
            return ACPRemoteError(code: nil, message: "The message cannot be written as JSON", isNotSent: true)
        }
        // The bridge would close the connection over it, and the socket's error does not say why.
        guard data.count <= ACPBridgeProtocol.maximumMessageSize else {
            logger.log("acp-remote: refusing to send a message of \(data.count) bytes", .error)
            return ACPRemoteError(code: nil, message:
                "The message is too long to send. The limit is \(ACPBridgeProtocol.maximumMessageText).", isNotSent: true)
        }
        let socket: (any ACPRemoteSocket)? = lock.withLock { closed ? nil : self.socket }
        socket?.sendText(text)
        return nil
    }

    /// Closes once and fails every pending request. Idempotent: the socket's own close
    /// callback and an explicit close race constantly, and only one of them may notify.
    func close(error: (any Error)? = nil) {
        let teardown: (ran: Bool, socket: (any ACPRemoteSocket)?, ping: Task<Void, Never>?,
                       waiters: [CheckedContinuation<[String: Any], any Error>]) = lock.withLock {
            if closed {
                return (false, nil, nil, [])
            }
            closed = true
            let existing = socket
            socket = nil
            let ping = keepalive
            keepalive = nil
            let all = Array(pending.values)
            pending.removeAll()
            return (true, existing, ping, all)
        }
        guard teardown.ran else {
            return
        }
        teardown.ping?.cancel()
        let failure = error ?? ACPRemoteError(code: nil, message: "the connection to the agent bridge closed")
        for waiter in teardown.waiters {
            waiter.resume(throwing: failure)
        }
        teardown.socket?.close()
        onClose(error)
    }

    var isClosed: Bool {
        lock.withLock { closed }
    }
}

/// Carries parsed JSON across a concurrency boundary. Same reasoning as the bridge's
/// BridgeJSON: these values come straight out of the JSON parser, are never mutated after
/// boxing, and have exactly one consumer.
struct ACPRemoteBox<T>: @unchecked Sendable {
    let value: T

    init(_ value: T) {
        self.value = value
    }
}
