// Sources/OpenAI/SoupHTTPClient.swift
//
// ChatHTTPClient with libsoup, for Linux. Redirects are refused: following one could hand the API key and the
// conversation to another server.

#if os(Linux)

import ChatView
import ChatViewNetwork
import FoundationEssentials

/// Its thread starts with the first request and ends with `invalidate()`, or with the client. A request that still
/// runs is canceled then.
final class SoupHTTPClient: ChatHTTPClient {

    private let thread: SoupThread

    /// `timeout`: how long the server may stay silent, in seconds.
    init(timeout: UInt32 = 120) {
        thread = SoupThread(timeout: timeout)
    }

    deinit {
        thread.end()
    }

    func invalidate() {
        thread.end()
    }

    func send(_ request: ChatHTTPRequest) async throws -> any ChatHTTPResponse {
        try await ChatHTTPPieces.answer(to: SoupRequest(thread: thread, method: request.method, url: request.url,
                                                        headers: request.headers, body: request.body))
    }
}

extension OpenAIChatTransport {
    /// With libsoup.
    convenience init(config: ChatTransportConfig, logger: any ChatLogger) throws {
        try self.init(config: config, logger: logger, client: SoupHTTPClient())
    }
}

#endif
