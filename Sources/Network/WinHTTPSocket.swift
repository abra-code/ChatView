// Sources/Network/WinHTTPSocket.swift
//
// A WebSocket with WinHTTP, for text messages. It is used once: connected, and closed by either side.
//
// The upgrade is a request of its own with a handle of its own, and the WebSocket gets another handle. WinHTTP holds this
// object once for each of them, until the last call for that handle.

#if os(Windows)

import CChatViewWinHTTP
import FoundationEssentials
import Synchronization
import WinSDK

package final class WinHTTPSocket: WinHTTPWork, @unchecked Sendable {

    /// Called on the session's queue, except that `closed` can come from the thread that calls `close`. It comes once,
    /// with a sentence for people unless the connection closed in the usual way. No other call starts after it, but one
    /// that is under way on the queue can still be running then.
    package typealias Handlers = SocketHandlers

    package struct Options: Sendable {
        /// The longest message taken from the server, in bytes. A longer one closes the connection.
        package var maximumMessageSize: Int
        /// Seconds between two signs of life. WinHTTP takes no less than 15. It sends them as pongs, which nobody answers. So
        /// they keep a proxy from closing a quiet connection, and show a dead network, but not a server that hangs.
        package var pingInterval: UInt32 = 30

        package init(maximumMessageSize: Int) {
            self.maximumMessageSize = maximumMessageSize
        }
    }

    private enum Event: Sendable {
        case sent
        case headers
        case written
        case received(Int, WINHTTP_WEB_SOCKET_BUFFER_TYPE)
        case shutDown
        case failed(DWORD)
        case closed
    }

    private let session: WinHTTPSession
    private let url: URL
    private let headers: [String: String]
    private let options: Options
    /// Nil once the socket is closed.
    private let handlers: Mutex<Handlers?>

    // Below: only on the session's queue.
    private var connection: HINTERNET?
    private var upgrade: HINTERNET?
    private var socket: HINTERNET?
    /// How many handles WinHTTP still holds this object for.
    private var holds = 0
    private var isReleased = false
    private let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: 64 * 1024, alignment: 1)
    private var message = Data()
    /// The messages to send. WinHTTP takes one at a time, and `writing` is the one it has.
    private var waiting: [String] = []
    private var writing: UnsafeMutableRawBufferPointer?
    /// Set once the socket has to close, after the messages that wait.
    private var closeCode: USHORT?
    private var hasSentClose = false
    private var hasReceivedClose = false

    /// How long the server has to answer a close, in seconds.
    private static let closeTime = 5.0

    package init(session: WinHTTPSession, url: URL, headers: [String: String], options: Options, handlers: Handlers) {
        self.session = session
        self.url = url
        self.headers = headers
        self.options = options
        self.handlers = Mutex(handlers)
        WinHTTPLive.add(1)
    }

    deinit {
        buffer.deallocate()
        writing?.deallocate()
        WinHTTPLive.add(-1)
    }

    /// Called once.
    package func connect() {
        session.run { [self] in begin() }
    }

    /// Before the connection is open, the text waits for it. After the end it is dropped.
    package func send(_ text: String) {
        session.run { [self] in
            if !isClosed {
                waiting.append(text)
                writeNext()
            }
        }
    }

    /// Closes the connection, from any thread. `closed` is called before this returns, unless it was before.
    package func close() {
        if report(nil) {
            session.run { [self] in shutDown(WINHTTP_WEB_SOCKET_ENDPOINT_TERMINATED_CLOSE_STATUS) }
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

    // MARK: On the queue

    /// Without waiting for the server's side of the close.
    func abort() {
        report(nil)
        release()
    }

    private func begin() {
        guard !isClosed else {
            return
        }
        guard !session.isEnded else {
            report(nil)
            return
        }
        if let text = HTTPText.refusal(url: url, headers: headers, schemes: ["ws", "wss"]) {
            report(text)
            return
        }
        if let text = WinHTTPSession.refusal(headers: headers) {
            report(text)
            return
        }
        session.add(self)
        guard session.open("GET", url, headers: headers, connection: &connection, request: &upgrade), let upgrade,
              WinHttpSetOption(upgrade, DWORD(WINHTTP_OPTION_UPGRADE_TO_WEB_SOCKET), nil, 0),
              hold(upgrade),
              WinHttpSendRequest(upgrade, nil, 0, nil, 0, 0, context) else {
            return fail()
        }
    }

    private var context: DWORD_PTR {
        DWORD_PTR(UInt(bitPattern: Unmanaged.passUnretained(self).toOpaque()))
    }

    /// Lets WinHTTP report about a handle, and hold this object until the handle is gone.
    private func hold(_ handle: HINTERNET) -> Bool {
        guard session.report(about: handle, to: context, Self.report) else {
            return false
        }
        _ = Unmanaged.passRetained(self)   // until HANDLE_CLOSING
        holds += 1
        return true
    }

    private static let report: WINHTTP_STATUS_CALLBACK = { _, context, status, information, _ in
        guard let pointer = UnsafeRawPointer(bitPattern: UInt(context)) else {
            return
        }
        let held = Unmanaged<WinHTTPSocket>.fromOpaque(pointer)
        let event: Event
        switch Int32(bitPattern: status) {
        case WINHTTP_CALLBACK_STATUS_SENDREQUEST_COMPLETE: event = .sent
        case WINHTTP_CALLBACK_STATUS_HEADERS_AVAILABLE:    event = .headers
        case WINHTTP_CALLBACK_STATUS_WRITE_COMPLETE:       event = .written
        case WINHTTP_CALLBACK_STATUS_READ_COMPLETE:
            guard let result = information?.load(as: WINHTTP_WEB_SOCKET_STATUS.self) else {
                return
            }
            event = .received(Int(result.dwBytesTransferred), result.eBufferType)
        case WINHTTP_CALLBACK_STATUS_SHUTDOWN_COMPLETE:    event = .shutDown
        case WINHTTP_CALLBACK_STATUS_REQUEST_ERROR:
            event = .failed(information?.load(as: WINHTTP_ASYNC_RESULT.self).dwError ?? 0)
        case WINHTTP_CALLBACK_STATUS_HANDLE_CLOSING:
            let socket = held.takeRetainedValue()
            return socket.session.run { socket.handle(.closed) }
        default:
            return
        }
        let socket = held.takeUnretainedValue()
        socket.session.run { socket.handle(event) }
    }

    private func handle(_ event: Event) {
        if case .closed = event {
            holds -= 1
            return leaveSession()
        }
        // What was under way when the handles were closed.
        guard !isReleased else {
            return
        }
        switch event {
        case .sent:
            if !WinHttpReceiveResponse(upgrade, nil) {
                fail()
            }
        case .headers:
            finishUpgrade()
        case .written:
            writing?.deallocate()
            writing = nil
            writeNext()
        case .received(let count, let kind):
            receive(count, kind)
        case .shutDown:
            // When the server closed first, this was the answer to it. Otherwise the server's close comes as a message.
            if hasReceivedClose {
                release()
            }
        case .closed:
            break
        case .failed(let code):
            fail(code)
        }
    }

    private func finishUpgrade() {
        guard let upgrade, let status = WinHTTPSession.status(of: upgrade) else {
            return fail()
        }
        guard status == 101 else {
            // Its body is not read: closing the handle closes the connection.
            report(HTTPText.redirect(status: status, location: WinHTTPSession.location(of: upgrade), from: url)
                   ?? "the server answered with HTTP \(status) and not with a WebSocket")
            return release()
        }
        guard let made = WinHttpWebSocketCompleteUpgrade(upgrade, context) else {
            return fail()
        }
        socket = made
        // The new handle has the request's callback already, with `context` (measured on Windows 11), so HANDLE_CLOSING
        // comes for it even when the registration below fails. The hold has to be there before that.
        _ = Unmanaged.passRetained(self)   // until HANDLE_CLOSING
        holds += 1
        guard session.report(about: made, to: context, Self.report) else {
            return fail()
        }
        WinHttpCloseHandle(upgrade)
        self.upgrade = nil
        WinHTTPSession.set(made, WINHTTP_OPTION_WEB_SOCKET_KEEPALIVE_INTERVAL, DWORD(options.pingInterval) * 1000)
        guard let handlers = handlers.withLock({ $0 }) else {
            // Closed a moment ago. The server's answer to the close still has to be read.
            shutDown(WINHTTP_WEB_SOCKET_ENDPOINT_TERMINATED_CLOSE_STATUS)
            return listen()
        }
        handlers.opened()
        listen()
        writeNext()
    }

    private func listen() {
        guard !isReleased, let socket else {
            return
        }
        let code = WinHttpWebSocketReceive(socket, buffer.baseAddress, DWORD(buffer.count), nil, nil)
        if code != 0 {
            fail(code)
        }
    }

    private func receive(_ count: Int, _ kind: WINHTTP_WEB_SOCKET_BUFFER_TYPE) {
        if kind == WINHTTP_WEB_SOCKET_CLOSE_BUFFER_TYPE {
            return serverClosed()
        }
        // While it closes, only the server's close is of interest.
        if !isClosed {
            guard message.count + count <= options.maximumMessageSize else {
                message = Data()
                report("the server sent a message longer than \(options.maximumMessageSize / (1024 * 1024)) MB")
                shutDown(WINHTTP_WEB_SOCKET_MESSAGE_TOO_BIG_CLOSE_STATUS)
                return listen()
            }
            message.append(contentsOf: buffer[..<count])
            if kind == WINHTTP_WEB_SOCKET_UTF8_MESSAGE_BUFFER_TYPE || kind == WINHTTP_WEB_SOCKET_BINARY_MESSAGE_BUFFER_TYPE {
                let whole = message
                message = Data()
                // A binary message is taken as text when it is UTF-8, as on Apple platforms, and dropped when it is not.
                if let text = whole.withUnsafeBytes({ String(validating: $0, as: UTF8.self) }) {
                    handlers.withLock({ $0 })?.text(text)
                }
            }
        }
        listen()
    }

    private func serverClosed() {
        hasReceivedClose = true
        var code: USHORT = 0
        var size: DWORD = 0
        WinHttpWebSocketQueryCloseStatus(socket, &code, nil, 0, &size)
        let isUsual = code == 0 || code == 1000 || code == 1001 || code == 1005
        report(isUsual ? nil : "the server closed the connection with code \(code)")
        guard !hasSentClose else {
            return release()
        }
        // The answer to its close goes out before the handle is closed.
        waiting = []
        shutDown(WINHTTP_WEB_SOCKET_SUCCESS_CLOSE_STATUS)
    }

    private func writeNext() {
        guard writing == nil, let socket, !isReleased, !hasSentClose else {
            return
        }
        guard !waiting.isEmpty else {
            if let closeCode {
                sendClose(closeCode, on: socket)
            }
            return
        }
        var text = waiting.removeFirst()
        let copy = text.withUTF8 { bytes in
            let copy = UnsafeMutableRawBufferPointer.allocate(byteCount: max(1, bytes.count), alignment: 1)
            copy.copyMemory(from: UnsafeRawBufferPointer(bytes))
            return (memory: copy, count: bytes.count)
        }
        writing = copy.memory
        let code = WinHttpWebSocketSend(socket, WINHTTP_WEB_SOCKET_UTF8_MESSAGE_BUFFER_TYPE, copy.memory.baseAddress, DWORD(copy.count))
        if code != 0 {
            fail(code)
        }
    }

    /// Asks for the close, after the messages sent so far, and gives the server some seconds.
    private func shutDown(_ code: WINHTTP_WEB_SOCKET_CLOSE_STATUS) {
        guard closeCode == nil, !isReleased else {
            return
        }
        guard socket != nil else {
            return release()
        }
        closeCode = USHORT(code.rawValue)
        session.run(after: Self.closeTime) { [weak self] in self?.release() }
        writeNext()
    }

    private func sendClose(_ code: USHORT, on socket: HINTERNET) {
        hasSentClose = true
        let result = WinHttpWebSocketShutdown(socket, code, nil, 0)
        // ERROR_IO_PENDING says that the close goes out later. Every other error means that the connection is gone.
        if result != 0, result != DWORD(ERROR_IO_PENDING) {
            release()
        }
    }

    private func fail(_ code: DWORD = GetLastError()) {
        let isLost = socket != nil && code == DWORD(ERROR_WINHTTP_CONNECTION_ERROR)
        report(isLost ? "the connection to the server was lost" : WinHTTPSession.text(ofError: code))
        release()
    }

    private func release() {
        guard !isReleased else {
            return
        }
        isReleased = true
        for handle in [socket, upgrade, connection] {
            if let handle {
                WinHttpCloseHandle(handle)
            }
        }
        (socket, upgrade, connection) = (nil, nil, nil)
        waiting = []
        leaveSession()
    }

    private func leaveSession() {
        if isReleased, holds == 0 {
            session.remove(self)
        }
    }
}

#endif
