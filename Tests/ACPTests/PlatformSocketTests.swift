// Tests/ACPTests/PlatformSocketTests.swift
//
// The sockets of Linux (libsoup) and Windows (WinHTTP) against a WebSocket server on the loopback address, alone and under the acp-remote transport.

#if os(Linux) || os(Windows)

import Foundation
import XCTest
@testable import ChatViewACP
@testable import ChatViewNetwork
import ChatView
import ChatViewLoopback

#if os(Linux)
private typealias PlatformSocket = SoupSocket
private typealias PlatformSocketFactory = SoupSocketFactory
private typealias Host = SoupThread
private typealias Live = SoupLive
#else
private typealias PlatformSocket = WinHTTPSocket
private typealias PlatformSocketFactory = WinHTTPSocketFactory
private typealias Host = WinHTTPSession
private typealias Live = WinHTTPLive
#endif

private final class KeepingLogger: ChatLogger, @unchecked Sendable {
    private let lock = NSLock()
    private var kept: [String] = []

    func log(_ message: String, _ level: ChatLogLevel) {
        lock.withLock { kept.append(message) }
    }

    var lines: [String] {
        lock.withLock { kept }
    }
}

/// Records what a socket reports.
private final class Recorder: ACPRemoteSocketDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var received: [String] = []
    private var closes: [String?] = []
    private var isLate = false
    let opened = Signal(), closed = Signal(), gotText = Signal()

    func socketDidOpen() {
        opened.set()
    }

    func socketDidReceiveText(_ text: String) {
        lock.withLock {
            received.append(text)
            isLate = isLate || !closes.isEmpty
        }
        gotText.set()
    }

    func socketDidClose(error: (any Error)?) {
        lock.withLock { closes.append(error.map { "\($0)" }) }
        closed.set()
    }

    var texts: [String] {
        lock.withLock { received }
    }

    /// The reason of the one close. `mayOverlap`: another thread closed while a message was perhaps handed over.
    func reason(mayOverlap: Bool = false, file: StaticString = #filePath, line: UInt = #line) -> String? {
        XCTAssertTrue(closed.wait(), "it must close", file: file, line: line)
        return lock.withLock {
            XCTAssertEqual(closes.count, 1, "closed once", file: file, line: line)
            XCTAssertFalse(isLate && !mayOverlap, "nothing after the close", file: file, line: line)
            return closes.first ?? nil
        }
    }
}

final class PlatformSocketTests: XCTestCase {

    private func options(ping: UInt32 = 30, pong: UInt32 = 60) -> PlatformSocket.Options {
        var options = PlatformSocket.Options(maximumMessageSize: ACPBridgeProtocol.maximumMessageSize)
        options.pingInterval = ping
        #if os(Linux)
        options.pongTimeout = pong
        #endif
        return options
    }

    private func address(_ server: LoopbackServer, _ rest: String = "/acp") throws -> URL {
        try XCTUnwrap(URL(string: "ws://127.0.0.1:\(server.port)\(rest)"))
    }

    /// The threads of libsoup's. WinHTTP has none of its own to count.
    private static func threadCount() -> Int {
        #if os(Windows)
        return 0
        #else
        let tasks = (try? FileManager.default.contentsOfDirectory(atPath: "/proc/self/task")) ?? []
        return tasks.filter { (try? String(contentsOfFile: "/proc/self/task/\($0)/comm", encoding: .utf8)) == "chatview-http\n" }.count
        #endif
    }

