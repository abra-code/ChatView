// Sources/ChatView/ChatCommandSender.swift
//
// Gives one transport what the store asks of it, in the order in which the store asks.
//
// `ChatTransport.send` is async, and a transport may return from it only at the end of its turn. So the next
// command cannot wait for the one before it to return: Stop would come after the turn that it is to stop.
// What holds here instead: a call begins when the code of the one before it has got to its first suspension.
// From there on they run side by side.
//
// A plain Task for each call does not give that. An async function that belongs to no actor starts on the
// shared thread pool, on any thread, wherever it is called from. `Task.immediate` does not change it either.
//
// Where the system has task executors, each call gets one that puts its beginning on a serial queue. Older
// systems (macOS 14, iOS 17) cannot say when a call has begun. There the next call waits until the one before
// it has returned, but no longer than `longestWait`.

import Dispatch
import Foundation

@MainActor
final class ChatCommandSender {
    private let transport: any ChatTransport
    private let usesExecutor: Bool

    // With executors.
    private let beginnings = DispatchQueue(label: "ChatView.commands", qos: .userInitiated)

    // Without.
    static let longestWait: Duration = .milliseconds(50)
    private var waiting: [@Sendable () async -> Void] = []
    private var current = 0          // the number of the call that the next one waits for
    private var isBusy = false

    /// `usesExecutor` is for tests: false gives what older systems do.
    init(_ transport: any ChatTransport, usesExecutor: Bool = true) {
        self.transport = transport
        self.usesExecutor = usesExecutor
    }

    /// Starts the transport, then runs `next`. To be called before any other call, and once.
    func start(then next: @escaping @MainActor @Sendable () async -> Void) -> Task<Void, Never> {
        let transport = transport
        return begin({ await transport.start() }, then: next)
    }

    func send(_ command: ChatCommand) {
        let transport = transport
        add { await transport.send(command) }
    }

    /// Stops the transport. The commands that were given before still begin first.
    func stop() {
        let transport = transport
        add { await transport.stop() }
    }

    private func add(_ call: @escaping @Sendable () async -> Void) {
        if isBusy {
            waiting.append(call)
        } else {
            _ = begin(call)
        }
    }

    /// `next` belongs to the task, but no other call waits for it.
    private func begin(
        _ call: @escaping @Sendable () async -> Void, then next: (@MainActor @Sendable () async -> Void)? = nil
    ) -> Task<Void, Never> {
        if usesExecutor, #available(macOS 15, iOS 18, visionOS 2, tvOS 18, watchOS 11, *) {
            // Detached, as this is on the main actor: the task would begin there and only then change over.
            return Task.detached(executorPreference: BeginningInOrder(queue: beginnings), priority: .userInitiated) {
                await call()
                await next?()
            }
        }
        isBusy = true
        current += 1
        let number = current
        let longestWait = Self.longestWait
        return Task.detached(priority: .userInitiated) {
            // From here, and not from when the call was given: a busy system may take longer to run this.
            let limit = Task {
                try? await Task.sleep(for: longestWait)
                await self.beginNext(after: number)
            }
            await call()
            limit.cancel()
            await self.beginNext(after: number)
            await next?()
        }
    }

    private func beginNext(after number: Int) {
        guard number == current, isBusy else { return }   // the other one was first
        isBusy = false
        if !waiting.isEmpty {
            _ = begin(waiting.removeFirst())
        }
    }
}

/// Runs the beginning of one task on a serial queue, and what follows its first suspension on the shared threads,
/// where it cannot hold up the beginning of others.
@available(macOS 15, iOS 18, visionOS 2, tvOS 18, watchOS 11, *)
private final class BeginningInOrder: TaskExecutor {
    private let queue: DispatchQueue
    /// Set by the first call, which comes before the task runs, and so before any other.
    nonisolated(unsafe) private var hasBegun = false

    init(queue: DispatchQueue) {
        self.queue = queue
    }

    func enqueue(_ job: consuming ExecutorJob) {
        let job = UnownedJob(job)
        let target = hasBegun ? DispatchQueue.global(qos: .userInitiated) : queue
        if !hasBegun { hasBegun = true }
        target.async {
            job.runSynchronously(on: self.asUnownedTaskExecutor())
        }
    }
}
