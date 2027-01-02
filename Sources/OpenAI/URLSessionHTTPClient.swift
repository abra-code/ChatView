// Sources/OpenAI/URLSessionHTTPClient.swift
//
// ChatHTTPClient with URLSession, for Apple platforms. Redirects are refused, as on Linux and Windows: following one could
// hand the conversation to another server.

#if canImport(Darwin)

import Foundation
import ChatView

/// Answers a redirect with the redirect itself. URLSession leaves out the Authorization header on the way to another host,
/// but it does send the body there.
private final class NoRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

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
            let (bytes, response) = try await session.bytes(for: urlRequest, delegate: NoRedirects())
            guard let http = response as? HTTPURLResponse else {
                throw ChatHTTPError("the response was not HTTP")
            }
            if let redirect = Self.redirectText(of: http, from: request.url) {
                bytes.task.cancel()
                throw ChatHTTPError(redirect)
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

    /// As HTTPText.redirect in ChatViewNetwork says it: the new address by its scheme and host only, as the rest can hold a
    /// password or a key.
    private static func redirectText(of response: HTTPURLResponse, from url: URL) -> String? {
        guard [301, 302, 303, 307, 308].contains(response.statusCode) else {
            return nil
        }
        let target = response.value(forHTTPHeaderField: "Location").flatMap { URL(string: $0, relativeTo: url) }?.absoluteURL
        guard let scheme = target?.scheme, let host = target?.host, !host.isEmpty,
              host.utf8.allSatisfy({ $0 > 0x20 && $0 < 0x7F }) else {
            return "the server redirects to another address, which is not followed"
        }
        let shownHost = host.contains(":") && !host.hasPrefix("[") ? "[\(host)]" : host
        return "the server redirects to \(scheme)://\(shownHost), which is not followed"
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
