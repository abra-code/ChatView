// Sources/OpenAI/ChatHTTPClient.swift
//
// What the openai-sse transport needs from an HTTP library: one request, its status, and an answer that is read as it
// arrives. Each platform's library stands behind it, and the tests can put a scripted one there.

#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif

package struct ChatHTTPRequest: Sendable {
    package var method: String
    package var url: URL
    package var headers: [String: String]
    package var body: Data?
}

package protocol ChatHTTPClient: Sendable {
    /// Returns once the status is known. Canceling the calling task ends the request, also while the answer is read,
    /// and always arrives as CancellationError. Any other failure is a ChatHTTPError.
    func send(_ request: ChatHTTPRequest) async throws -> any ChatHTTPResponse
    /// Cancels what still runs. The client is not used again.
    func invalidate()
}

/// An answer, to be read once, as lines or as a whole.
package protocol ChatHTTPResponse: Sendable {
    var status: Int { get }
    /// The lines as they arrive. Empty ones can be missing.
    func lines() -> ChatHTTPLines
    /// The first `limit` bytes, or as many as arrived before the end or a failure.
    func read(atMost limit: Int) async -> Data
}

/// A failed request, with a sentence for people.
package struct ChatHTTPError: Error, CustomStringConvertible {
    package let message: String

    package init(_ message: String) {
        self.message = message
    }

    package var description: String {
        message
    }
}

package struct ChatHTTPLines: AsyncSequence {
    package typealias Element = String

    /// Makes the function that returns the next line, or nil at the end.
    let makeReader: () -> () async throws -> String?

    package struct AsyncIterator: AsyncIteratorProtocol {
        let nextLine: () async throws -> String?

        package mutating func next() async throws -> String? {
            try await nextLine()
        }
    }

    package func makeAsyncIterator() -> AsyncIterator {
        AsyncIterator(nextLine: makeReader())
    }
}

/// An answer from a library that hands over pieces of bytes. The library stops the request when
/// the stream ends early, and reads no further ahead than a small, fixed amount.
package struct ChatHTTPPieces: ChatHTTPResponse {
    package let status: Int
    let pieces: AsyncThrowingStream<Data, any Error>

    package init(status: Int, pieces: AsyncThrowingStream<Data, any Error>) {
        self.status = status
        self.pieces = pieces
    }

    package func lines() -> ChatHTTPLines {
        ChatHTTPLines {
            var iterator = pieces.makeAsyncIterator()
            var splitter = ChatLineSplitter()
            var ready: ArraySlice<String> = []
            var isAtEnd = false
            return {
                while ready.isEmpty, !isAtEnd {
                    if let piece = try await iterator.next() {
                        ready = try splitter.add(piece)[...]
                    } else {
                        // A canceled task gets nil from the stream too, and half an answer must not pass for a whole one.
                        try Task.checkCancellation()
                        isAtEnd = true
                        ready = splitter.finish().map { [$0] } ?? []
                    }
                }
                return ready.popFirst()
            }
        }
    }

    package func read(atMost limit: Int) async -> Data {
        var collected = Data()
        do {
            for try await piece in pieces {
                collected.append(piece.prefix(limit - collected.count))
                if collected.count >= limit {
                    break
                }
            }
        } catch {
            // What arrived before the failure is the answer.
        }
        return collected
    }
}

/// Cuts pieces of UTF-8 text into lines, at LF, CR LF or CR, as server-sent events do. It works on bytes, since a
/// character can be cut between two pieces, and holds back a line until its end is there. It leaves empty lines out.
struct ChatLineSplitter {
    static let maximumLineSize = 16 * 1024 * 1024

    private let maximumLineSize: Int
    private var line: [UInt8] = []

    init(maximumLineSize: Int = Self.maximumLineSize) {
        self.maximumLineSize = maximumLineSize
    }

    mutating func add(_ piece: Data) throws -> [String] {
        var lines: [String] = []
        var rest = piece[...]
        // A CR LF counts as two ends with an empty line between them, which is left out.
        while let end = rest.firstIndex(where: { $0 == 0x0A || $0 == 0x0D }) {
            try append(rest[..<end])
            if let text = finish() {
                lines.append(text)
            }
            rest = rest[(end + 1)...]
        }
        try append(rest)
        return lines
    }

    /// The same for one byte: the line it ends, if any.
    mutating func add(_ byte: UInt8) throws -> String? {
        if byte == 0x0A || byte == 0x0D {
            return finish()
        }
        guard line.count < maximumLineSize else {
            throw tooLong
        }
        line.append(byte)
        return nil
    }

    /// The last line, when the text does not end with a line end.
    mutating func finish() -> String? {
        guard !line.isEmpty else {
            return nil
        }
        defer { line.removeAll(keepingCapacity: true) }
        return String(decoding: line, as: UTF8.self)
    }

    private mutating func append(_ bytes: Data) throws {
        guard line.count + bytes.count <= maximumLineSize else {
            throw tooLong
        }
        line.append(contentsOf: bytes)
    }

    private var tooLong: ChatHTTPError {
        ChatHTTPError("the answer has a line longer than \(maximumLineSize / (1024 * 1024)) MB")
    }
}
