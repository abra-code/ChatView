// Tests/OpenAITests/URLSessionRedirectTests.swift
//
// URLSessionHTTPClient against a server that redirects. PlatformHTTPClientTests has the same for Linux and Windows.

#if canImport(Darwin)

import Foundation
import Network
import XCTest
@testable import ChatViewOpenAI

/// Answers every connection on the loopback address with the same bytes.
private final class FixedServer: @unchecked Sendable {
    private let listener: NWListener
    private let lock = NSLock()
    private var connections: [NWConnection] = []

    var count: Int { lock.withLock { connections.count } }
    var port: UInt16 { listener.port?.rawValue ?? 0 }

    init(_ answer: String) async throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
        listener.newConnectionHandler = { [weak self] connection in
            self?.lock.withLock { self?.connections.append(connection) }
            connection.start(queue: .global())
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { _, _, _, _ in
                connection.send(content: Data(answer.utf8), completion: .contentProcessed { _ in connection.cancel() })
            }
        }
        let states = AsyncStream<NWListener.State> { continuation in
            listener.stateUpdateHandler = { continuation.yield($0) }
        }
        listener.start(queue: .global())
        for await state in states {
            if case .ready = state { return }
            if case .failed(let error) = state { throw error }
        }
    }

    func stop() { listener.cancel() }
}

final class URLSessionRedirectTests: XCTestCase {

    /// The error of a request that `server` answers.
    private func failure(of server: FixedServer, path: String = "/v1/chat/completions") async throws -> String? {
        let client = URLSessionHTTPClient()
        defer { client.invalidate() }
        let url = try XCTUnwrap(URL(string: "http://127.0.0.1:\(server.port)\(path)"))
        do {
            _ = try await client.send(ChatHTTPRequest(method: "POST", url: url, headers: ["Authorization": "Bearer key"],
                                                      body: Data("the conversation".utf8)))
            return nil
        } catch let error as ChatHTTPError {
            return error.message
        }
    }

    func testTheConversationDoesNotGoToAnotherServer() async throws {
        let other = try await FixedServer("HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok")
        defer { other.stop() }
        for status in [301, 302, 303, 307, 308] {
            let location = "http://localhost:\(other.port)/v1?key=secret"
            let server = try await FixedServer(
                "HTTP/1.1 \(status) Moved\r\nLocation: \(location)\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
            let message = try await failure(of: server)
            server.stop()
            XCTAssertEqual(message, "the server redirects to http://localhost, which is not followed", "\(status)")
        }
        XCTAssertEqual(other.count, 0)
    }

    func testARedirectToNowhere() async throws {
        for header in ["", "Location: http://a%0D%0Ab/\r\n"] {
            let server = try await FixedServer(
                "HTTP/1.1 307 Moved\r\n\(header)Content-Length: 0\r\nConnection: close\r\n\r\n")
            let message = try await failure(of: server)
            server.stop()
            XCTAssertEqual(message, "the server redirects to another address, which is not followed", header)
        }
    }
}

#endif
