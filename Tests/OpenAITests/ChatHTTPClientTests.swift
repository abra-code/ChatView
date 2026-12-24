// Tests/OpenAITests/ChatHTTPClientTests.swift
//
// The transport over a scripted ChatHTTPClient that hands over pieces of bytes, as the libraries of other platforms
// do, and the splitter that makes lines of them. OpenAITransportTests covers the same transport over URLSession.

import XCTest
@testable import ChatViewOpenAI
import ChatView

private final class ScriptedHTTPClient: ChatHTTPClient, @unchecked Sendable {
    enum End {
        case finish
        case fail(String)
        case hang
    }

    private let lock = NSLock()
    private var sent: [ChatHTTPRequest] = []
    private var stopped = 0
    private var invalidated = 0
    private let status: Int
    private let pieces: [Data]
    private let end: End

    init(status: Int = 200, pieces: [Data], end: End = .finish) {
        self.status = status
        self.pieces = pieces
        self.end = end
    }

    var requests: [ChatHTTPRequest] { lock.withLock { sent } }
    /// How many answers were given up before their end.
    var stoppedCount: Int { lock.withLock { stopped } }
    var invalidatedCount: Int { lock.withLock { invalidated } }

    func send(_ request: ChatHTTPRequest) async throws -> any ChatHTTPResponse {
        lock.withLock { sent.append(request) }
        let stream = AsyncThrowingStream<Data, any Error> { continuation in
            continuation.onTermination = { [weak self] reason in
                if case .cancelled = reason {
                    self?.lock.withLock { self?.stopped += 1 }
                }
            }
            for piece in pieces {
                continuation.yield(piece)
            }
            switch end {
            case .finish: continuation.finish()
            case .fail(let message): continuation.finish(throwing: ChatHTTPError(message))
            case .hang: break
            }
        }
        return ChatHTTPPieces(status: status, pieces: stream)
    }

    func invalidate() {
        lock.withLock { invalidated += 1 }
    }
}

private final class WarningLogger: ChatLogger, @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [String] = []

    var warnings: [String] { lock.withLock { stored } }

    func log(_ message: String, _ level: ChatLogLevel) {
        if level == .warning {
            lock.withLock { stored.append(message) }
        }
    }
}

final class ChatHTTPClientTests: XCTestCase {

    /// Runs one prompt and returns its events up to the end of the turn.
    private func turn(_ client: ScriptedHTTPClient, settings: [String: Any] = [:], cancelAfterText: Bool = false) async throws -> [ChatEvent] {
        let base: [String: Any] = ["baseURL": "http://stub.local/v1", "model": "m"]
        let config = ChatTransportConfig(settings: base.merging(settings) { $1 })
        let transport = try OpenAIChatTransport(config: config, logger: WarningLogger(), client: client)
        await transport.send(.prompt(text: "hi"))
        let timeout = Task {
            try await Task.sleep(nanoseconds: 5_000_000_000)
            await transport.stop()
        }
        var events: [ChatEvent] = []
        for await event in transport.events {
            events.append(event)
            if case .messageDelta = event, cancelAfterText {
                await transport.send(.cancel)
            }
            if case .messageEnd = event {
                break
            }
        }
        timeout.cancel()
        await transport.stop()
        return events
    }

    private func text(_ events: [ChatEvent]) -> String {
        events.map { event in
            if case .messageDelta(_, let text) = event {
                return text
            }
            return ""
        }.joined()
    }

    private func stopReason(_ events: [ChatEvent]) -> String? {
        guard case .messageEnd(_, let reason)? = events.last else {
            return nil
        }
        return reason
    }

    private func error(_ events: [ChatEvent]) -> String? {
        for case .error(let message, _) in events {
            return message
        }
        return nil
    }

    private let greeting = "data: {\"choices\":[{\"delta\":{\"content\":\"Gr\u{FC}\u{DF}e \u{1F600}\"}}]}\r\n\r\ndata: [DONE]\r\n\r\n"

    // MARK: - The transport

    func testTurnFromSingleBytes() async throws {
        let client = ScriptedHTTPClient(pieces: greeting.utf8.map { Data([$0]) })
        let events = try await turn(client)
        XCTAssertEqual(text(events), "Gr\u{FC}\u{DF}e \u{1F600}")
        XCTAssertEqual(stopReason(events), "stop")
        XCTAssertEqual(client.invalidatedCount, 1, "stop() must invalidate the client")
    }

