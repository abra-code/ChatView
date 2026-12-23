// Sources/ChatView/ChatLock.swift
//
// The lock the transports guard their state with: NSLock on Apple platforms. FoundationEssentials has
// no lock, so elsewhere it is the standard library's Mutex, which on Apple platforms needs macOS 15 and iOS 18.

#if canImport(Darwin)
import Foundation

package typealias ChatLock = NSLock
#else
import Synchronization

package final class ChatLock: Sendable {
    private let mutex = Mutex<Void>(())

    package init() {}

    /// Runs `body` while holding the lock. Not reentrant, like NSLock.
    package func withLock<Result>(_ body: () throws -> Result) rethrows -> Result {
        // Through a variable: Mutex returns only what may leave its isolation, and `body` is the caller's own code,
        // which runs here, on the caller's thread.
        var result: Result?
        try mutex.withLock { _ in
            result = try body()
        }
        return result!
    }
}
#endif
