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

    func testThePathGoesBeforeTheQuery() async throws {
        for (base, address) in [("http://stub.local/v1", "http://stub.local/v1/chat/completions"),
                                ("http://stub.local", "http://stub.local/chat/completions"),
                                ("http://stub.local/v1//", "http://stub.local/v1/chat/completions"),
                                ("http://stub.local/v1/?api-version=2/3&x=a@b?", "http://stub.local/v1/chat/completions?api-version=2/3&x=a@b?"),
                                ("http://stub.local?a=1#top?b", "http://stub.local/chat/completions?a=1")] {
            let client = ScriptedHTTPClient(pieces: [Data(greeting.utf8)])
            _ = try await turn(client, settings: ["baseURL": base])
            XCTAssertEqual(client.requests.first?.url.absoluteString, address)
        }
    }

    func testANameOrAPasswordInTheAddressIsRefused() {
        func refusal(_ base: String) -> String {
            do {
                _ = try OpenAIChatTransport(config: ChatTransportConfig(settings: ["baseURL": base]), logger: WarningLogger(),
                                            client: ScriptedHTTPClient(pieces: []))
                return ""
            } catch {
                return "\(error)"
            }
        }
        for base in ["http://s3cret@a.example/v1", "http://a:s3cret@a.example/v1", "http://:s3cret@a.example", "https://a@b@a.example?x"] {
            XCTAssertTrue(["transport.baseURL has a user name or a password in it; use transport.apiKey",
                           "transport.baseURL is not a valid URL; it has to look like http://127.0.0.1:8080/v1"].contains(refusal(base)), base)
        }
        XCTAssertEqual(refusal("http://a:s3cret@a.example/v1"), "transport.baseURL has a user name or a password in it; use transport.apiKey")
        for base in ["http://a.example/@me/v1", "http://a.example?to=a@b.example"] {
            XCTAssertEqual(refusal(base), "", base)
        }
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

    // MARK: - Errors inside an answer

    private static let ended = "openai-sse: the server ended the answer with an error: "

    private func event(_ json: String) -> Data {
        Data("data: \(json)\n\n".utf8)
    }

    /// One prompt, and the conversation the next one would send.
    private func turnAndHistory(_ client: ScriptedHTTPClient) async throws -> ([ChatEvent], [String]) {
        let config = ChatTransportConfig(settings: ["baseURL": "http://stub.local/v1", "model": "m", "apiKey": "sk-ab/cd+ef=0123456789"])
        let transport = try OpenAIChatTransport(config: config, logger: WarningLogger(), client: client)
        await transport.send(.prompt(text: "hi"))
        let timeout = Task {
            try await Task.sleep(nanoseconds: 5_000_000_000)
            await transport.stop()
        }
        var events: [ChatEvent] = []
        for await event in transport.events {
            events.append(event)
            if case .messageEnd = event {
                break
            }
        }
        timeout.cancel()
        return (events, transport.conversationSnapshot.compactMap { $0["content"] as? String })
    }

    func testAnErrorInsideAnAnswerEndsItAndKeepsTheText() async throws {
        // The answer does not end by itself: the transport gives it up.
        let client = ScriptedHTTPClient(pieces: [
            event(#"{"choices":[{"delta":{"content":"Half"}}]}"#),
            event(#"{"error":null,"choices":[{"delta":{"content":"."}}]}"#),
            event(#"{"choices":[{"delta":{"tool_calls":[{"index":0,"function":{"name":"x"}}]}}]}"#),
            event(#"{"error":{"message":"no sk-ab/cd+ef=0123456789","code":500},"choices":[{"delta":{"content":"not shown"}}],"usage":{"total_tokens":5}}"#),
            event("[DONE]"), event(#"{"choices":[{"delta":{"content":"nor this"}}]}"#)], end: .hang)
        let (events, history) = try await turnAndHistory(client)
        XCTAssertEqual(text(events), "Half.")
        XCTAssertEqual(events.count, 5, "start, two pieces, the error and the end: no tool card, no usage")
        guard case .error(let message, let recoverable) = try XCTUnwrap(events.dropLast().last) else {
            return XCTFail("expected the error before the end")
        }
        XCTAssertEqual(message, Self.ended + "no ...")
        XCTAssertTrue(recoverable)
        XCTAssertEqual(stopReason(events), "error")
        XCTAssertEqual(history, ["hi", "Half."])
        XCTAssertEqual(client.stoppedCount, 1)
    }

    func testAnErrorInsteadOfAnAnswerTakesTheQuestionBack() async throws {
        let client = ScriptedHTTPClient(pieces: [event(#"{"choices":[{"delta":{"reasoning_content":"Hm"}}]}"#), event(#"{"error":"too long"}"#)])
        let (events, history) = try await turnAndHistory(client)
        XCTAssertEqual(error(events), Self.ended + "too long")
        XCTAssertEqual(stopReason(events), "error")
        XCTAssertEqual(history, [], "thoughts alone are no text")
    }

    func testWhatIsAnErrorInAPiece() throws {
        func message(_ json: String) throws -> String? {
            let chunk = try XCTUnwrap(ChatHostValue.object(from: "{\(json)}", keys: ["error"]))
            return OpenAIChatTransport.errorInAnswer(chunk)?.message
        }
        for none in ["", #""error":null"#, #""error":false"#, #""error":true"#, #""error":5"#, #""error":[]"#, #""error":["a"]"#,
                     #""error":"""#, #""error":" \n""#] {
            XCTAssertNil(try message(none), none)
        }
        XCTAssertEqual(try message(#""error":" x ""#), "x")
        XCTAssertEqual(try message(#""error":{"message":" m ","code":1}"#), "m")
        XCTAssertEqual(try message(#""error":{"message":"","code":1}"#), #"{"code":1,"message":""}"#)
        XCTAssertEqual(try message(#""error":{"message":5,"code":"a/b"}"#), #"{"code":"a/b","message":5}"#)
        XCTAssertEqual(try message(#""error":{}"#), "{}")
        let long = try XCTUnwrap(OpenAIChatTransport.errorInAnswer(["error": String(repeating: "y", count: 9000)]))
        XCTAssertEqual(long.message.count, 8192)
        XCTAssertTrue(long.isCut)
        XCTAssertEqual(OpenAIChatTransport.errorInAnswer(["error": String(repeating: "y", count: 8192)])?.isCut, false)
    }

    // MARK: - Secrets in what a server says

    private func refusal(_ body: String, settings: [String: Any]) async throws -> String? {
        let events = try await turn(ScriptedHTTPClient(status: 401, pieces: [Data(body.utf8)]), settings: settings)
        return error(events)?.replacingOccurrences(of: String(repeating: "x", count: 8000), with: "")
    }

    func testARefusalDoesNotShowTheKey() async throws {
        let key: [String: Any] = ["apiKey": "sk-ab/cd+ef=0123456789"]
        let start = "openai-sse HTTP 401: "
        for written in ["sk-ab/cd+ef=0123456789", #"sk-ab\/cd+ef=0123456789"#, "sk-ab%2Fcd%2Bef%3D0123456789", "sk-ab%2fcd%2bef%3d0123456789"] {
            let shown = try await refusal("bad key \(written)!", settings: key)
            XCTAssertEqual(shown, start + "bad key ...!", written)
            let inJSON = try await refusal(#"{"error":{"message":"bad key \#(written)"}}"#, settings: key)
            XCTAssertEqual(inJSON, start + "bad key ...", written)
        }
        // The limit cuts the key; three characters of it are the same in many keys.
        let cut = try await refusal(String(repeating: "x", count: 8180) + "sk-ab/cd+ef=0123456789", settings: key)
        XCTAssertEqual(cut, start + String(repeating: "x", count: 180) + "...")
        let barely = try await refusal(String(repeating: "x", count: 8189) + "sk-ab/cd+ef=0123456789", settings: key)
        XCTAssertEqual(barely, start + String(repeating: "x", count: 189) + "sk-")
        let short = try await refusal("none of it", settings: ["apiKey": "none"])
        XCTAssertEqual(short, start + "none of it", "a short key is a word")
    }

    func testPartsOfTheAddressAreTakenOut() {
        let query = "version=2&code=s%2Fcret+word%21&t=short"
        let secrets = OpenAISecrets(apiKey: "", address: "http://a.example/v1?\(query)#top")
        for said in [query, "code=s%2Fcret+word%21", "s%2Fcret+word%21", "s/cret word!", #"s\/cret word!"#, "s%2Fcret%20word!",
                     "s%2fcret+word%21", "s%2fcret%20word!", "version=2"] {
            XCTAssertEqual(secrets.removed(from: "no \(said).", isCut: false), "no ....", said)
        }
        XCTAssertEqual(secrets.removed(from: "too short", isCut: false), "too short")
        // One that begins like another leaves nothing of it.
        XCTAssertEqual(OpenAISecrets(apiKey: "", address: "http://a?a=longvalue&b=longvalue42").removed(from: "longvalue42", isCut: false), "...")
        // Such a part can begin like a common word, so its beginning goes only from a text that was cut.
        let version = OpenAISecrets(apiKey: "", address: "http://a?api-version=2024-10-21")
        XCTAssertEqual(version.removed(from: "Missing parameter api-version", isCut: false), "Missing parameter api-version")
        XCTAssertEqual(version.removed(from: "Missing parameter api-version", isCut: true), "Missing parameter ...")
        // The longest beginning goes, also when another secret begins as it ends.
        let two = OpenAISecrets(apiKey: "abcdEFGHIJKLMNOP", address: "http://a?t=zzzzabcdQQ")
        XCTAssertEqual(two.removed(from: "x zzzzabcd", isCut: true), "x ...")
        XCTAssertEqual(two.removed(from: "x zzzzabcd", isCut: false), "x zzzz...", "the key's beginning always goes")
    }

    func testASecretBeforeACombiningMarkIsFound() {
        let secrets = OpenAISecrets(apiKey: "sk-0123456789", address: "")
        XCTAssertEqual(secrets.removed(from: "a sk-0123456789\u{301} b", isCut: false), "a ...\u{301} b")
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
                            ("http://api.example.com/v1?key=s3cret", "api.example.com"),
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
            config: ChatTransportConfig(settings: ["baseURL": "https://api.example.com/s3cret/v1?key=s3cret"]),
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
