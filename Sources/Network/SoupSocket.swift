// Sources/Network/SoupSocket.swift
//
// A WebSocket with libsoup, for text messages. It is used once: connected, and closed by either side.

#if os(Linux)

import CChatViewSoup
import FoundationEssentials
import Synchronization

package final class SoupSocket: SoupWork, @unchecked Sendable {

    /// Called on the libsoup thread, except that `closed` can come from the thread that calls `close`. It comes
    /// once, with a sentence for people unless the connection closed in the usual way. No other call starts after it,
    /// but one that is under way on the libsoup thread can still be running then.
    package struct Handlers: Sendable {
        package let opened: @Sendable () -> Void
        package let text: @Sendable (String) -> Void
        package let closed: @Sendable (String?) -> Void

        package init(opened: @escaping @Sendable () -> Void, text: @escaping @Sendable (String) -> Void,
                     closed: @escaping @Sendable (String?) -> Void) {
            self.opened = opened
            self.text = text
            self.closed = closed
        }
    }

    package struct Options: Sendable {
        /// The longest message taken from the server, in bytes. A longer one closes the connection.
        package var maximumMessageSize: Int
        /// Seconds between two pings.
        package var pingInterval: UInt32 = 30
        /// Seconds without an answer to a ping until the connection counts as dead. A ping waits behind the messages
        /// sent before it, so this has to be enough for a long one on a slow network.
        package var pongTimeout: UInt32 = 60

        package init(maximumMessageSize: Int) {
            self.maximumMessageSize = maximumMessageSize
        }
    }

    private let thread: SoupThread
    private let url: URL
    private let headers: [String: String]
    private let options: Options
    /// Nil once the socket is closed.
    private let handlers: Mutex<Handlers?>

    // Below: only on the thread.
    private var message: OpaquePointer?
    private var cancellable: UnsafeMutablePointer<GCancellable>?
    private var connection: OpaquePointer?
    /// The socket under the connection, to shut it down when the other side no longer answers.
    private var system: UnsafeMutablePointer<GSocket>?
    private var signals: [(object: UnsafeMutableRawPointer, id: gulong)] = []
    private var waiting: [String] = []
    /// Why the server's answer to the upgrade cannot be used.
    private var refusal: String?

    package init(thread: SoupThread, url: URL, headers: [String: String], options: Options, handlers: Handlers) {
        self.thread = thread
        self.url = url
        self.headers = headers
        self.options = options
        self.handlers = Mutex(handlers)
        SoupLive.add(1)
    }

    deinit {
        SoupLive.add(-1)
    }

    /// Called once.
    package func connect() {
        switch thread.run({ [self] in begin() }) {
        case nil:       break
        case .ended:    report(nil)
        case .noThread: report("the system could not start a thread for the connection")
        }
    }

    /// Before the connection is open, the text waits for it. After the end it is dropped.
    package func send(_ text: String) {
        _ = thread.run { [self] in write(text) }
    }

    /// Closes the connection, from any thread. `closed` is called before this returns, unless it was before.
    package func close() {
        if report(nil) {
            _ = thread.run { [self] in shutDown() }
        }
    }

    /// True for the call that ends the socket.
    @discardableResult
    private func report(_ reason: String?) -> Bool {
        let last = handlers.withLock { handlers in
            defer { handlers = nil }
            return handlers
        }
        last?.closed(reason)
        return last != nil
    }

    private var isClosed: Bool {
        handlers.withLock { $0 == nil }
    }

    // MARK: On the thread

    /// Without waiting for the server's side of the close.
    func abort() {
        report(nil)
        shutDown()
        cutOff()
    }

    private func begin() {
        guard !isClosed else {
            return
        }
        let host: String
        switch SoupMessage.make(method: "GET", url: url, headers: headers, schemes: ["ws", "wss"]) {
        case .failure(let refusal):
            report(refusal.text)
            return
        case .success(let made):
            (message, host) = made
        }
        let cancellable = g_cancellable_new()!
        SoupLive.track(cancellable)
        self.cancellable = cancellable
        thread.add(self)
        connectSignal("network-event", of: UnsafeMutableRawPointer(message!), networkEvent) { [self] in
            guard let connection = $0?.assumingMemoryBound(to: GSocketConnection.self) else {
                return
            }
            let socket = g_object_ref(g_socket_connection_get_socket(connection))
            if let system {
                g_object_unref(system)
            }
            system = socket?.assumingMemoryBound(to: GSocket.self)
        }
        // Not for 101, which counts as information. libsoup would first read the whole body, which may have no end.
        connectSignal("got-headers", of: UnsafeMutableRawPointer(message!), plainSignal) { [self] _ in
            refusal = SoupMessage.redirectText(of: message!, from: url)
                ?? "the server answered with HTTP \(SoupMessage.status(of: message!)) and not with a WebSocket"
            cancelUpgrade()
        }
        let session = thread.session(forHost: host)
        let ready = SoupBox<OpaquePointer?> { [self] result in
            var error: UnsafeMutablePointer<GError>?
            let made = soup_session_websocket_connect_finish(session, result, &error)
            defer {
                if let error {
                    g_error_free(error)
                }
            }
            releaseUpgrade()
            guard let made else {
                report(refusal ?? SoupMessage.text(of: error))
                return release()
            }
            use(made)
        }
        soup_session_websocket_connect_async(session, message, nil, nil, G_PRIORITY_DEFAULT, cancellable, soupReady,
                                             ready.retainedPointer)
    }

    /// libsoup calls back at once with the connection, before it reads from it, so no message comes too early.
    private func use(_ connection: OpaquePointer) {
        let object = UnsafeMutableRawPointer(connection)
        SoupLive.track(object)
        self.connection = connection
        connectSignal("closed", of: object, plainSignal) { [self] _ in
            let code = soup_websocket_connection_get_close_code(connection)
            let isUsual = code == 0 || code == 1000 || code == 1001 || code == 1005
            report(isUsual ? nil : "the server closed the connection with code \(code)")
            // Not in the middle of the connection's own call.
            thread.runWhenIdle { [self] in release() }
        }
        connectSignal("error", of: object, errorSignal) { [self] in
            report(SoupMessage.text(of: $0?.assumingMemoryBound(to: GError.self)))
            // libsoup would now wait for the server, which may be gone.
            cutOff()
        }
        soup_websocket_connection_set_max_incoming_payload_size(connection, guint64(options.maximumMessageSize))
        soup_websocket_connection_set_keepalive_pong_timeout(connection, options.pongTimeout)
        soup_websocket_connection_set_keepalive_interval(connection, options.pingInterval)
        connectSignal("message", of: object, messageSignal) { [self] in
            guard let handlers = handlers.withLock({ $0 }) else {
                return
            }
            var size: gsize = 0
            let start = g_bytes_get_data(OpaquePointer($0), &size)
            // libsoup checks a text message, but not a binary one. A binary message is taken as text when it is
            // UTF-8, as on Apple platforms, and dropped when it is not.
            guard let text = String(validating: UnsafeRawBufferPointer(start: start, count: Int(size)), as: UTF8.self) else {
                return
            }
            handlers.text(text)
        }
        guard let handlers = handlers.withLock({ $0 }) else {
            return shutDown()
        }
        handlers.opened()
        let texts = waiting
        waiting = []
        for text in texts {
            write(text)
        }
    }

    private func write(_ text: String) {
        guard !isClosed else {
            return
        }
        guard let connection else {
            waiting.append(text)
            return
        }
        guard soup_websocket_connection_get_state(connection) == SOUP_WEBSOCKET_STATE_OPEN else {
            return
        }
        var text = text
        let bytes = text.withUTF8 { g_bytes_new($0.baseAddress, gsize($0.count)) }
        soup_websocket_connection_send_message(connection, SOUP_WEBSOCKET_DATA_TEXT, bytes)
        g_bytes_unref(bytes)
    }

    /// Asks for the close, after the messages sent so far. libsoup gives the server five seconds.
    private func shutDown() {
        waiting = []
        if let connection {
            if soup_websocket_connection_get_state(connection) == SOUP_WEBSOCKET_STATE_OPEN {
                soup_websocket_connection_close(connection, UInt16(SOUP_WEBSOCKET_CLOSE_GOING_AWAY.rawValue), nil)
            }
        } else {
            cancelUpgrade()
        }
    }

    /// The connection then finds its end and closes. What has been given to the system is still sent.
    private func cutOff() {
        thread.runWhenIdle { [self] in
            if let system, connection != nil {
                g_socket_shutdown(system, 1, 1, nil)
            }
        }
    }

    /// At a low priority for the reason given in SoupRequest.abort(). By reading, the upgrade does not pass through the
    /// code that the error is in.
    private func cancelUpgrade() {
        thread.runWhenIdle { [self] in
            if let cancellable {
                g_cancellable_cancel(cancellable)
            }
        }
    }

    private func releaseUpgrade() {
        disconnectSignals()
        if let message {
            g_object_unref(UnsafeMutableRawPointer(message))
        }
        if let cancellable {
            g_object_unref(cancellable)
        }
        (message, cancellable) = (nil, nil)
    }

    private func release() {
        disconnectSignals()
        if let connection {
            g_object_unref(UnsafeMutableRawPointer(connection))
        }
        if let system {
            g_object_unref(system)
        }
        (connection, system) = (nil, nil)
        waiting = []
        thread.remove(self)
    }

    // MARK: Signals

    /// `run` gets the signal's argument. `callback` is one of the functions below.
    private func connectSignal<Callback>(_ name: String, of object: UnsafeMutableRawPointer, _ callback: Callback,
                                         _ run: @escaping (UnsafeMutableRawPointer?) -> Void) {
        let id = g_signal_connect_data(object, name, unsafeBitCast(callback, to: GCallback.self),
                                       SoupBox(run).retainedPointer, { data, _ in
            Unmanaged<SoupBox<UnsafeMutableRawPointer?>>.fromOpaque(data!).release()
        }, GConnectFlags(rawValue: 0))
        signals.append((object, id))
    }

    private func disconnectSignals() {
        for (object, id) in signals {
            g_signal_handler_disconnect(object, id)
        }
        signals = []
    }
}

private func runBox(_ data: gpointer?, _ argument: UnsafeMutableRawPointer?) {
    Unmanaged<SoupBox<UnsafeMutableRawPointer?>>.fromOpaque(data!).takeUnretainedValue().run(argument)
}

private let plainSignal: @convention(c) (gpointer?, gpointer?) -> Void = { _, data in
    runBox(data, nil)
}

private let errorSignal: @convention(c) (gpointer?, gpointer?, gpointer?) -> Void = { _, error, data in
    runBox(data, error)
}

private let messageSignal: @convention(c) (gpointer?, gint, gpointer?, gpointer?) -> Void = { _, _, bytes, data in
    runBox(data, bytes)
}

/// Passes on the TCP connection once it is there.
private let networkEvent: @convention(c) (gpointer?, GSocketClientEvent, gpointer?, gpointer?) -> Void = { _, event, stream, data in
    if event == G_SOCKET_CLIENT_CONNECTED, let stream,
       g_type_check_instance_is_a(stream.assumingMemoryBound(to: GTypeInstance.self), g_socket_connection_get_type()) != 0 {
        runBox(data, stream)
    }
}

#endif
