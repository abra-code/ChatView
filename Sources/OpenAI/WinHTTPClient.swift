// Sources/OpenAI/WinHTTPClient.swift
//
// ChatHTTPClient with WinHTTP, for Windows. Redirects are refused, as on Linux: following one could hand the API key and
// the conversation to another server.

#if os(Windows)

import ChatView
import ChatViewNetwork
import FoundationEssentials

/// A request that still runs is canceled with `invalidate()`, or with the client.
final class WinHTTPClient: ChatHTTPClient {

    private let session: WinHTTPSession

    /// `timeout`: how long the server may stay silent, in seconds.
    init(timeout: UInt32 = 120) {
        session = WinHTTPSession(timeout: timeout)
    }

    deinit {
        session.end()
    }

    func invalidate() {
        session.end()
    }

    func send(_ request: ChatHTTPRequest) async throws -> any ChatHTTPResponse {
        try await ChatHTTPPieces.answer(to: WinHTTPRequest(session: session, method: request.method, url: request.url,
                                                           headers: request.headers, body: request.body))
    }
}

extension OpenAIChatTransport {
    /// With WinHTTP.
    convenience init(config: ChatTransportConfig, logger: any ChatLogger) throws {
        try self.init(config: config, logger: logger, client: WinHTTPClient())
    }
}

#endif
