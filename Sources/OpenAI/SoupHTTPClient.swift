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
        let (pieces, sink) = AsyncThrowingStream<Data, any Error>.makeStream()
        let status = FirstResult<Int>()
        let running = SoupRequest(
            thread: thread, method: request.method, url: request.url, headers: request.headers, body: request.body,
            handlers: SoupRequest.Handlers(
                status: { status.settle(.success($0)) },
                piece: { sink.yield($0) },
                end: { end in
                    let error: (any Error)? = switch end {
                    case .complete:            nil
                    case .canceled:            CancellationError()
                    case .failed(let message): ChatHTTPError(message)
                    }
                    sink.finish(throwing: error)
                    if let error {
                        status.settle(.failure(error))
                    }
                }))
        // Also when nobody reads the answer to its end.
        sink.onTermination = { _ in running.cancel() }
        let code = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                status.wait(continuation)
                running.start()
            }
        } onCancel: {
            // Not left to the thread, so Stop takes effect at once.
            status.settle(.failure(CancellationError()))
            running.cancel()
        }
        return ChatHTTPPieces(status: code, pieces: pieces)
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
