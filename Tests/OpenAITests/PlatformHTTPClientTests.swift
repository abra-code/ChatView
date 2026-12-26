// Tests/OpenAITests/PlatformHTTPClientTests.swift
//
// The client of each platform (libsoup on Linux, WinHTTP on Windows) against a server on the loopback address: streaming, Stop, failures, redirects, and that nothing
// is left behind.

#if os(Linux) || os(Windows)

import Foundation
import XCTest
@testable import ChatViewNetwork
@testable import ChatViewOpenAI
import ChatView
import ChatViewLoopback
#if os(Windows)
import WinSDK
#endif

#if os(Linux)
private typealias PlatformHTTPClient = SoupHTTPClient
private typealias Live = SoupLive
private typealias Host = SoupThread
#else
private typealias PlatformHTTPClient = WinHTTPClient
private typealias Live = WinHTTPLive
private typealias Host = WinHTTPSession
#endif

private struct NoLogger: ChatLogger {
    func log(_ message: String, _ level: ChatLogLevel) {}
}

final class PlatformHTTPClientTests: XCTestCase {

    private static let headers = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nTransfer-Encoding: chunked\r\n\r\n"

    private func request(_ address: String, body: Data? = nil, headers: [String: String] = [:]) throws -> ChatHTTPRequest {
        ChatHTTPRequest(method: body == nil ? "GET" : "POST", url: try XCTUnwrap(URL(string: address)), headers: headers, body: body)
    }

    /// The message of the ChatHTTPError that `work` throws.
    private func failure(_ work: () async throws -> Void) async -> String? {
        do {
            try await work()
            XCTFail("it must fail")
        } catch let error as ChatHTTPError {
            return error.message
        } catch {
            XCTFail("not a ChatHTTPError: \(error)")
        }
        return nil
    }

    private func isCancellation(_ work: () async throws -> Void) async -> Bool {
        do {
            try await work()
            return false
        } catch {
            return error is CancellationError
        }
    }

    private static func collect(_ response: any ChatHTTPResponse) async throws -> [String] {
        var lines: [String] = []
        for try await line in response.lines() {
            lines.append(line)
        }
        return lines
    }

    /// The threads of a client's own. On Windows they are in a pool.
    private static func threadCount() -> Int {
        #if os(Windows)
        return 0
        #else
        let tasks = (try? FileManager.default.contentsOfDirectory(atPath: "/proc/self/task")) ?? []
        return tasks.filter { (try? String(contentsOfFile: "/proc/self/task/\($0)/comm", encoding: .utf8)) == "chatview-http\n" }.count
        #endif
    }

    /// The files, sockets and such that this process has open.
    private static func descriptorCount() -> Int {
        #if os(Windows)
        var count: DWORD = 0
        return GetProcessHandleCount(GetCurrentProcess(), &count) ? Int(count) : 0
        #else
        return ((try? FileManager.default.contentsOfDirectory(atPath: "/proc/self/fd")) ?? []).count
        #endif
    }

