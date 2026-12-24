// Sources/OpenAI/SoupHTTPClient.swift
//
// ChatHTTPClient with libsoup, for Linux. Redirects are refused: following one could hand the API key and the
// conversation to another server.

#if os(Linux)

import ChatView
import ChatViewNetwork
import FoundationEssentials
import Synchronization

/// Its thread starts with the first request and ends with `invalidate()`, or with the client. A request that still
/// runs is canceled then.
final class SoupHTTPClient: ChatHTTPClient {

    private let thread: SoupThread

    /// `timeout`: how long the server may stay silent, in seconds.
    init(timeout: UInt32 = 120) {
        thread = SoupThread(timeout: timeout)
    }

    deinit {
        thread.end()
    }

    func invalidate() {
        thread.end()
    }

    func send(_ request: ChatHTTPRequest) async throws -> any ChatHTTPResponse {
        let running = Running(SoupRequest(thread: thread, method: request.method, url: request.url,
                                          headers: request.headers, body: request.body))
        guard case .status(let status) = try await running.ask({ $0.start($1) }) else {
            throw ChatHTTPError("the server sent no status")
        }
        // The next piece is read when the reader asks for it.
        return ChatHTTPPieces(status: status, pieces: AsyncThrowingStream {
            if case .piece(let piece) = try await running.ask({ $0.read($1) }) {
                return piece
            }
            return nil
        })
    }
}

/// A request for as long as somebody can still read its answer. It is canceled with the last reference.
private final class Running: Sendable {
    private let request: SoupRequest

    init(_ request: SoupRequest) {
        self.request = request
    }

    deinit {
        request.cancel()
    }

    /// Waits for the answer to one call. Only a complete end comes as an answer; the others are thrown.
    func ask(_ call: (SoupRequest, @escaping SoupRequest.Reply) -> Void) async throws -> SoupRequest.Answer {
        let first = FirstResult<SoupRequest.Answer>()
        let answer = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                first.wait(continuation)
                call(request) { first.settle(.success($0)) }
            }
        } onCancel: {
            // Not left to the thread, so Stop takes effect at once.
            first.settle(.failure(CancellationError()))
            request.cancel()
        }
        switch answer {
        case .end(.canceled):            throw CancellationError()
        case .end(.failed(let message)): throw ChatHTTPError(message)
        case .end(.complete), .status, .piece: return answer
        }
    }
}

/// The first of several results, for one waiting task.
private final class FirstResult<Value: Sendable>: Sendable {
    private enum State {
        case empty
        case waiting(CheckedContinuation<Value, any Error>)
        case early(Result<Value, any Error>)
        case done
    }

    private let state = Mutex(State.empty)

    func wait(_ continuation: CheckedContinuation<Value, any Error>) {
        let early: Result<Value, any Error>? = state.withLock { state in
            if case .early(let result) = state {
                state = .done
                return result
            }
            state = .waiting(continuation)
            return nil
        }
        if let early {
            continuation.resume(with: early)
        }
    }

    func settle(_ result: Result<Value, any Error>) {
        let waiting: CheckedContinuation<Value, any Error>? = state.withLock { state in
            switch state {
            case .empty:
                state = .early(result)
                return nil
            case .waiting(let continuation):
                state = .done
                return continuation
            case .early, .done:
                return nil
            }
        }
        waiting?.resume(with: result)
    }
}

extension OpenAIChatTransport {
    /// With libsoup.
    convenience init(config: ChatTransportConfig, logger: any ChatLogger) throws {
        try self.init(config: config, logger: logger, client: SoupHTTPClient())
    }
}

#endif
