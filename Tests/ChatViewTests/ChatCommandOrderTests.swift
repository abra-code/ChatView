// Tests/ChatViewTests/ChatCommandOrderTests.swift
//
// The transport gets the commands in the order in which the store gives them, and none waits for another to
// be done. Each test runs also with what the sender does on systems that have no task executors.

import Foundation
import XCTest
@_spi(ChatViewHost) @testable import ChatView

/// What reached a transport, in order: a command as its text or name.
private final class CommandLog: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [String] = []
    var lines: [String] { lock.withLock { recorded } }

    func add(_ line: String) {
        lock.withLock { recorded.append(line) }
    }

    func add(_ command: ChatCommand) {
        switch command {
        case .prompt(let text):                   add(text)
        case .cancel:                             add("stop")
        case .permissionResponse(let id, _):      add("answer \(id)")
        default:                                  add("\(command)")
        }
    }

    /// Waits until there are `count` lines, for 5 seconds at the most.
    func wait(for count: Int) async {
        for _ in 0..<5000 where lines.count < count {
            try? await Task.sleep(for: .milliseconds(1))
        }
    }
}

/// Returns from a prompt only when it is stopped, and from start only after a while.
private final class SlowTransport: ChatTransport, @unchecked Sendable {
    let events: AsyncStream<ChatEvent>
    private let continuation: AsyncStream<ChatEvent>.Continuation
    let log = CommandLog()
    let returned = CommandLog()
    private let turn: AsyncStream<Void>
    private let turnEnd: AsyncStream<Void>.Continuation

    init() {
        (events, continuation) = AsyncStream.makeStream()
        (turn, turnEnd) = AsyncStream.makeStream()
    }

    func start() async {
        log.add("start")
        try? await Task.sleep(for: .milliseconds(5))
        returned.add("start")
    }

    func send(_ command: ChatCommand) async {
        log.add(command)
        if case .prompt = command {
            for await _ in turn {}
        }
        returned.add(command)
    }

    func stop() async {
        log.add("end")
        turnEnd.finish()
        continuation.finish()
    }
}

/// Takes the commands on an executor of its own.
private actor ActorTransport: ChatTransport {
    nonisolated let events = AsyncStream<ChatEvent> { $0.finish() }
    nonisolated let log = CommandLog()
    func start() async {}
    func send(_ command: ChatCommand) async { log.add(command) }
    func stop() async {}
}

@MainActor
private final class MainActorTransport: ChatTransport {
    nonisolated let events = AsyncStream<ChatEvent> { $0.finish() }
    nonisolated let log = CommandLog()
    func start() async {}
    func send(_ command: ChatCommand) async { log.add(command) }
    func stop() async {}
}

@MainActor
final class ChatCommandOrderTests: XCTestCase {
    /// Keeps every processor busy while the test runs.
    private func underLoad(_ body: () async -> Void) async {
        let load = (0..<ProcessInfo.processInfo.activeProcessorCount * 2).map { _ in
            Task.detached {
                var value = 1.0
                while !Task.isCancelled {
                    for _ in 0..<10_000 { value = (value + 1).squareRoot() }
                    await Task.yield()
                }
                return value
            }
        }
        await body()
        load.forEach { $0.cancel() }
        for task in load { _ = await task.value }
    }

    func testCommandsBeginInOrder() async {
        let expected = (0..<300).map(String.init)
        let makers: [() -> (any ChatTransport, CommandLog)] = [
            { let it = ActorTransport(); return (it, it.log) },
            { let it = MainActorTransport(); return (it, it.log) },
        ]
        for usesExecutor in [true, false] {
            for make in makers {
                let (transport, log) = make()
                await underLoad {
                    let sender = ChatCommandSender(transport, usesExecutor: usesExecutor)
                    expected.forEach { sender.send(.prompt(text: $0)) }
                    await log.wait(for: expected.count)
                }
                XCTAssertEqual(log.lines, expected, "\(type(of: transport)), executor: \(usesExecutor)")
            }
        }
    }