    /// Every box, socket and GLib object is released, and no thread is left.
    private func assertNothingIsLeft(file: StaticString = #filePath, line: UInt = #line) async throws {
        for _ in 0..<1000 where Live.count != 0 || Self.threadCount() != 0 {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(Live.count, 0, "released", file: file, line: line)
        XCTAssertEqual(Self.threadCount(), 0, "threads", file: file, line: line)
    }

    // MARK: - Messages

    func testMessagesBothWays() async throws {
        let seen = AsyncStream<String>.makeStream()
        let server = try LoopbackServer { connection in
            guard let head = connection.acceptWebSocket() else { return }
            seen.continuation.yield(head)
            while let frame = connection.readFrame(), frame.opcode == 1 {
                seen.continuation.yield(frame.text)
                connection.writeText("answer to " + frame.text)
            }
        }
        defer { server.stop() }
        do {
            let recorder = Recorder()
            let factory = PlatformSocketFactory(options: options())
            let socket = factory.makeSocket(url: try address(server, "/acp?a=b"), headers: ["Authorization": "Bearer s3cret"], delegate: recorder)
            socket.connect()
            // Before the connection is there: they wait for it, in order.
            socket.sendText("one")
            socket.sendText("two \u{1F600}")
            var lines = seen.stream.makeAsyncIterator()
            let head = await lines.next() ?? ""
            XCTAssertTrue(head.hasPrefix("GET /acp?a=b HTTP/1.1\r\n"), head)
            XCTAssertTrue(head.contains("\r\nAuthorization: Bearer s3cret"), head)
            XCTAssertFalse(head.lowercased().contains("sec-websocket-extensions"), "no compression: \(head)")
            let first = await lines.next(), second = await lines.next()
            XCTAssertEqual([first, second], ["one", "two \u{1F600}"])
            for _ in 0..<500 where recorder.texts.count < 2 {
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            XCTAssertEqual(recorder.texts, ["answer to one", "answer to two \u{1F600}"])
            socket.close()
            XCTAssertNil(recorder.reason())
        }
        try await assertNothingIsLeft()
    }

    func testMessageInSeveralFramesWithAPingBetween() async throws {
        let pong = AsyncStream<LoopbackServer.Connection.Frame?>.makeStream()
        let server = try LoopbackServer { connection in
            guard connection.acceptWebSocket() != nil else { return }
            // Cut in the middle of a character.
            let text = Data("a \u{1F600} b".utf8)
            connection.writeFrame(1, text.prefix(4), isLast: false)
            connection.writeFrame(9, Data("are you there".utf8))
            connection.writeFrame(0, text.dropFirst(4).prefix(1), isLast: false)
            connection.writeFrame(0, Data(text.dropFirst(5)))
            pong.continuation.yield(connection.readFrame())
            _ = connection.waitForWebSocketClose()
        }
        defer { server.stop() }
        do {
            let recorder = Recorder()
            let factory = PlatformSocketFactory(options: options())
            let socket = factory.makeSocket(url: try address(server), headers: [:], delegate: recorder)
            socket.connect()
            var pongs = pong.stream.makeAsyncIterator()
            let answer = await pongs.next() ?? nil
            XCTAssertEqual(answer?.opcode, 10)
            XCTAssertEqual(answer?.text, "are you there")
            XCTAssertTrue(recorder.gotText.wait())
            XCTAssertEqual(recorder.texts, ["a \u{1F600} b"])
            socket.close()
            XCTAssertNil(recorder.reason())
        }
        try await assertNothingIsLeft()
    }

    /// A binary message is text when it is UTF-8, as on Apple platforms. Other bytes do not turn into U+FFFD.
    func testBinaryMessagesThatAreNotUTF8AreDropped() async throws {
        let server = try LoopbackServer { connection in
            guard connection.acceptWebSocket() != nil else { return }
            connection.writeFrame(2, Data([0x7B, 0xFF, 0xFE, 0x7D]))
            connection.writeFrame(2, Data("binary \u{1F600}".utf8))
            connection.writeText("text")
            _ = connection.waitForWebSocketClose()
        }
        defer { server.stop() }
        do {
            let recorder = Recorder()
            let factory = PlatformSocketFactory(options: options())
            let socket = factory.makeSocket(url: try address(server), headers: [:], delegate: recorder)
            socket.connect()
            for _ in 0..<500 where recorder.texts.count < 2 {
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            XCTAssertEqual(recorder.texts, ["binary \u{1F600}", "text"])
            socket.close()
            XCTAssertNil(recorder.reason())
        }
        try await assertNothingIsLeft()
    }

    func testLongestMessagesBothWays() async throws {
        let size = ACPBridgeProtocol.maximumMessageSize
        let sizes = AsyncStream<Int>.makeStream()
        let server = try LoopbackServer { connection in
            guard connection.acceptWebSocket() != nil, let frame = connection.readFrame() else { return }
            let isWhole = frame.payload.first == 0x78 && frame.payload.last == 0x79
            sizes.continuation.yield(isWhole ? frame.payload.count : -1)
            connection.writeFrame(1, frame.payload)
            // One byte more is refused, with the code for it.
            guard connection.readFrame()?.text == "more" else { return }
            connection.writeFrame(1, Data(repeating: 0x61, count: size + 1))
            _ = connection.waitForWebSocketClose()
        }
        defer { server.stop() }
        do {
            let recorder = Recorder()
            let factory = PlatformSocketFactory(options: options())
            let socket = factory.makeSocket(url: try address(server), headers: [:], delegate: recorder)
            socket.connect()
            socket.sendText("x" + String(repeating: "a", count: size - 2) + "y")
            var received = sizes.stream.makeAsyncIterator()
            let count = await received.next()
            XCTAssertEqual(count, size)
            XCTAssertTrue(recorder.gotText.wait())
            XCTAssertEqual(recorder.texts.first?.utf8.count, size)
            socket.sendText("more")
            let reason = recorder.reason()
            print("a message that is too long: \(reason ?? "-")")
            XCTAssertNotNil(reason)
            XCTAssertEqual(recorder.texts.count, 1)
        }
        try await assertNothingIsLeft()
    }

    // MARK: - Ends

    func testCloseByEitherSide() async throws {
        let clientClose = AsyncStream<Data?>.makeStream()
        let server = try LoopbackServer { connection in
            guard let head = connection.acceptWebSocket() else { return }
            if head.hasPrefix("GET /normal") {
                connection.writeFrame(8, Data([0x03, 0xE8]))
            } else if head.hasPrefix("GET /policy") {
                connection.writeFrame(8, Data([0x03, 0xF0]) + Data("s3cret".utf8))
            } else if head.hasPrefix("GET /reset") {
                Thread.sleep(forTimeInterval: 0.05)
                return connection.reset()
            } else if head.hasPrefix("GET /drop") {
                return
            }
            clientClose.continuation.yield(connection.waitForWebSocketClose()?.payload)
        }
        defer { server.stop() }
        do {
            let factory = PlatformSocketFactory(options: options())
            var closes = clientClose.stream.makeAsyncIterator()

            let own = Recorder()
            let socket = factory.makeSocket(url: try address(server, "/own"), headers: [:], delegate: own)
            socket.connect()
            XCTAssertTrue(own.opened.wait())
            DispatchQueue.concurrentPerform(iterations: 8) { _ in socket.close() }
            XCTAssertNil(own.reason())
            socket.sendText("too late")
            let payload = await closes.next()
            XCTAssertEqual(payload, Data([0x03, 0xE9]), "going away")

            #if os(Linux)
            let lost: String? = nil   // libsoup does not tell it from a usual close
            #else
            let lost: String? = "the connection to the server was lost"
            #endif
            for (path, expected) in [("/normal", nil), ("/policy", "the server closed the connection with code 1008"), ("/drop", lost)] {
                let recorder = Recorder()
                let socket = factory.makeSocket(url: try address(server, path), headers: [:], delegate: recorder)
                socket.connect()
                XCTAssertEqual(recorder.reason(), expected, path)
                socket.close()
                XCTAssertEqual(recorder.reason(), expected, path)
            }
            let recorder = Recorder()
            factory.makeSocket(url: try address(server, "/reset"), headers: [:], delegate: recorder).connect()
            XCTAssertNotNil(recorder.reason())
        }
        try await assertNothingIsLeft()
    }

    #if os(Linux)
    func testMissingPongClosesTheConnection() async throws {
        let pings = AsyncStream<Int>.makeStream()
        let server = try LoopbackServer { connection in
            guard let head = connection.acceptWebSocket() else { return }
            var count = 0
            while let frame = connection.readFrame() {
                if frame.opcode == 9 {
                    count += 1
                    if head.hasPrefix("GET /answers") {
                        connection.writeFrame(10, frame.payload)
                        if count == 3 { pings.continuation.yield(count) }
                    }
                }
                // A silent one does not answer the close either.
            }
        }
        defer { server.stop() }
        do {
            let factory = PlatformSocketFactory(options: options(ping: 1, pong: 1))
            let answered = Recorder(), silent = Recorder()
            let good = factory.makeSocket(url: try address(server, "/answers"), headers: [:], delegate: answered)
            good.connect()
            factory.makeSocket(url: try address(server, "/silent"), headers: [:], delegate: silent).connect()
            let start = Date()
            XCTAssertEqual(silent.reason(), "Did not receive keepalive pong within 1 seconds")
            XCTAssertLessThan(Date().timeIntervalSince(start), 4)
            var answers = pings.stream.makeAsyncIterator()
            let count = await answers.next()
            XCTAssertEqual(count, 3)
            XCTAssertFalse(answered.closed.wait(0.1), "an answered ping keeps it open")
            good.close()
        }
        // The server never let go of the silent one, and libsoup must not wait for it.
        try await assertNothingIsLeft()
    }

    #else
    func testAQuietConnectionShowsSignsOfLife() async throws {
        let opcodes = AsyncStream<UInt8?>.makeStream()
        let server = try LoopbackServer { connection in
            guard connection.acceptWebSocket() != nil else { return }
            opcodes.continuation.yield(connection.readFrame()?.opcode)
        }
        defer { server.stop() }
        do {
            let factory = PlatformSocketFactory(options: options(ping: 15))
            let socket = factory.makeSocket(url: try address(server), headers: [:], delegate: Recorder())
            let start = Date()
            socket.connect()
            var received = opcodes.stream.makeAsyncIterator()
            let opcode = await received.next() ?? nil
            XCTAssertEqual(opcode, 10)
            XCTAssertLessThan(Date().timeIntervalSince(start), 25, "WinHTTP's own interval is 30")
        }
        try await assertNothingIsLeft()
    }
    #endif

    /// The 120 seconds of its host are for the upgrade only.
    func testQuietConnectionStaysOpen() async throws {
        let server = try LoopbackServer { connection in
            guard connection.acceptWebSocket() != nil else { return }
            Thread.sleep(forTimeInterval: 3)
            connection.writeText("still here")
            _ = connection.waitForWebSocketClose()
        }
        defer { server.stop() }
        let host = Host(timeout: 1)
        let gotText = Signal(), closed = Signal()
        let handlers = SocketHandlers(opened: {}, text: { _ in gotText.set() }, closed: { _ in closed.set() })
        #if os(Linux)
        let socket = PlatformSocket(thread: host, url: try address(server), headers: [:], options: options(), handlers: handlers)
        #else
        let socket = PlatformSocket(session: host, url: try address(server), headers: [:], options: options(), handlers: handlers)
        #endif
        socket.connect()
        XCTAssertTrue(gotText.wait())
        XCTAssertFalse(closed.wait(0.1))
        host.end()
        XCTAssertTrue(closed.wait(), "the end of its host closes it")
    }

    // MARK: - The upgrade

    func testRefusedUpgrades() async throws {
        let target = try LoopbackServer { _ in }
        defer { target.stop() }
        let cases = [
            ("302 Found\r\nLocation: \(target.base)/acp?key=s3cret", "the server redirects to http://127.0.0.1, which is not followed"),
            ("307 Moved\r\nLocation: wss://user:s3cret@bridge.example/acp?key=s3cret",
             "the server redirects to wss://bridge.example, which is not followed"),
            ("302 Found\r\nLocation: ws://bridge.example%0D%0Afake/acp", "the server redirects to another address, which is not followed"),
            ("401 Unauthorized\r\nWWW-Authenticate: Basic realm=\"x\"", "the server answered with HTTP 401 and not with a WebSocket"),
            ("200 OK", "the server answered with HTTP 200 and not with a WebSocket"),
        ]
        for (answer, expected) in cases {
            let isClosed = Signal()
            let server = try LoopbackServer { connection in
                guard connection.readRequest() != nil else { return }
                connection.write("HTTP/1.1 \(answer)\r\n\r\n")
                // Without end, as long as somebody takes it.
                let end = Date().addingTimeInterval(10)
                while Date() < end {
                    if !connection.write(Data(repeating: 0x61, count: 64 * 1024)) {
                        return isClosed.set()
                    }
                }
            }
            do {
                let recorder = Recorder()
                let factory = PlatformSocketFactory(options: options())
                factory.makeSocket(url: try address(server), headers: ["Authorization": "Bearer s3cret"], delegate: recorder).connect()
                XCTAssertEqual(recorder.reason(), expected)
                XCTAssertTrue(isClosed.wait(5), "the connection must close")
            }
            server.stop()
        }
        XCTAssertEqual(target.connectionCount, 0, "nothing may go to the new address")
        try await assertNothingIsLeft()
    }

    func testCloseWhileTheServerIsSilentInTheUpgrade() async throws {
        let isAsked = Signal(), isClosed = Signal()
        let server = try LoopbackServer { connection in
            guard connection.readRequest() != nil else { return }
            isAsked.set()
            if connection.waitForClose() { isClosed.set() }
        }
        defer { server.stop() }
        do {
            let recorder = Recorder()
            let factory = PlatformSocketFactory(options: options())
            let socket = factory.makeSocket(url: try address(server), headers: [:], delegate: recorder)
            socket.connect()
            socket.sendText("waits")
            XCTAssertTrue(isAsked.wait())
            socket.close()
            XCTAssertTrue(recorder.closed.wait(0.1), "at once")
            XCTAssertNil(recorder.reason())
            XCTAssertTrue(isClosed.wait(5), "the connection must close")
        }
        try await assertNothingIsLeft()
    }

    func testWSSToAPlainServerFails() async throws {
        let server = try LoopbackServer { connection in
            connection.write("HTTP/1.1 400 Bad Request\r\nContent-Length: 0\r\n\r\n")
        }
        defer { server.stop() }
        do {
            let recorder = Recorder()
            let factory = PlatformSocketFactory(options: options())
            factory.makeSocket(url: try XCTUnwrap(URL(string: "wss://127.0.0.1:\(server.port)/acp")), headers: [:],
                               delegate: recorder).connect()
            let reason = recorder.reason()
            if ProcessInfo.processInfo.environment["GIO_USE_TLS"] == "dummy" {
                XCTAssertEqual(reason, "wss needs the package glib-networking, which is not installed")
                XCTAssertEqual(server.connectionCount, 0)
            } else {
                XCTAssertFalse(reason?.contains("glib-networking") ?? true, reason ?? "")
            }
        }
        try await assertNothingIsLeft()
    }

    // MARK: - Lifetimes

    /// Closed at any moment: while it connects, in the upgrade, as the first message arrives. Half by the socket, half
    /// by the end of its host. A double free in the library or here ends the test program.
    func testClosedAtAnyMomentLeavesNothing() async throws {
        let server = try LoopbackServer { connection in
            guard connection.acceptWebSocket() != nil else { return }
            connection.writeText("one")
            _ = connection.waitForWebSocketClose()
        }
        defer { server.stop() }
        let url = try address(server)
        var phases = [0, 0, 0]   // before the connection was open, after it, after the first message
        #if os(Linux)
        let rounds = 3000, longest: UInt64 = 800_000, enough = 100
        #else
        let rounds = 1000, longest: UInt64 = 4_000_000, enough = 20   // the middle phase is short here
        #endif
        for round in 0..<rounds {
            let recorders = (0..<3).map { _ in Recorder() }
            var factory: PlatformSocketFactory? = PlatformSocketFactory(options: options())
            let sockets = recorders.map { factory!.makeSocket(url: url, headers: [:], delegate: $0) }
            for socket in sockets {
                socket.connect()
                socket.sendText("hello")
            }
            let end = DispatchTime.now().uptimeNanoseconds + UInt64.random(in: 0..<longest)
            while DispatchTime.now().uptimeNanoseconds < end {}
            if round % 2 == 0 {
                sockets.forEach { $0.close() }
            }
            factory = nil
            for recorder in recorders {
                XCTAssertNil(recorder.reason(mayOverlap: true))
                phases[recorder.opened.wait(0) ? (recorder.texts.isEmpty ? 1 : 2) : 0] += 1
            }
        }
        print("closed before it was open, after, and after a message: \(phases)")
        XCTAssertFalse(phases.contains { $0 < enough }, "\(phases)")
        try await assertNothingIsLeft()
    }

    /// The other side takes nothing more, with a long message on its way: closing must not wait for it for good.
    func testCloseWithAStuckMessage() async throws {
        let mayEnd = Signal()
        let server = try LoopbackServer { connection in
            guard connection.acceptWebSocket() != nil else { return }
            mayEnd.wait(20)
        }
        defer { server.stop() }
        do {
            let recorder = Recorder()
            let factory = PlatformSocketFactory(options: options())
            let socket = factory.makeSocket(url: try address(server), headers: [:], delegate: recorder)
            socket.connect()
            XCTAssertTrue(recorder.opened.wait())
            socket.sendText(String(repeating: "a", count: ACPBridgeProtocol.maximumMessageSize))
            socket.close()
            XCTAssertNil(recorder.reason())
        }
        try await assertNothingIsLeft()
        mayEnd.set()
    }

    // MARK: - Under the transport

    func testTransportSpeaksToABridge() async throws {
        let server = try LoopbackServer { connection in
            guard connection.acceptWebSocket() != nil else { return }
            while let frame = connection.readFrame(), frame.opcode == 1 {
                guard let message = try? JSONSerialization.jsonObject(with: frame.payload) as? [String: Any],
                      let id = message["id"] as? Int, let method = message["method"] as? String else { continue }
                let result = switch method {
                case "initialize":  #"{"protocolVersion":1,"agentInfo":{"name":"scripted"}}"#
                case "session/new": #"{"sessionId":"s1"}"#
                default:            #"{"turn":1}"#
                }
                connection.writeText(#"{"jsonrpc":"2.0","id":\#(id),"result":\#(result)}"#)
                if method == "session/prompt" {
                    // It drops the connection, and the transport has to come back.
                    return
                }
            }
        }
        defer { server.stop() }
        let logger = KeepingLogger()
        var texts: [String] = []
        do {
            let transport = try ACPRemoteTransport(config: ChatTransportConfig(settings: [
                "url": try address(server).absoluteString, "token": "s3cret"]), logger: logger)
            await transport.start()
            await transport.send(.prompt(text: "hi"))
            var states = 0
            for await event in transport.events {
                texts.append("\(event)")
                if case .connectionStateChanged(.connected) = event {
                    states += 1
                    if states == 2 { break }
                }
            }
            XCTAssertEqual(states, 2, "it must connect again")
            await transport.stop()
        }
        XCTAssertGreaterThanOrEqual(server.connectionCount, 2)
        XCTAssertFalse((texts + logger.lines).contains { $0.contains("s3cret") }, "the token must not show")
        try await assertNothingIsLeft()
    }

    func testTransportShowsWhyItCannotConnect() async throws {
        let server = try LoopbackServer { connection in
            guard connection.readRequest() != nil else { return }
            connection.write("HTTP/1.1 302 Found\r\nLocation: ws://other.example/?token=s3cret\r\nContent-Length: 0\r\n\r\n")
        }
        defer { server.stop() }
        let logger = KeepingLogger()
        do {
            let transport = try ACPRemoteTransport(config: ChatTransportConfig(settings: [
                "url": "ws://user:s3cret@127.0.0.1:\(server.port)/acp?key=s3cret", "token": "s3cret"]), logger: logger)
            await transport.start()
            await transport.stop()
            var errors: [String] = []
            for await case .error(let message, _) in transport.events {
                errors.append(message)
            }
            XCTAssertEqual(errors, ["the server redirects to ws://other.example, which is not followed"])
        }
        XCTAssertFalse(logger.lines.contains { $0.contains("s3cret") }, "\(logger.lines)")
        try await assertNothingIsLeft()
    }
}

#endif
