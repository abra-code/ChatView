// Sources/Network/SoupRequest.swift
//
// One HTTP request with libsoup. Its answer arrives in pieces, as the server sends them.

#if os(Linux)

import CChatViewSoup
import FoundationEssentials
import Synchronization

package final class SoupRequest: @unchecked Sendable {

    package enum End: Equatable, Sendable {
        case complete
        case canceled
        /// With a sentence for people.
        case failed(String)
    }

    /// What `start` and `read` are answered with. After an end, every answer is that end.
    package enum Answer: Equatable, Sendable {
        case status(Int)
        case piece(Data)
        case end(End)
    }

    /// Called once, on the libsoup thread or, when that has ended, on the caller's.
    package typealias Reply = @Sendable (Answer) -> Void

    private let thread: SoupThread
    private let method: String
    private let url: URL
    private let headers: [String: String]
    private let body: Data?
    private let isCanceled = Mutex(false)

    // Below: only on the thread.
    private var reply: Reply?
    private var end: End?
    /// A call to GIO is under way, and its callback will come.
    private var isCalling = false
    private var message: OpaquePointer?
    private var stream: UnsafeMutablePointer<GInputStream>?
    private var cancellable: UnsafeMutablePointer<GCancellable>?

    private static let pieceSize: gsize = 64 * 1024
    private static let redirects: Set<UInt32> = [301, 302, 303, 307, 308]

    package init(thread: SoupThread, method: String, url: URL, headers: [String: String], body: Data?) {
        self.thread = thread
        self.method = method
        self.url = url
        self.headers = headers
        self.body = body
        SoupLive.add(1)
    }

    deinit {
        SoupLive.add(-1)
    }

    /// Sends the request, and answers with its status or its end. Called once.
    package func start(_ reply: @escaping Reply) {
        ask(reply) { $0.begin() }
    }

    /// Answers with the next piece of the body or with its end. Nothing is read before it is asked for, so a slow
    /// reader slows the server down and the answer does not pile up here. Called after the answer to the call before.
    package func read(_ reply: @escaping Reply) {
        ask(reply) { $0.readPiece() }
    }

    private func ask(_ reply: @escaping Reply, _ work: @escaping @Sendable (SoupRequest) -> Void) {
        let refusal = thread.run { [self] in
            if let end {
                return reply(.end(end))
            }
            self.reply = reply
            work(self)
        }
        switch refusal {
        case nil:       break
        case .ended:    reply(.end(.canceled))
        case .noThread: reply(.end(.failed("the system could not start a thread for the request")))
        }
    }

    /// Ends the request, from any thread, before `start` too. A call that waits is answered soon, with the end.
    package func cancel() {
        let isFirst = isCanceled.withLock { canceled in
            defer { canceled = true }
            return !canceled
        }
        if isFirst {
            // On the thread, since libsoup reacts to it there. A thread that has ended has canceled its requests.
            _ = thread.run { [self] in abort() }
        }
    }

    // MARK: On the thread

    /// Ends the request: through the callback of the call to GIO that is under way, or here when there is none, as
    /// between two reads.
    func abort() {
        isCanceled.withLock { $0 = true }
        // Not at once: libsoup before 3.6.6 finishes a message twice, and frees memory twice, when the cancel comes
        // after it has read the headers and before it has handled them. That step waits in the context at the usual
        // priority, the one given to soup_session_send_async, so it is over once this runs. A send at a lower priority
        // than this would bring the error back.
        thread.runWhenIdle { [self] in
            if isCalling, let cancellable {
                g_cancellable_cancel(cancellable)
            } else {
                finish(.canceled)
            }
        }
    }

    private func begin() {
        guard !isCanceled.withLock({ $0 }) else {
            return finish(.canceled)
        }
        let scheme = url.scheme?.lowercased()
        // The host comes decoded, and libsoup writes it into the Host header as it is: a %0D%0A in it would start
        // another header.
        guard scheme == "http" || scheme == "https", let host = url.host, !host.isEmpty,
              !host.utf8.contains(where: { $0 < 0x20 || $0 == 0x7F }),
              let message = soup_message_new(method, url.absoluteString) else {
            return finish(.failed("the address cannot be used for a request"))
        }
        SoupLive.track(UnsafeMutableRawPointer(message))
        self.message = message
        if scheme == "https", g_tls_backend_supports_tls(g_tls_backend_get_default()) == 0 {
            return finish(.failed("https needs the package glib-networking, which is not installed"))
        }
        // libsoup would read the whole body of a redirect, without a limit, before it follows.
        soup_message_add_flags(message, SOUP_MESSAGE_NO_REDIRECT)
        // Over HTTP/2, libsoup reads ahead without a limit, however slow the reader is.
        soup_message_set_force_http1(message, 1)
        if let body {
            let bytes = body.withUnsafeBytes { g_bytes_new($0.baseAddress, gsize($0.count)) }
            soup_message_set_request_body_from_bytes(message, nil, bytes)
            g_bytes_unref(bytes)
        }
        let fields = soup_message_get_request_headers(message)
        for (name, value) in headers {
            // libsoup leaves such a header out, and the request would go without it.
            guard !value.utf8.contains(where: { $0 == 0x0D || $0 == 0x0A || $0 == 0 }) else {
                return finish(.failed("the \(name) header has a line break in it"))
            }
            soup_message_headers_replace(fields, name, value)
        }

        let cancellable = g_cancellable_new()!
        SoupLive.track(cancellable)
        self.cancellable = cancellable
        thread.add(self)
        let session = thread.session(forHost: host.trimmingBrackets)
        let ready = SoupBox<OpaquePointer?> { [self] result in
            isCalling = false
            var error: UnsafeMutablePointer<GError>?
            stream = soup_session_send_finish(session, result, &error)
            if let stream {
                SoupLive.track(stream)
            }
            guard isGoing(stream != nil, error) else {
                return
            }
            let status = UInt32(soup_message_get_status(message).rawValue)
            if Self.redirects.contains(status) {
                // Its body is not read: releasing the stream closes the connection.
                return finish(.failed(redirectText(message)))
            }
            answer(.status(Int(status)))
        }
        isCalling = true
        soup_session_send_async(session, message, G_PRIORITY_DEFAULT, cancellable, soupReady, ready.retainedPointer)
    }

    private func readPiece() {
        let ready = SoupBox<OpaquePointer?> { [self] result in
            isCalling = false
            var error: UnsafeMutablePointer<GError>?
            let bytes = g_input_stream_read_bytes_finish(stream, result, &error)
            defer {
                if let bytes {
                    g_bytes_unref(bytes)
                }
            }
            guard isGoing(bytes != nil, error) else {
                return
            }
            var size: gsize = 0
            guard let start = g_bytes_get_data(bytes, &size), size > 0 else {
                return finish(.complete)
            }
            answer(.piece(Data(bytes: start, count: Int(size))))
        }
        isCalling = true
        // It returns what has arrived, and does not wait for a full piece. The size is that of the decompressed text.
        g_input_stream_read_bytes_async(stream, Self.pieceSize, G_PRIORITY_DEFAULT, cancellable, soupReady,
                                        ready.retainedPointer)
    }

    /// After a call to GIO: false, with the request finished, when it failed or the request was canceled meanwhile.
    private func isGoing(_ succeeded: Bool, _ error: UnsafeMutablePointer<GError>?) -> Bool {
        defer {
            if let error {
                g_error_free(error)
            }
        }
        if isCanceled.withLock({ $0 }) {
            finish(.canceled)
            return false
        }
        if succeeded {
            return true
        }
        if let error, error.pointee.domain == g_io_error_quark(), error.pointee.code == gint(G_IO_ERROR_TIMED_OUT.rawValue) {
            finish(.failed("the server did not answer in time"))
        } else {
            finish(.failed(error.map { String(cString: $0.pointee.message) } ?? "the request failed"))
        }
        return false
    }

    /// Names the new address by its scheme and host only. The rest can hold a password or a key.
    private func redirectText(_ message: OpaquePointer) -> String {
        let location = soup_message_headers_get_one(soup_message_get_response_headers(message), "Location")
        let target = location.flatMap { URL(string: String(cString: $0), relativeTo: url) }?.absoluteURL
        guard let scheme = target?.scheme, let host = target?.host, !host.isEmpty else {
            return "the server redirects to another address, which is not followed"
        }
        let shownHost = host.contains(":") && !host.hasPrefix("[") ? "[\(host)]" : host
        return "the server redirects to \(scheme)://\(shownHost), which is not followed"
    }

    private func answer(_ answer: Answer) {
        let waiting = reply
        reply = nil
        waiting?(answer)
    }

    private func finish(_ end: End) {
        guard self.end == nil else {
            return
        }
        self.end = end
        // Before its end, this closes the connection.
        if let stream {
            g_object_unref(stream)
        }
        if let message {
            g_object_unref(UnsafeMutableRawPointer(message))
        }
        if let cancellable {
            g_object_unref(cancellable)
        }
        (stream, message) = (nil, nil)
        answer(.end(end))
        if cancellable != nil {
            cancellable = nil
            thread.remove(self)
        }
    }
}

private extension String {
    /// An IPv6 address as it stands in a URL, without its brackets.
    var trimmingBrackets: String {
        hasPrefix("[") && hasSuffix("]") ? String(dropFirst().dropLast()) : self
    }
}

#endif