    func testTheRequest() async throws {
        let client = ScriptedHTTPClient(pieces: [Data(greeting.utf8)])
        _ = try await turn(client, settings: ["apiKey": "key"])
        let request = try XCTUnwrap(client.requests.first)
        XCTAssertEqual(request.method, "POST")
        XCTAssertEqual(request.url.absoluteString, "http://stub.local/v1/chat/completions")
        XCTAssertEqual(request.headers, ["Content-Type": "application/json", "Accept": "text/event-stream",
                                         "Authorization": "Bearer key"])
        let body = try XCTUnwrap(ChatHostValue.object(from: request.body, keys: ["model", "messages"]))
        XCTAssertEqual(body["model"] as? String, "m")
        XCTAssertEqual((body["messages"] as? [[String: Any]])?.first?["content"] as? String, "hi")
    }

    func testModelIsReadFromPieces() async throws {
        let list = Data(#"{"data":[{"id":"first"},{"id":"second"}]}"#.utf8)
        let client = ScriptedHTTPClient(pieces: [list.prefix(20), list.dropFirst(20)])
        let config = ChatTransportConfig(settings: ["baseURL": "http://stub.local/v1/"])
        let transport = try OpenAIChatTransport(config: config, logger: WarningLogger(), client: client)
        await transport.start()
        await transport.stop()
        var model: String?
        for await case .sessionReady(_, let options) in transport.events {
            model = options.first?.currentValue
        }
        XCTAssertEqual(model, "first")
        let request = try XCTUnwrap(client.requests.first)
        XCTAssertEqual(request.method, "GET")
        XCTAssertEqual(request.url.absoluteString, "http://stub.local/v1/models")
        XCTAssertEqual(request.headers, ["Accept": "application/json"])
        XCTAssertNil(request.body)
    }

    func testFailureAfterTextKeepsTheText() async throws {
        let first = "data: {\"choices\":[{\"delta\":{\"content\":\"partial\"}}]}\n"
        let events = try await turn(ScriptedHTTPClient(pieces: [Data(first.utf8)], end: .fail("The connection was lost.")))
        XCTAssertEqual(text(events), "partial")
        XCTAssertEqual(error(events), "openai-sse request failed: The connection was lost.")
        XCTAssertEqual(stopReason(events), "error")
    }

    func testErrorStatusShowsTheServerMessage() async throws {
        let body = Data(#"{"error":{"message":"context length exceeded"}}"#.utf8)
        let failed = try await turn(ScriptedHTTPClient(status: 400, pieces: [body.prefix(9), body.dropFirst(9)]))
        XCTAssertEqual(error(failed), "openai-sse HTTP 400: context length exceeded")

        // A body that never ends is read up to the cap.
        let endless = ScriptedHTTPClient(status: 502, pieces: [Data(repeating: 0x61, count: 10_000)], end: .hang)
        let events = try await turn(endless)
        XCTAssertEqual(error(events), "openai-sse HTTP 502: " + String(repeating: "a", count: 8192))
    }

    func testCancelEndsTheRequest() async throws {
        let first = "data: {\"choices\":[{\"delta\":{\"content\":\"partial\"}}]}\n"
        let client = ScriptedHTTPClient(pieces: [Data(first.utf8)], end: .hang)
        let events = try await turn(client, cancelAfterText: true)
        XCTAssertEqual(text(events), "partial")
        XCTAssertNil(error(events))
        XCTAssertEqual(stopReason(events), "cancelled", "half an answer must not pass for a whole one")
        XCTAssertEqual(client.stoppedCount, 1)
    }

    func testErrorBodyCutInsideACharacterKeepsItsText() {
        // One byte, then characters of two, three and four bytes, cut at every byte.
        let body = Data("a\u{E9}\u{20AC}\u{1F600}".utf8)
        let expected = ["", "a", "a", "a\u{E9}", "a\u{E9}", "a\u{E9}", "a\u{E9}\u{20AC}", "a\u{E9}\u{20AC}", "a\u{E9}\u{20AC}",
                        "a\u{E9}\u{20AC}", "a\u{E9}\u{20AC}\u{1F600}"]
        for (count, text) in expected.enumerated() {
            XCTAssertEqual(OpenAIChatTransport.errorText(from: body.prefix(count), status: 500),
                           text.isEmpty ? "openai-sse HTTP 500" : "openai-sse HTTP 500: \(text)", "\(count) bytes")
        }
        XCTAssertEqual(OpenAIChatTransport.errorText(from: Data([0x61, 0xE9, 0x62]), status: 500), "openai-sse HTTP 500: a\u{FFFD}b")
    }

    // MARK: - The key over http

    private func warnings(_ baseURL: String, apiKey: String = "s3cret") throws -> [String] {
        let logger = WarningLogger()
        let config = ChatTransportConfig(settings: ["baseURL": baseURL, "apiKey": apiKey])
        _ = try OpenAIChatTransport(config: config, logger: logger, client: ScriptedHTTPClient(pieces: []))
        return logger.warnings
    }

    func testKeyOverHTTPToAPublicAddressIsWarnedAbout() throws {
        for (url, host) in [("http://api.example.com/v1", "api.example.com"), ("HTTP://8.8.8.8:8080/v1", "8.8.8.8"),
                            ("http://user:s3cret@api.example.com/v1?key=s3cret", "api.example.com"),
                            ("http://[2001:db8::1]:8080/v1", "2001:db8::1")] {
            let logged = try warnings(url)
            XCTAssertEqual(logged.count, 1, url)
            XCTAssertTrue(logged.first?.contains(host) ?? false, logged.first ?? "")
            XCTAssertFalse(logged.first?.contains("s3cret") ?? true, "the key must not be in the log")
        }
    }

    func testNoWarningForAPrivateAddressHTTPSOrNoKey() throws {
        for url in ["http://127.0.0.1:8080/v1", "http://localhost:8080/v1", "http://[::1]:8080/v1", "http://[fd00::1]/v1",
                    "http://192.168.1.5/v1", "http://mac.local/v1", "https://api.example.com/v1", "HTTPS://8.8.8.8/v1"] {
            XCTAssertEqual(try warnings(url), [], url)
        }
        XCTAssertEqual(try warnings("http://api.example.com/v1", apiKey: ""), [])
    }

    // MARK: - Addresses in messages

    func testMessagesDoNotShowTheAddress() async throws {
        let logger = WarningLogger()
        XCTAssertThrowsError(try OpenAIChatTransport(
            config: ChatTransportConfig(settings: ["baseURL": "http://user:s3cret@[broken/v1?key=s3cret"]),
            logger: logger, client: ScriptedHTTPClient(pieces: []))) { error in
            XCTAssertFalse("\(error)".contains("s3cret"), "\(error)")
            XCTAssertTrue("\(error)".contains("not a valid URL"), "\(error)")
        }
        let transport = try OpenAIChatTransport(
            config: ChatTransportConfig(settings: ["baseURL": "https://user:s3cret@api.example.com/s3cret/v1"]),
            logger: logger, client: ScriptedHTTPClient(status: 404, pieces: []))
        await transport.start()
        await transport.stop()
        XCTAssertEqual(logger.warnings.count, 1)
        XCTAssertTrue(logger.warnings.first?.contains("from api.example.com;") ?? false, logger.warnings.first ?? "")
    }

    // MARK: - The splitter

    private func split(_ pieces: [Data], limit: Int = ChatLineSplitter.maximumLineSize) throws -> [String] {
        var splitter = ChatLineSplitter(maximumLineSize: limit)
        var lines = try pieces.flatMap { try splitter.add($0) }
        if let last = splitter.finish() {
            lines.append(last)
        }
        return lines
    }

    func testEveryCutGivesTheSameLines() throws {
        let bytes = Data("one\ntwo\r\n\r\nthr\u{E9}\u{1F600}e\rfour\u{2028}still four\n\nlast".utf8)
        let expected = ["one", "two", "thr\u{E9}\u{1F600}e", "four\u{2028}still four", "last"]
        for first in 0...bytes.count {
            for second in first...bytes.count {
                // The last piece is a slice, whose indices do not start at 0.
                let pieces = [Data(bytes[..<first]), Data(bytes[first..<second]), bytes[second...]]
                XCTAssertEqual(try split(pieces), expected, "cut at \(first) and \(second)")
            }
        }
    }

    func testSingleBytesGiveTheSameLines() throws {
        let bytes = Data("one\ntwo\r\n\r\nthr\u{E9}e\rfour\u{2028}still four\n\nlast".utf8)
        var splitter = ChatLineSplitter(maximumLineSize: 20)
        var lines = try bytes.compactMap { try splitter.add($0) }
        lines.append(try XCTUnwrap(splitter.finish()))
        XCTAssertEqual(lines, try split([bytes]))

        for byte in Data(repeating: 0x61, count: 20) {
            XCTAssertNil(try splitter.add(byte))
        }
        XCTAssertThrowsError(try splitter.add(0x61), "over the limit")
    }

    func testUnfinishedLineIsHeldBack() throws {
        var splitter = ChatLineSplitter()
        XCTAssertEqual(try splitter.add(Data("data: a".utf8)), [])
        XCTAssertEqual(try splitter.add(Data("b\nc".utf8)), ["data: ab"])
        XCTAssertEqual(splitter.finish(), "c")
        XCTAssertNil(splitter.finish())
    }

    func testLineLimit() throws {
        XCTAssertEqual(try split([Data("12345\n123".utf8), Data("45\n".utf8)], limit: 5), ["12345", "12345"])
        XCTAssertThrowsError(try split([Data("123".utf8), Data("456".utf8)], limit: 5))
        XCTAssertThrowsError(try split([Data("123456\n".utf8)], limit: 5))
    }

    func testBytesThatAreNotUTF8AreReplaced() throws {
        XCTAssertEqual(try split([Data([0x61, 0xFF, 0x62, 0x0A])]), ["a\u{FFFD}b"])
    }
}
