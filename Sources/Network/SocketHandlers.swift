// Sources/Network/SocketHandlers.swift
//
// What a WebSocket tells its owner, on Linux and on Windows.

#if os(Linux) || os(Windows)

package struct SocketHandlers: Sendable {
    package let opened: @Sendable () -> Void
    package let text: @Sendable (String) -> Void
    /// With a sentence for people, unless the connection closed in the usual way.
    package let closed: @Sendable (String?) -> Void

    package init(opened: @escaping @Sendable () -> Void, text: @escaping @Sendable (String) -> Void,
                 closed: @escaping @Sendable (String?) -> Void) {
        self.opened = opened
        self.text = text
        self.closed = closed
    }
}

#endif
