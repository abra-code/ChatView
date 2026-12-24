// Tests/ACPTests/ACPRemoteLiveTests.swift
//
// An optional test that drives the real ACPRemoteTransport, with the platform's own socket, against a running
// chatview-acp-bridge. Skipped unless ACP_REMOTE_LIVE_URL is set. It sends one prompt and waits for the turn to end:
//
//   ACP_REMOTE_LIVE_URL=ws://127.0.0.1:8737/acp ACP_REMOTE_LIVE_TOKEN=... swift test --filter ACPRemoteLiveTests

import XCTest
@testable import ChatViewACP
import ChatView

private struct NoLogger: ChatLogger {
    func log(_ message: String, _ level: ChatLogLevel) {}
}

final class ACPRemoteLiveTests: XCTestCase {

    func testOneTurn() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let url = environment["ACP_REMOTE_LIVE_URL"] else {
            throw XCTSkip("ACP_REMOTE_LIVE_URL is not set")
        }
        let transport = try ACPRemoteTransport(config: ChatTransportConfig(settings: [
            "url": url, "token": environment["ACP_REMOTE_LIVE_TOKEN"] ?? "", "session": "new"]), logger: NoLogger())
        await transport.start()
        await transport.send(.prompt(text: environment["ACP_REMOTE_LIVE_PROMPT"] ?? "Say hello."))
        var characters = 0, reason: String?
        for await event in transport.events {
            if case .messageDelta(_, let text) = event {
                characters += text.utf8.count
            }
            if case .error(let message, _) = event {
                XCTFail(message)
                break
            }
            if case .messageEnd(_, let stopReason) = event, let stopReason {
                reason = stopReason
                break
            }
        }
        await transport.stop()
        XCTAssertNotNil(reason)
        XCTAssertGreaterThan(characters, 0)
        print("live turn: \(characters) bytes of text, ended with \(reason ?? "-")")
    }
}
