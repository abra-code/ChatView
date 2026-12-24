// Sources/OpenAI/URLSessionHTTPClient.swift
//
// ChatHTTPClient with URLSession, for Apple platforms.

#if canImport(Darwin)

import Foundation
import ChatView

final class URLSessionHTTPClient: ChatHTTPClient {

    private let session: URLSession
    private let ownsSession: Bool

    /// With a session of its own.
    init() {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 120
        configuration.waitsForConnectivity = false
        session = URLSession(configuration: configuration)
        ownsSession = true
    }

    /// With the caller's session, which stays valid.
    init(session: URLSession) {
        self.session = session
        ownsSession = false
    }

    func send(_ request: ChatHTTPRequest) async throws -> any ChatHTTPResponse {
        var urlRequest = URLRequest(url: request.url)
        urlRequest.httpMethod = request.method
        urlRequest.httpBody = request.body
        for (name, value) in request.headers {
            urlRequest.setValue(value, forHTTPHeaderField: name)
        }
        do {
            let (bytes, response) = try await session.bytes(for: urlRequest)
            guard let http = response as? HTTPURLResponse else {
                throw ChatHTTPError("the response was not HTTP")
            }
            return Response(status: http.statusCode, bytes: bytes)
        } catch {
            throw Self.seamError(error)
        }
    }

    func invalidate() {
        if ownsSession {
            session.invalidateAndCancel()
        }
    }

    private static func seamError(_ error: any Error) -> any Error {
        if error is CancellationError || error is ChatHTTPError {
            return error
        }
        if (error as? URLError)?.code == .cancelled {
            return CancellationError()
        }
        return ChatHTTPError(error.localizedDescription)
    }

    private struct Response: ChatHTTPResponse {
        let status: Int
        let bytes: URLSession.AsyncBytes

        func lines() -> ChatHTTPLines {
            ChatHTTPLines {
                // Not `bytes.lines`: it also cuts at U+2028, U+2029 and U+0085, which JSON text may hold as they are.
                var iterator = bytes.makeAsyncIterator()
                var splitter = ChatLineSplitter()
                return {
                    do {
                        while let byte = try await iterator.next() {
                            if let line = try splitter.add(byte) {
                                return line
                            }
                        }
                        return splitter.finish()
                    } catch {
                        throw URLSessionHTTPClient.seamError(error)
                    }
                }
            }
        }

        func read(atMost limit: Int) async -> Data {
            var collected = Data()
            do {
                for try await byte in bytes {
                    collected.append(byte)
                    if collected.count >= limit {
                        break
                    }
                }
            } catch {
                // What arrived before the failure is the answer.
            }
            return collected
        }
    }
}

extension OpenAIChatTransport {
    /// With URLSession.
    convenience init(config: ChatTransportConfig, logger: any ChatLogger) throws {
        try self.init(config: config, logger: logger, client: URLSessionHTTPClient())
    }
}

#endif
