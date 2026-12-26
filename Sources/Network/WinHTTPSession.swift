// Sources/Network/WinHTTPSession.swift
//
// WinHTTP in its asynchronous mode. The synchronous one has no way to stop a read that waits, and a language model can
// take a minute to its first word. Every call to WinHTTP, and what follows from its callbacks, happens on one queue. None
// of the calls waits for the network.

#if os(Windows)

import CChatViewWinHTTP
import Dispatch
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
    func open(forHost host: String) -> HINTERNET? {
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

/// Counts what has to be released: the session handles, and the requests, which WinHTTP holds too. For the tests, in debug builds only.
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
