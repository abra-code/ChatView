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
        // WinHTTP refuses most of these with an error number only, and sends the others as Latin-1.
        if let name = headers.first(where: { !$0.value.utf8.allSatisfy { $0 < 0x80 } })?.key {
            return finish(.failed("the \(name) header has a character that cannot be sent"))
        }
        guard open() else {
            return fail()
        }
        let fields = headers.map { "\($0.key): \($0.value)\r\n" }.joined().utf16.map { $0 }
        if !fields.isEmpty {
            guard WinHttpAddRequestHeaders(handle, fields, DWORD(fields.count), DWORD(WINHTTP_ADDREQ_FLAG_ADD) | DWORD(WINHTTP_ADDREQ_FLAG_REPLACE)) else {
                return fail()
            }
        }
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

    /// Makes the two handles, with the reason in GetLastError when that fails.
    private func open() -> Bool {
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: true), let name = url.host else {
            SetLastError(DWORD(ERROR_WINHTTP_INVALID_URL))
            return false
        }
        // An IPv6 address has its brackets here, as in a URL.
        let bare = name.hasPrefix("[") && name.hasSuffix("]") ? String(name.dropFirst().dropLast()) : name
        guard let root = session.open(forHost: bare) else {
            return false
        }
        let host = bare.contains(":") ? "[\(bare)]" : bare
        let isSecure = url.scheme?.lowercased() == "https"
        // As the URL has them. Its user and password are not sent, as on Linux.
        let path = parts.percentEncodedPath.isEmpty ? "/" : parts.percentEncodedPath
        let object = path + (parts.percentEncodedQuery.map { "?" + $0 } ?? "")
        guard let port = INTERNET_PORT(exactly: parts.port ?? (isSecure ? 443 : 80)) else {
            SetLastError(DWORD(ERROR_WINHTTP_INVALID_URL))
            return false
        }
        connection = host.withCString(encodedAs: UTF16.self) { WinHttpConnect(root, $0, port, 0) }
        guard let connection else {
            return false
        }
        session.add(self)
        handle = method.withCString(encodedAs: UTF16.self) { method in
            object.withCString(encodedAs: UTF16.self) { object in
                WinHttpOpenRequest(connection, method, object, nil, nil, nil, isSecure ? DWORD(WINHTTP_FLAG_SECURE) : 0)
            }
        }
        guard let handle else {
            return false
        }
        // No cookies, and no answer to a server or a proxy that asks for a sign-in, above all not with the Windows account.
        // WinHTTP's own redirects could hand the API key to another server.
        let off = DWORD(WINHTTP_DISABLE_COOKIES) | DWORD(WINHTTP_DISABLE_REDIRECTS) | DWORD(WINHTTP_DISABLE_AUTHENTICATION)
        guard WinHTTPSession.set(handle, WINHTTP_OPTION_DISABLE_FEATURE, off),
              WinHTTPSession.set(handle, WINHTTP_OPTION_AUTOLOGON_POLICY, DWORD(WINHTTP_AUTOLOGON_SECURITY_LEVEL_HIGH)) else {
            return false
        }
        let events = [WINHTTP_CALLBACK_STATUS_SENDREQUEST_COMPLETE, WINHTTP_CALLBACK_STATUS_HEADERS_AVAILABLE,
                      WINHTTP_CALLBACK_STATUS_DATA_AVAILABLE, WINHTTP_CALLBACK_STATUS_READ_COMPLETE,
                      WINHTTP_CALLBACK_STATUS_REQUEST_ERROR, WINHTTP_CALLBACK_STATUS_HANDLE_CLOSING].reduce(0, |)
        guard WinHTTPSession.set(handle, WINHTTP_OPTION_CONTEXT_VALUE, context) else {
            return false
        }
        // WINHTTP_INVALID_STATUS_CALLBACK is -1, and nil is the callback from before.
        let before = WinHttpSetStatusCallback(handle, Self.report, DWORD(events), 0)
        if let before, unsafeBitCast(before, to: Int.self) == -1 {
            return false
        }
        _ = Unmanaged.passRetained(self)   // until HANDLE_CLOSING
        isHeld = true
        return true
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
            guard let status = status() else {
                return fail()
            }
            if let redirect = HTTPText.redirect(status: status, location: location(), from: url) {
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

    private func status() -> Int? {
        var status: DWORD = 0
        var size = DWORD(MemoryLayout<DWORD>.size)
        let query = DWORD(WINHTTP_QUERY_STATUS_CODE) | DWORD(WINHTTP_QUERY_FLAG_NUMBER)
        return WinHttpQueryHeaders(handle, query, nil, &status, &size, nil) ? Int(status) : nil
    }

    private func length() -> UInt64? {
        var length: UInt64 = 0
        var size = DWORD(MemoryLayout<UInt64>.size)
        let query = DWORD(WINHTTP_QUERY_CONTENT_LENGTH) | DWORD(WINHTTP_QUERY_FLAG_NUMBER64)
        return WinHttpQueryHeaders(handle, query, nil, &length, &size, nil) ? length : nil
    }

    /// Where the server redirects to.
    private func location() -> String? {
        var size: DWORD = 0
        // The first call fails and gives the size in bytes.
        WinHttpQueryHeaders(handle, DWORD(WINHTTP_QUERY_LOCATION), nil, nil, &size, nil)
        guard size > 0, size < 64 * 1024 else {
            return nil
        }
        var text = [UInt16](repeating: 0, count: Int(size) / 2 + 1)
        guard WinHttpQueryHeaders(handle, DWORD(WINHTTP_QUERY_LOCATION), nil, &text, &size, nil) else {
            return nil
        }
        return String(decoding: text.prefix(Int(size) / 2), as: UTF16.self)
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
