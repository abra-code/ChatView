// Sources/Network/WinHTTPSession.swift
//
// WinHTTP in its asynchronous mode. The synchronous one has no way to stop a read that waits, and a language model can
// take a minute to its first word. Every call to WinHTTP, and what follows from its callbacks, happens on one queue. None
// of the calls waits for the network.

#if os(Windows)

import CChatViewWinHTTP
import Dispatch
import FoundationEssentials
import Synchronization
import WinSDK

/// What has handles below a session's.
protocol WinHTTPWork: AnyObject {
    /// Ends it. Called on the queue, when the session ends.
    func abort()
}

package final class WinHTTPSession: @unchecked Sendable {

    private let queue = DispatchQueue(label: "ChatView.network")
    private let timeout: Int32

    // Below: only on the queue.
    private var handle: HINTERNET?
    private var directHandle: HINTERNET?
    private var active: [ObjectIdentifier: any WinHTTPWork] = [:]
    private(set) var isEnded = false

    /// `timeout`: how long the server may stay silent, in seconds.
    package init(timeout: UInt32) {
        self.timeout = Int32(clamping: Int(timeout) * 1000)
    }

    /// Runs `work` on the queue, in the order of the calls.
    func run(_ work: @escaping @Sendable () -> Void) {
        queue.async(execute: work)
    }

    func run(after seconds: Double, _ work: @escaping @Sendable () -> Void) {
        queue.asyncAfter(deadline: .now() + seconds, execute: work)
    }

    /// Cancels what still runs, and closes the session. Returns at once.
    package func end() {
        run { [self] in
            isEnded = true
            for work in active.values {
                work.abort()
            }
            closeWhenDone()
        }
    }

    // MARK: On the queue

    func add(_ work: any WinHTTPWork) {
        active[ObjectIdentifier(work)] = work
    }

    /// Once WinHTTP has let go of its handles.
    func remove(_ work: any WinHTTPWork) {
        active[ObjectIdentifier(work)] = nil
        closeWhenDone()
    }

    private func closeWhenDone() {
        guard isEnded, active.isEmpty else {
            return
        }
        for handle in [handle, directHandle] {
            if let handle {
                WinHttpCloseHandle(handle)
                WinHTTPLive.add(-1)
            }
        }
        (handle, directHandle) = (nil, nil)
    }

    /// The handle for a host, made on first use. One on this machine is reached without the system's proxy, which could not
    /// reach it. None when WinHTTP cannot start, with the reason in GetLastError.
    private func open(forHost host: String) -> HINTERNET? {
        if Self.isThisMachine(host) {
            directHandle = directHandle ?? make(WINHTTP_ACCESS_TYPE_NO_PROXY)
            return directHandle
        }
        handle = handle ?? make(WINHTTP_ACCESS_TYPE_AUTOMATIC_PROXY)
        return handle
    }

    private func make(_ proxy: Int32) -> HINTERNET? {
        // Some servers refuse a request without a name of the program.
        let made = "ChatView".withCString(encodedAs: UTF16.self) {
            WinHttpOpen($0, DWORD(proxy), nil, nil, DWORD(WINHTTP_FLAG_ASYNC))
        }
        guard let made else {
            return nil
        }
        WinHTTPLive.add(1)
        // To look up the name, to connect, to send, and for each part of the answer. The first part has a time of its own.
        WinHttpSetTimeouts(made, timeout, timeout, timeout, timeout)
        Self.set(made, WINHTTP_OPTION_RECEIVE_RESPONSE_TIMEOUT, DWORD(timeout))
        // "localhost" is an IPv6 address first, and many a model server listens on the IPv4 one only. Without this, the
        // second attempt waits for more than a second.
        Self.set(made, WINHTTP_OPTION_IPV6_FAST_FALLBACK, DWORD(1))
        return made
    }

    /// WinHTTP refuses most of these with an error number only, and sends the others as Latin-1.
    static func refusal(headers: [String: String]) -> String? {
        let name = headers.first { !$0.value.utf8.allSatisfy { $0 < 0x80 } }?.key
        return name.map { "the \($0) header has a character that cannot be sent" }
    }

    /// Makes a request and the connection it needs, with the reason in GetLastError when that fails. What was made until
    /// then is in the two handles.
    func open(_ method: String, _ url: URL, headers: [String: String], connection: inout HINTERNET?, request: inout HINTERNET?) -> Bool {
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: true), let name = url.host else {
            SetLastError(DWORD(ERROR_WINHTTP_INVALID_URL))
            return false
        }
        // An IPv6 address has its brackets here, as in a URL.
        let bare = name.hasPrefix("[") && name.hasSuffix("]") ? String(name.dropFirst().dropLast()) : name
        guard let root = open(forHost: bare) else {
            return false
        }
        let host = bare.contains(":") ? "[\(bare)]" : bare
        let isSecure = ["https", "wss"].contains(url.scheme?.lowercased())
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
        request = method.withCString(encodedAs: UTF16.self) { method in
            object.withCString(encodedAs: UTF16.self) { object in
                WinHttpOpenRequest(connection, method, object, nil, nil, nil, isSecure ? DWORD(WINHTTP_FLAG_SECURE) : 0)
            }
        }
        guard let request else {
            return false
        }
        // No cookies, and no answer to a server or a proxy that asks for a sign-in, above all not with the Windows account.
        // WinHTTP's own redirects could hand the API key to another server.
        let off = DWORD(WINHTTP_DISABLE_COOKIES) | DWORD(WINHTTP_DISABLE_REDIRECTS) | DWORD(WINHTTP_DISABLE_AUTHENTICATION)
        guard Self.set(request, WINHTTP_OPTION_DISABLE_FEATURE, off),
              Self.set(request, WINHTTP_OPTION_AUTOLOGON_POLICY, DWORD(WINHTTP_AUTOLOGON_SECURITY_LEVEL_HIGH)) else {
            return false
        }
        let fields = headers.map { "\($0.key): \($0.value)\r\n" }.joined().utf16.map { $0 }
        return fields.isEmpty
            || WinHttpAddRequestHeaders(request, fields, DWORD(fields.count), DWORD(WINHTTP_ADDREQ_FLAG_ADD) | DWORD(WINHTTP_ADDREQ_FLAG_REPLACE))
    }

    /// Has WinHTTP call `report` with `context` for what happens to a request or a WebSocket, HANDLE_CLOSING last. When it
    /// fails, there is no call.
    func report(about handle: HINTERNET, to context: DWORD_PTR, _ report: WINHTTP_STATUS_CALLBACK) -> Bool {
        let events = [WINHTTP_CALLBACK_STATUS_SENDREQUEST_COMPLETE, WINHTTP_CALLBACK_STATUS_HEADERS_AVAILABLE,
                      WINHTTP_CALLBACK_STATUS_DATA_AVAILABLE, WINHTTP_CALLBACK_STATUS_READ_COMPLETE,
                      WINHTTP_CALLBACK_STATUS_WRITE_COMPLETE, WINHTTP_CALLBACK_STATUS_SHUTDOWN_COMPLETE,
                      WINHTTP_CALLBACK_STATUS_REQUEST_ERROR, WINHTTP_CALLBACK_STATUS_HANDLE_CLOSING].reduce(0, |)
        guard Self.set(handle, WINHTTP_OPTION_CONTEXT_VALUE, context) else {
            return false
        }
        // WINHTTP_INVALID_STATUS_CALLBACK is -1, and nil is the callback from before.
        let before = WinHttpSetStatusCallback(handle, report, DWORD(events), 0)
        return before.map { unsafeBitCast($0, to: Int.self) != -1 } ?? true
    }

    static func status(of request: HINTERNET) -> Int? {
        var status: DWORD = 0
        var size = DWORD(MemoryLayout<DWORD>.size)
        let query = DWORD(WINHTTP_QUERY_STATUS_CODE) | DWORD(WINHTTP_QUERY_FLAG_NUMBER)
        return WinHttpQueryHeaders(request, query, nil, &status, &size, nil) ? Int(status) : nil
    }

    /// Where the server redirects to.
    static func location(of request: HINTERNET) -> String? {
        var size: DWORD = 0
        // The first call fails and gives the size in bytes.
        WinHttpQueryHeaders(request, DWORD(WINHTTP_QUERY_LOCATION), nil, nil, &size, nil)
        guard size > 0, size < 64 * 1024 else {
            return nil
        }
        var text = [UInt16](repeating: 0, count: Int(size) / 2 + 1)
        guard WinHttpQueryHeaders(request, DWORD(WINHTTP_QUERY_LOCATION), nil, &text, &size, nil) else {
            return nil
        }
        return String(decoding: text.prefix(Int(size) / 2), as: UTF16.self)
    }

    @discardableResult
    static func set<Value>(_ handle: HINTERNET, _ option: Int32, _ value: Value) -> Bool {
        var value = value
        return WinHttpSetOption(handle, DWORD(option), &value, DWORD(MemoryLayout<Value>.size))
    }

    static func isThisMachine(_ host: String) -> Bool {
        if HTTPText.isLocalName(host) {
            return true
        }
        var bytes = [UInt8](repeating: 0, count: 16)
        let isIPv4 = host.withCString(encodedAs: UTF16.self) { InetPtonW(AF_INET, $0, &bytes) } == 1
        if isIPv4 {
            return bytes[0] == 127
        }
        let isIPv6 = host.withCString(encodedAs: UTF16.self) { InetPtonW(AF_INET6, $0, &bytes) } == 1
        guard isIPv6, bytes[..<10].allSatisfy({ $0 == 0 }) else {
            return false
        }
        // ::1, or an IPv4 address written as IPv6, such as ::ffff:127.0.0.1.
        return bytes[10...] == [0, 0, 0, 0, 0, 1] || bytes[10...].prefix(3) == [0xFF, 0xFF, 127]
    }

    static func text(ofError code: DWORD) -> String {
        switch Int32(bitPattern: code) {
        case ERROR_WINHTTP_TIMEOUT:            HTTPText.timeout
        case ERROR_WINHTTP_NAME_NOT_RESOLVED:  "the server's name was not found"
        case ERROR_WINHTTP_CANNOT_CONNECT:     "the server cannot be reached, or refused the connection"
        case ERROR_WINHTTP_CONNECTION_ERROR:   "the connection ended before the answer was complete"
        case ERROR_WINHTTP_SECURE_FAILURE:     "there is no secure connection to the server: its certificate is not trusted, or it does not use TLS"
        case ERROR_WINHTTP_INVALID_SERVER_RESPONSE: "the server's answer cannot be read"
        case ERROR_WINHTTP_INVALID_URL, ERROR_WINHTTP_UNRECOGNIZED_SCHEME, ERROR_INVALID_NAME: HTTPText.unusableAddress
        default: "the request failed (Windows error \(code))"
        }
    }
}

/// Counts what has to be released: the session handles, and the requests and sockets, which WinHTTP holds too. For the tests, in debug builds only.
package enum WinHTTPLive {
    #if DEBUG
    private static let live = Mutex(0)

    package static var count: Int {
        live.withLock { $0 }
    }
    #endif

    static func add(_ change: Int) {
        #if DEBUG
        live.withLock { $0 += change }
        #endif
    }
}

#endif