    private func waitUntil(_ what: @autoclosure () -> String, _ isTrue: () -> Bool) async throws {
        for _ in 0..<1000 where !isTrue() {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(isTrue(), what())
    }

    /// Everything is released, and no thread is left.
    private func assertNothingIsLeft() async throws {
        try await waitUntil("released: \(Live.count) left") { Live.count == 0 }
        try await waitUntil("the thread must end") { Self.threadCount() == 0 }
    }

    // MARK: - Answers

    func testRequestArrivesAsWritten() async throws {
        let seen = AsyncStream<(head: String, body: Data)>.makeStream()
        let server = try LoopbackServer { connection in
            guard let request = connection.readRequest() else { return }
            seen.continuation.yield(request)
            connection.write("HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok")
        }
        defer { server.stop() }
        let client = PlatformHTTPClient()
        let body = Data([0x7B, 0x00, 0xFF, 0x7D])
        let sent = try request(server.base + "/v1/chat/completions?a=b%20c", body: body,
                               headers: ["Authorization": "Bearer key", "Content-Type": "application/json", "Accept": "text/event-stream"])
        let response = try await client.send(sent)
        XCTAssertEqual(response.status, 200)
        let answer = await response.read(atMost: 100)
        XCTAssertEqual(answer, Data("ok".utf8))
        var requests = seen.stream.makeAsyncIterator()
        let received = await requests.next()
        let head = try XCTUnwrap(received?.head)
        XCTAssertTrue(head.hasPrefix("POST /v1/chat/completions?a=b%20c HTTP/1.1\r\n"), head)
        for line in ["Authorization: Bearer key", "Content-Type: application/json", "Accept: text/event-stream", "Content-Length: 4"] {
            XCTAssertTrue(head.contains("\r\n" + line), "\(line) in \(head)")
        }
        XCTAssertTrue(head.contains("\r\nUser-Agent: ChatView"), head)
        XCTAssertEqual(received?.body, body)
        client.invalidate()
        try await assertNothingIsLeft()
    }

    func testLinesArriveWhileTheServerStillSends() async throws {
        let gotFirst = Signal()
        let server = try LoopbackServer { connection in
            guard connection.readRequest() != nil else { return }
            connection.write(Self.headers)
            connection.writeChunk(Data("data: one\n".utf8))
            // Only a client that hands over the first line gets the second.
            guard gotFirst.wait() else { return }
            // A character cut between two pieces.
            let text = Data("data: \u{1F600}\n".utf8)
            connection.writeChunk(text.prefix(8))
            Thread.sleep(forTimeInterval: 0.05)
            connection.writeChunk(text.dropFirst(8))
            connection.write("0\r\n\r\n")
        }
        defer { server.stop() }
        let client = PlatformHTTPClient()
        let response = try await client.send(try request(server.base))
        var lines: [String] = []
        for try await line in response.lines() {
            lines.append(line)
            gotFirst.set()
        }
        XCTAssertEqual(lines, ["data: one", "data: \u{1F600}"])
        client.invalidate()
        try await assertNothingIsLeft()
    }

    func testErrorStatusHasItsBody() async throws {
        let server = try LoopbackServer { connection in
            guard connection.readRequest() != nil else { return }
            connection.write("HTTP/1.1 401 Unauthorized\r\nWWW-Authenticate: Basic realm=\"x\"\r\nContent-Length: 34\r\n\r\n"
                             + #"{"error":{"message":"wrong key"}} "#)
        }
        defer { server.stop() }
        let client = PlatformHTTPClient()
        let response = try await client.send(try request(server.base))
        XCTAssertEqual(response.status, 401)
        let body = await response.read(atMost: 8192)
        XCTAssertEqual(OpenAIChatTransport.errorText(from: body, status: response.status), "openai-sse HTTP 401: wrong key")
        client.invalidate()
        try await assertNothingIsLeft()
    }

    func testTwoRequestsUseOneConnection() async throws {
        let server = try LoopbackServer { connection in
            while connection.readRequest() != nil {
                connection.write("HTTP/1.1 200 OK\r\nContent-Length: 3\r\n\r\nabc")
            }
        }
        defer { server.stop() }
        let client = PlatformHTTPClient()
        for _ in 0..<2 {
            let lines = try await Self.collect(try await client.send(try request(server.base)))
            XCTAssertEqual(lines, ["abc"])
        }
        XCTAssertEqual(server.connectionCount, 1)
        client.invalidate()
        try await assertNothingIsLeft()
    }

    // MARK: - Stop

    func testCancelWhileTheServerIsSilentBeforeTheStatus() async throws {
        let isAsked = Signal(), isClosed = Signal()
        let server = try LoopbackServer { connection in
            guard connection.readRequest() != nil else { return }
            isAsked.set()
            if connection.waitForClose() { isClosed.set() }
        }
        defer { server.stop() }
        let client = PlatformHTTPClient()
        let sent = try request(server.base)
        let task = Task { _ = try await client.send(sent) }
        XCTAssertTrue(isAsked.wait())
        let start = Date()
        task.cancel()
        let canceled = await isCancellation { try await task.value }
        XCTAssertTrue(canceled)
        XCTAssertLessThan(Date().timeIntervalSince(start), 1)
        XCTAssertTrue(isClosed.wait(), "the connection must close")
        client.invalidate()
        try await assertNothingIsLeft()
    }

    func testStopWhileTheServerIsSilentInTheAnswer() async throws {
        let isClosed = Signal()
        let server = try LoopbackServer { connection in
            guard connection.readRequest() != nil else { return }
            connection.write(Self.headers)
            connection.writeChunk(Data("data: {\"choices\":[{\"delta\":{\"content\":\"partial\"}}]}\n\n".utf8))
            if connection.waitForClose() { isClosed.set() }
        }
        defer { server.stop() }
        let transport = try OpenAIChatTransport(config: ChatTransportConfig(settings: ["baseURL": server.base, "model": "m"]),
                                                logger: NoLogger())
        await transport.send(.prompt(text: "hi"))
        var text = "", reason: String?
        for await event in transport.events {
            if case .messageDelta(_, let delta) = event {
                text += delta
                await transport.send(.cancel)
            }
            if case .messageEnd(_, let stopReason) = event {
                reason = stopReason
                break
            }
        }
        XCTAssertEqual(text, "partial")
        XCTAssertEqual(reason, "cancelled")
        XCTAssertTrue(isClosed.wait(), "the connection must close")
        await transport.stop()
        try await assertNothingIsLeft()
    }

    func testInvalidateCancelsWhatRuns() async throws {
        let isAsked = Signal()
        let server = try LoopbackServer { connection in
            guard let asked = connection.readRequest() else { return }
            if asked.head.hasPrefix("GET /stream") {
                connection.write(Self.headers)
                connection.writeChunk(Data("one\n".utf8))
            } else {
                isAsked.set()
            }
            _ = connection.waitForClose()
        }
        defer { server.stop() }
        let client = PlatformHTTPClient()
        let stream = try request(server.base + "/stream")
        let isStreaming = Signal()
        let silent = try request(server.base + "/silent")
        let waiting = Task { _ = try await client.send(silent) }
        let reading = Task.detached {
            let answer = try await client.send(stream)
            isStreaming.set()
            return try await Self.collect(answer)
        }
        XCTAssertTrue(isAsked.wait())
        XCTAssertTrue(isStreaming.wait())
        client.invalidate()
        client.invalidate()
        let waitingCanceled = await isCancellation { try await waiting.value }
        let readingCanceled = await isCancellation { _ = try await reading.value }
        let laterCanceled = await isCancellation { _ = try await client.send(silent) }
        XCTAssertTrue(waitingCanceled)
        XCTAssertTrue(readingCanceled, "a cut answer must not pass for a whole one")
        XCTAssertTrue(laterCanceled)
        try await assertNothingIsLeft()
    }

    func testDroppedClientAndUnreadAnswerLeaveNothing() async throws {
        let isClosed = Signal()
        let server = try LoopbackServer { connection in
            guard connection.readRequest() != nil else { return }
            connection.write(Self.headers)
            if connection.waitForClose() { isClosed.set() }
        }
        defer { server.stop() }
        do {
            let client = PlatformHTTPClient()
            _ = try await client.send(try request(server.base))
            XCTAssertTrue(isClosed.wait(), "an answer nobody reads must close its connection")
        }
        try await assertNothingIsLeft()
    }

    // MARK: - The reader's pace

    func testSlowReaderSlowsTheServer() async throws {
        let line = Data(repeating: 0x61, count: 64 * 1024 - 1) + Data("\n".utf8)
        let taken = AsyncStream<Int>.makeStream()
        let server = try LoopbackServer { connection in
            guard connection.readRequest() != nil else { return }
            connection.write("HTTP/1.1 200 OK\r\n\r\nfirst\n")
            taken.continuation.yield(connection.writeUntilStuck(line))
            _ = connection.waitForClose()
        }
        defer { server.stop() }
        let client = PlatformHTTPClient(timeout: 1)
        var amount = 0
        // In a scope of its own, since the answer lives as long as somebody can read it.
        do {
            var lines = try await client.send(try request(server.base)).lines().makeAsyncIterator()
            let first = try await lines.next()
            XCTAssertEqual(first, "first")
            var amounts = taken.stream.makeAsyncIterator()
            amount = await amounts.next() ?? 0
            // The pause was longer than the timeout, which counts only while something is awaited from the server.
            let second = try await lines.next()
            XCTAssertNotNil(second)
        }
        client.invalidate()
        try await assertNothingIsLeft()
        print("a slow reader: the server sent \(amount / 1024) KB")
        XCTAssertLessThan(amount, 32 * 1024 * 1024)
    }

    // WinHTTP does not ask for a compressed answer, so none comes.
    #if os(Linux)
    /// 32 KB of gzip that grow to 32 MB. The reader gets it in pieces, and memory holds one of them.
    func testCompressedAnswerIsReadInPieces() async throws {
        let packed = try gzip(Data("first\n".utf8) + Data(repeating: 0x61, count: 32 * 1024 * 1024))
        XCTAssertLessThan(packed.count, 64 * 1024)
        let server = try LoopbackServer { connection in
            guard connection.readRequest() != nil else { return }
            connection.write("HTTP/1.1 200 OK\r\nContent-Encoding: gzip\r\nContent-Length: \(packed.count)\r\n\r\n")
            connection.write(packed)
        }
        defer { server.stop() }
        let client = PlatformHTTPClient()
        let response = try await client.send(try request(server.base))
        let pieces = try XCTUnwrap(response as? ChatHTTPPieces)
        var total = 0, largest = 0
        for try await piece in pieces.pieces {
            total += piece.count
            largest = max(largest, piece.count)
        }
        XCTAssertEqual(total, 32 * 1024 * 1024 + 6)
        XCTAssertLessThanOrEqual(largest, 64 * 1024)
        client.invalidate()
        try await assertNothingIsLeft()
    }

    private func gzip(_ data: Data) throws -> Data {
        let process = Process(), input = Pipe(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/gzip")
        process.arguments = ["-9", "-c"]
        process.standardInput = input
        process.standardOutput = output
        try process.run()
        let writer = Thread {
            input.fileHandleForWriting.write(data)
            try? input.fileHandleForWriting.close()
        }
        writer.start()
        let packed = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return packed
    }
    #endif

    func testStopBetweenTwoReads() async throws {
        let isClosed = Signal()
        let server = try LoopbackServer { connection in
            guard connection.readRequest() != nil else { return }
            connection.write(Self.headers)
            connection.writeChunk(Data("one\n".utf8))
            if connection.waitForClose() { isClosed.set() }
        }
        defer { server.stop() }
        let client = PlatformHTTPClient()
        let sent = try request(server.base)
        let hasLine = Signal(), mayGoOn = Signal()
        let task = Task.detached {
            var lines = try await client.send(sent).lines().makeAsyncIterator()
            _ = try await lines.next()
            hasLine.set()
            mayGoOn.wait()
            _ = try await lines.next()
        }
        XCTAssertTrue(hasLine.wait())
        // Nothing is asked of the server now, and the connection has to close all the same.
        client.invalidate()
        XCTAssertTrue(isClosed.wait(5), "the connection must close")
        mayGoOn.set()
        let canceled = await isCancellation { try await task.value }
        XCTAssertTrue(canceled)
        try await assertNothingIsLeft()
    }

    // MARK: - This machine

    /// box-test.sh runs this with a proxy that does not exist as well.
    func testThisMachineIsReachedByEachOfItsNames() async throws {
        let server = try LoopbackServer { connection in
            guard connection.readRequest() != nil else { return }
            connection.write("HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok")
        }
        defer { server.stop() }
        let client = PlatformHTTPClient()
        var hosts = ["127.0.0.1", "localhost", "LOCALHOST", "localhost."]
        #if os(Linux)
        // WinHTTP does not connect to an IPv4 address that is written as IPv6.
        hosts += ["[::ffff:127.0.0.1]", "[::ffff:7f00:1]"]
        #endif
        for host in hosts {
            do {
                let lines = try await Self.collect(try await client.send(try request("http://\(host):\(server.port)/")))
                XCTAssertEqual(lines, ["ok"], host)
            } catch {
                XCTFail("\(host): \(error)")
            }
        }
        client.invalidate()
        try await assertNothingIsLeft()
    }

    func testAnAddressWithARootDotIsNotThisMachine() {
        for host in ["127.0.0.1", "::1", "::ffff:127.0.0.1", "localhost.", "a.localhost."] {
            XCTAssertTrue(Host.isThisMachine(host), host)
        }
        // The system looks these up as names.
        for host in ["127.0.0.1.", "::1.", "10.0.0.1.", "localhost..", "."] {
            XCTAssertFalse(Host.isThisMachine(host), host)
        }
    }

    // MARK: - Failures

    func testDroppedConnectionIsAnError() async throws {
        let answers: [(name: String, text: String, isReset: Bool)] = [
            ("before the status", "", false),
            ("in the headers", "HTTP/1.1 200 OK\r\nContent-", false),
            ("before the declared length", "HTTP/1.1 200 OK\r\nContent-Length: 100\r\n\r\ndata: one\n", false),
            ("between chunks", Self.headers + "a\r\ndata: one\n\r\n", false),
            ("inside a chunk", Self.headers + "64\r\ndata: one\n", false),
            ("with a reset", Self.headers + "a\r\ndata: one\n\r\n", true),
        ]
        for answer in answers {
            let isRead = Signal()
            let server = try LoopbackServer { connection in
                guard connection.readRequest() != nil else { return }
                connection.write(answer.text)
                if answer.isReset {
                    isRead.wait()
                    connection.reset()
                }
            }
            let client = PlatformHTTPClient()
            var lines: [String] = []
            let message = await failure {
                for try await line in try await client.send(try request(server.base)).lines() {
                    lines.append(line)
                    isRead.set()
                }
            }
            XCTAssertFalse(message?.isEmpty ?? true, answer.name)
            XCTAssertEqual(lines, answer.text.contains("data: one") ? ["data: one"] : [], answer.name)
            print("dropped \(answer.name): \(message ?? "-")")
            client.invalidate()
            server.stop()
        }
        try await assertNothingIsLeft()
    }

    func testRefusedConnectionAndTimeout() async throws {
        let closed = try LoopbackServer { _ in }
        closed.stop()
        // Windows tries again a few times before it says so.
        let patient = PlatformHTTPClient(timeout: 20)
        let refused = await failure { _ = try await patient.send(try request(closed.base)) }
        XCTAssertTrue(refused?.contains("refused") ?? false, refused ?? "")
        patient.invalidate()

        let client = PlatformHTTPClient(timeout: 1)
        let silent = try LoopbackServer { connection in
            guard let asked = connection.readRequest() else { return }
            if asked.head.hasPrefix("GET /started") {
                connection.write(Self.headers)
            }
            _ = connection.waitForClose()
        }
        defer { silent.stop() }
        let before = await failure { _ = try await client.send(try request(silent.base)) }
        XCTAssertEqual(before, "the server did not answer in time")
        let during = await failure { _ = try await Self.collect(try await client.send(try request(silent.base + "/started"))) }
        XCTAssertEqual(during, "the server did not answer in time")
        client.invalidate()
        try await assertNothingIsLeft()
    }

    func testUnusableRequestsAreRefused() async throws {
        let client = PlatformHTTPClient()
        // libsoup would write the decoded host into the Host header, line break and all.
        for address in ["file:///etc/passwd", "ftp://example.com/", "nothing", "http:///path", "http://a%0D%0AX-Other%3A%201.example/",
                        "http://a%00b.example/", "http://127.0.0.1:0/"] {
            let message = await failure { _ = try await client.send(try request(address)) }
            XCTAssertEqual(message, "the address cannot be used for a request", address)
        }
        for value in ["key\r\nX-Other: 1", "key\n", "a\0b"] {
            let message = await failure {
                _ = try await client.send(try request("http://127.0.0.1:1/", headers: ["Authorization": value]))
            }
            XCTAssertEqual(message, "the Authorization header has a line break in it")
        }
        #if os(Windows)
        for value in ["\u{201C}key\u{201D}", "caf\u{E9}"] {
            let message = await failure {
                _ = try await client.send(try request("http://127.0.0.1:1/", headers: ["Authorization": value]))
            }
            XCTAssertEqual(message, "the Authorization header has a character that cannot be sent")
        }
        #endif
        client.invalidate()
        try await assertNothingIsLeft()
    }

    // MARK: - Redirects

    func testRedirectIsRefusedAndItsBodyNotRead() async throws {
        let target = try LoopbackServer { _ in }
        defer { target.stop() }
        let cases: [(location: String?, text: String)] = [
            ("https://user:s3cret@api.example.com:8443/v1?key=s3cret#s3cret", "the server redirects to https://api.example.com, which is not followed"),
            ("/elsewhere?key=s3cret", "the server redirects to http://127.0.0.1, which is not followed"),
            ("//[2001:db8::1]/v1", "the server redirects to http://[2001:db8::1], which is not followed"),
            ("\(target.base)/v1", "the server redirects to http://127.0.0.1, which is not followed"),
            (nil, "the server redirects to another address, which is not followed"),
            // A host that would put a line break or a direction mark in the text is not named.
            ("https://api.example.com%0D%0Afake/v1", "the server redirects to another address, which is not followed"),
            ("https://a%E2%80%AEb.example/v1", "the server redirects to another address, which is not followed"),
        ]
        for status in [301, 302, 303, 307, 308] {
            for (location, text) in cases {
                let isClosed = Signal()
                let server = try LoopbackServer { connection in
                    guard connection.readRequest() != nil else { return }
                    connection.write("HTTP/1.1 \(status) Moved\r\n" + (location.map { "Location: \($0)\r\n" } ?? "") + "\r\n")
                    // Without end, as long as somebody takes it.
                    let piece = Data(repeating: 0x61, count: 64 * 1024)
                    let end = Date().addingTimeInterval(10)
                    while Date() < end {
                        if !connection.write(piece) {
                            return isClosed.set()
                        }
                    }
                }
                let client = PlatformHTTPClient()
                let sent = try request(server.base, body: Data("{}".utf8), headers: ["Authorization": "Bearer s3cret"])
                let message = await failure { _ = try await client.send(sent) }
                XCTAssertEqual(message, text)
                XCTAssertTrue(isClosed.wait(5), "the connection must close")
                client.invalidate()
                server.stop()
            }
        }
        XCTAssertEqual(target.connectionCount, 0, "nothing may go to the new address")
        try await assertNothingIsLeft()
    }

    // MARK: - TLS

    func testHTTPSToAPlainServerFails() async throws {
        let server = try LoopbackServer { connection in
            connection.write("HTTP/1.1 400 Bad Request\r\nContent-Length: 0\r\n\r\n")
        }
        defer { server.stop() }
        let client = PlatformHTTPClient()
        let message = await failure {
            _ = try await client.send(try request("https://127.0.0.1:\(server.port)/", headers: ["Authorization": "Bearer key"]))
        }
        // GIO_USE_TLS=dummy is GLib's way to run without a TLS library.
        if ProcessInfo.processInfo.environment["GIO_USE_TLS"] == "dummy" {
            XCTAssertEqual(message, "https needs the package glib-networking, which is not installed")
            XCTAssertEqual(server.connectionCount, 0)
        } else {
            XCTAssertFalse(message?.isEmpty ?? true)
            XCTAssertFalse(message?.contains("glib-networking") ?? true, message ?? "")
        }
        print("https to a plain server: \(message ?? "-")")
        client.invalidate()
        try await assertNothingIsLeft()
    }

    // MARK: - Lifetimes

    func testAThousandRequestsLeaveNothing() async throws {
        let server = try LoopbackServer { connection in
            while let asked = connection.readRequest() {
                if asked.head.hasPrefix("GET /silent") {
                    _ = connection.waitForClose()
                    return
                }
                connection.write(Self.headers)
                connection.writeChunk(Data(repeating: 0x61, count: 10_000))
                connection.writeChunk(Data("\nlast\n".utf8))
                connection.write("0\r\n\r\n")
            }
        }
        defer { server.stop() }
        let client = PlatformHTTPClient()
        var descriptors = 0, live = 0
        for index in 0..<1000 {
            let sent = try request(server.base + (index % 4 == 3 ? "/silent" : "/"))
            switch index % 4 {
            case 0, 1:   // read to the end
                let lines = try await Self.collect(try await client.send(sent))
                XCTAssertEqual(lines.last, "last")
            case 2:      // given up after one line
                for try await _ in try await client.send(sent).lines() { break }
            default:     // canceled at any moment
                let task = Task { _ = try await client.send(sent) }
                try await Task.sleep(nanoseconds: UInt64.random(in: 0..<1_000_000))
                task.cancel()
                let canceled = await isCancellation { try await task.value }
                XCTAssertTrue(canceled)
            }
            if index == 99 {
                try await waitUntil("settled") { Live.count == 1 }
                (descriptors, live) = (Self.descriptorCount(), Live.count)
            }
        }
        // Only the session is left.
        try await waitUntil("\(Live.count) left, \(live) after 100") { Live.count == 1 }
        #if os(Windows)
        let others = 50   // the system's thread pool opens a few; one for each request of a kind would be 225
        #else
        let others = 5
        #endif
        XCTAssertLessThanOrEqual(Self.descriptorCount(), descriptors + others)
        #if os(Linux)
        XCTAssertEqual(Self.threadCount(), 1)
        #endif
        client.invalidate()
        try await assertNothingIsLeft()
    }

    /// Many rounds, since libsoup before 3.6.6 frees memory twice when a cancel comes at one short moment; see
    /// SoupRequest.abort().
    func testClientsEndedAtAnyMomentLeaveNothing() async throws {
        let server = try LoopbackServer { connection in
            guard connection.readRequest() != nil else { return }
            connection.write(Self.headers)
            connection.writeChunk(Data("one\n".utf8))
            _ = connection.waitForClose()
        }
        defer { server.stop() }
        let sent = try request(server.base)
        #if os(Linux)
        let rounds = 3000
        #else
        let rounds = 1000
        #endif
        for _ in 0..<rounds {
            let client = PlatformHTTPClient()
            let tasks = (0..<4).map { _ in Task { try await Self.collect(try await client.send(sent)) } }
            try await Task.sleep(nanoseconds: UInt64.random(in: 0..<2_000_000))
            tasks[0].cancel()
            client.invalidate()
            for task in tasks {
                let canceled = await isCancellation { _ = try await task.value }
                XCTAssertTrue(canceled)
            }
        }
        try await assertNothingIsLeft()
    }
}

#endif
