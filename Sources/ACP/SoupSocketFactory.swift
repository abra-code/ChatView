// Sources/ACP/SoupSocketFactory.swift
//
// ACPRemoteSocket with libsoup, for Linux.

#if os(Linux)

import ChatView
import ChatViewNetwork
import FoundationEssentials

/// The sockets of one transport share a thread. It starts with the first and ends with the factory, and closes what is
/// still open.
final class SoupSocketFactory: ACPRemoteSocketFactory {

    private let thread = SoupThread(timeout: 120)
    private let options: SoupSocket.Options

    init(options: SoupSocket.Options = .init(maximumMessageSize: ACPBridgeProtocol.maximumMessageSize)) {
        self.options = options
    }

    deinit {
        thread.end()
    }

    func makeSocket(url: URL, headers: [String: String], delegate: any ACPRemoteSocketDelegate) -> any ACPRemoteSocket {
        Socket(SoupSocket(thread: thread, url: url, headers: headers, options: options, handlers: SoupSocket.Handlers(
            opened: { delegate.socketDidOpen() },
            text: { delegate.socketDidReceiveText($0) },
            closed: { reason in
                delegate.socketDidClose(error: reason.map { ACPRemoteError(code: nil, message: $0) })
            })))
    }

    private final class Socket: ACPRemoteSocket {
        private let socket: SoupSocket

        init(_ socket: SoupSocket) {
            self.socket = socket
        }

        func connect() {
            socket.connect()
        }

        func sendText(_ text: String) {
            socket.send(text)
        }

        /// libsoup sends pings itself. A missing answer closes the socket, so there is nothing to report here.
        func sendPing(onPong: @escaping @Sendable ((any Error)?) -> Void) {
            onPong(nil)
        }

        func close() {
            socket.close()
        }
    }
}

extension ACPRemoteTransport {
    /// With libsoup.
    convenience init(config: ChatTransportConfig, logger: any ChatLogger) throws {
        try self.init(config: config, logger: logger, socketFactory: SoupSocketFactory())
    }
}

#endif
