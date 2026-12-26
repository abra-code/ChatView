// Sources/Network/WinHTTPRequest.swift
//
// One HTTP request with WinHTTP. Its answer arrives in pieces, as the server sends them.
//
// Who keeps what alive: WinHTTP holds the request from its callback's start until HANDLE_CLOSING, the last call to it. The
// buffers belong to the request, so WinHTTP never writes to freed memory, however late it is.

#if os(Windows)

import CChatViewWinHTTP
import FoundationEssentials
import Synchronization
import WinSDK

package final class WinHTTPRequest: HTTPExchange, WinHTTPWork, @unchecked Sendable {

    /// What WinHTTP reports.
    private enum Event: Sendable {
        case sent
        case headers
        case available(Int)
        case read(Int)
        case failed(DWORD)
        case closed
    }

    private let session: WinHTTPSession
    private let method: String
    private let url: URL
    private let headers: [String: String]
    private let body: Data?
    private let isCanceled = Mutex(false)

    // Below: only on the session's queue.
    private var reply: Reply?
    private var end: HTTPEnd?
    private var connection: HINTERNET?
    private var handle: HINTERNET?
    /// WinHTTP will say when it has let go.
    private var isHeld = false
    private var buffer: UnsafeMutableRawBufferPointer?
    private var bodyBuffer: UnsafeMutableRawBufferPointer?
    /// What the server has declared and not sent so far. None for an answer in chunks.
    private var missing: UInt64?

    private static let pieceSize = 64 * 1024

    package init(session: WinHTTPSession, method: String, url: URL, headers: [String: String], body: Data?) {
        self.session = session
        self.method = method
        self.url = url
        self.headers = headers
        self.body = body
        WinHTTPLive.add(1)
    }

    deinit {
        buffer?.deallocate()
        bodyBuffer?.deallocate()
        WinHTTPLive.add(-1)
    }

    package func start(_ reply: @escaping Reply) {
        ask(reply) { $0.begin() }
    }

    package func read(_ reply: @escaping Reply) {
        ask(reply) { $0.readPiece() }
    }

    private func ask(_ reply: @escaping Reply, _ work: @escaping @Sendable (WinHTTPRequest) -> Void) {
        session.run { [self] in
            if let end {
                return reply(.end(end))
            }
            self.reply = reply
            work(self)
        }
    }

    package func cancel() {
        let isFirst = isCanceled.withLock { canceled in
            defer { canceled = true }
            return !canceled
        }
        if isFirst {
            session.run { [self] in abort() }
        }
    }

    // MARK: On the queue

    func abort() {
        finish(.canceled)
    }

    private func begin() {
        guard !session.isEnded, !isCanceled.withLock({ $0 }) else {
            return finish(.canceled)
        }
        if let text = HTTPText.refusal(url: url, headers: headers, schemes: ["http", "https"]) {
            return finish(.failed(text))
        }
        if let text = WinHTTPSession.refusal(headers: headers) {
            return finish(.failed(text))
        }
        session.add(self)
        guard session.open(method, url, headers: headers, connection: &connection, request: &handle), let handle,
              session.report(about: handle, to: context, Self.report) else {
            return fail()
        }
        _ = Unmanaged.passRetained(self)   // until HANDLE_CLOSING
        isHeld = true
        if let body, !body.isEmpty {
            let copy = UnsafeMutableRawBufferPointer.allocate(byteCount: body.count, alignment: 1)
            body.withUnsafeBytes { copy.copyMemory(from: $0) }
            bodyBuffer = copy
        }
        let size = DWORD(bodyBuffer?.count ?? 0)
        if !WinHttpSendRequest(handle, nil, 0, bodyBuffer?.baseAddress, size, size, context) {
            fail()
        }
    }

    private var context: DWORD_PTR {
        DWORD_PTR(UInt(bitPattern: Unmanaged.passUnretained(self).toOpaque()))
    }

    /// On a thread of WinHTTP's, or within one of the calls to it.
    private static let report: WINHTTP_STATUS_CALLBACK = { _, context, status, information, length in
        guard let pointer = UnsafeRawPointer(bitPattern: UInt(context)) else {
            return
        }
        let request = Unmanaged<WinHTTPRequest>.fromOpaque(pointer)
        let event: Event
        switch Int32(bitPattern: status) {
        case WINHTTP_CALLBACK_STATUS_SENDREQUEST_COMPLETE: event = .sent
        case WINHTTP_CALLBACK_STATUS_HEADERS_AVAILABLE:    event = .headers
        case WINHTTP_CALLBACK_STATUS_DATA_AVAILABLE:
            event = .available(Int(information?.load(as: DWORD.self) ?? 0))
        case WINHTTP_CALLBACK_STATUS_READ_COMPLETE:        event = .read(Int(length))
        case WINHTTP_CALLBACK_STATUS_REQUEST_ERROR:
            event = .failed(information?.load(as: WINHTTP_ASYNC_RESULT.self).dwError ?? 0)
        case WINHTTP_CALLBACK_STATUS_HANDLE_CLOSING:
            let request = request.takeRetainedValue()
            return request.session.run { request.handle(.closed) }
        default:
            return
        }
        let held = request.takeUnretainedValue()
        held.session.run { held.handle(event) }
    }

    private func handle(_ event: Event) {
        if case .closed = event {
            return session.remove(self)
        }
        // What was under way when the request ended.
        guard end == nil else {
            return
        }
        switch event {
        case .sent:
            if !WinHttpReceiveResponse(handle, nil) {
                fail()
            }
        case .headers:
            guard let handle, let status = WinHTTPSession.status(of: handle) else {
                return fail()
            }
            if let redirect = HTTPText.redirect(status: status, location: WinHTTPSession.location(of: handle), from: url) {
                // Its body is not read: closing the handle closes the connection.
                return finish(.failed(redirect))
            }
            missing = length()
            answer(.status(status))
        case .available(let count):
            guard count > 0 else {
                return finishAtEnd()
            }
            let buffer = buffer ?? .allocate(byteCount: Self.pieceSize, alignment: 1)
            self.buffer = buffer
            if !WinHttpReadData(handle, buffer.baseAddress, DWORD(min(count, buffer.count)), nil) {
                fail()
            }
        case .read(let count):
            guard count > 0, let buffer else {
                return finishAtEnd()
            }
            missing = missing.map { $0 - min($0, UInt64(count)) }
            answer(.piece(Data(buffer[..<count])))
        case .failed(let code):
            fail(code)
        case .closed:
            break
        }
    }

    private func readPiece() {
        // Reading alone would wait for a full piece.
        if !WinHttpQueryDataAvailable(handle, nil) {
            fail()
        }
    }

    /// WinHTTP says nothing when the connection ends before the declared length.
    private func finishAtEnd() {
        if missing ?? 0 > 0 {
            fail(DWORD(ERROR_WINHTTP_CONNECTION_ERROR))
        } else {
            finish(.complete)
        }
    }

    private func length() -> UInt64? {
        var length: UInt64 = 0
        var size = DWORD(MemoryLayout<UInt64>.size)
        let query = DWORD(WINHTTP_QUERY_CONTENT_LENGTH) | DWORD(WINHTTP_QUERY_FLAG_NUMBER64)
        return WinHttpQueryHeaders(handle, query, nil, &length, &size, nil) ? length : nil
    }

    private func fail(_ code: DWORD = GetLastError()) {
        finish(.failed(WinHTTPSession.text(ofError: code)))
    }

    private func answer(_ answer: HTTPAnswer) {
        let waiting = reply
        reply = nil
        waiting?(answer)
    }

    private func finish(_ end: HTTPEnd) {
        guard self.end == nil else {
            return
        }
        self.end = end
        // Before the end of the answer, this closes the connection.
        if let handle {
            WinHttpCloseHandle(handle)
        }
        if let connection {
            WinHttpCloseHandle(connection)
        }
        (handle, connection) = (nil, nil)
        answer(.end(end))
        if !isHeld {
            session.remove(self)
        }
    }
}

#endif