    func testStopComesRightAfterThePromptItIsToStop() async {
        for usesExecutor in [true, false] {
            await underLoad {
                for _ in 0..<(usesExecutor ? 200 : 20) {
                    let transport = SlowTransport()
                    let sender = ChatCommandSender(transport, usesExecutor: usesExecutor)
                    let run = sender.start {}
                    sender.send(.prompt(text: "hi"))
                    sender.send(.permissionResponse(requestID: "p", optionID: nil))
                    sender.send(.cancel)
                    await transport.log.wait(for: 4)
                    XCTAssertEqual(transport.log.lines, ["start", "hi", "answer p", "stop"], "executor: \(usesExecutor)")
                    XCTAssertFalse(transport.returned.lines.contains("hi"))
                    sender.stop()
                    await run.value
                    await transport.returned.wait(for: 4)
                }
            }
        }
    }

    func testWhatFollowsTheStartRunsAfterItAndIsCanceledWithIt() async {
        for usesExecutor in [true, false] {
            let transport = SlowTransport()
            let sender = ChatCommandSender(transport, usesExecutor: usesExecutor)
            var seen: [String] = []
            let run = sender.start {
                seen = transport.returned.lines
                try? await Task.sleep(for: .seconds(60))
            }
            await transport.returned.wait(for: 1)
            run.cancel()
            await run.value
            XCTAssertEqual(seen, ["start"], "executor: \(usesExecutor)")
        }
    }

    func testTheFirstCommandWaitsForTheStartAndNotForWhatFollowsIt() async {
        for usesExecutor in [true, false] {
            // The best of several, as a busy system can delay any of them.
            var shortest = Duration.seconds(60)
            for _ in 0..<20 {
                let transport = ActorTransport()
                let sender = ChatCommandSender(transport, usesExecutor: usesExecutor)
                let clock = ContinuousClock()
                let begin = clock.now
                let run = sender.start { try? await Task.sleep(for: .seconds(60)) }
                sender.send(.prompt(text: "hi"))
                await transport.log.wait(for: 1)
                shortest = min(shortest, begin.duration(to: clock.now))
                run.cancel()
                await run.value
            }
            XCTAssertLessThan(shortest, ChatCommandSender.longestWait, "executor: \(usesExecutor)")
        }
    }

    func testAPromptAndStopOfTheStoreStayInOrderAndWithTheirTransport() async {
        let name = "order-\(UUID().uuidString)"
        var transports: [SlowTransport] = []
        ChatTransportRegistry.shared.register(name) { _, _ in
            let transport = SlowTransport()
            MainActor.assumeIsolated { transports.append(transport) }
            return transport
        }
        let source = OrderSource()
        source.config = ["protocol": name]
        let logger = SilentLogger()
        let store = ChatStore(config: ChatConfiguration(dictionary: [:], logger: logger), logger: logger, contentSource: source)
        store.start()
        await underLoad {
            for round in 0..<200 {
                store.send("a")
                store.stop()
                store.respondToPermission("p", optionID: nil)
                store.send("b")
                source.config = ["protocol": name, "transport": ["round": round]]
            }
            for transport in transports.dropLast() {
                await transport.log.wait(for: 6)
                XCTAssertEqual(transport.log.lines, ["start", "a", "stop", "answer p", "b", "end"])
            }
        }
        XCTAssertEqual(transports.count, 201)
        store.teardown()
    }

    private struct SilentLogger: ChatLogger {
        func log(_ message: String, _ level: ChatLogLevel) {}
    }
}

@MainActor
private final class OrderSource: ChatContentSource {
    var config: Any? {
        didSet { observer?(config) }
    }
    private var observer: ((Any?) -> Void)?

    func observeChatContent(_ handler: @escaping (Any?) -> Void) -> ChatObservation { ChatObservation {} }
    func observeChatConfig(_ handler: @escaping (Any?) -> Void) -> ChatObservation {
        observer = handler
        handler(config)
        return ChatObservation {}
    }
}
