// Sources/OpenAI/HTTPExchangeAnswer.swift
//
// The answer to a request of ChatViewNetwork's, as openai-sse reads it. For Linux and Windows.

#if os(Linux) || os(Windows)

import ChatViewNetwork
import FoundationEssentials
import Synchronization

extension ChatHTTPPieces {
    /// Sends the request, and returns once its status is known.
    static func answer(to request: any HTTPExchange) async throws -> ChatHTTPPieces {
        let running = Running(request)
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
    private let request: any HTTPExchange

    init(_ request: any HTTPExchange) {
        self.request = request
    }

    deinit {
        request.cancel()
    }

    /// Waits for the answer to one call. Only a complete end comes as an answer; the others are thrown.
    func ask(_ call: (any HTTPExchange, @escaping HTTPExchange.Reply) -> Void) async throws -> HTTPAnswer {
        let first = FirstResult<HTTPAnswer>()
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

#endif
