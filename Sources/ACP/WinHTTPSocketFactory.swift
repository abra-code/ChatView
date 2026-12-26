// Sources/ACP/WinHTTPSocketFactory.swift
//
// ACPRemoteSocket with WinHTTP, for Windows.

#if os(Windows)

import ChatView
import ChatViewNetwork
import FoundationEssentials

/// The sockets of one transport share a session. It ends with the factory, and closes what is still open.
final class WinHTTPSocketFactory: ACPRemoteSocketFactory {

    private let session = WinHTTPSession(timeout: 120)
    private let options: WinHTTPSocket.Options

    init(options: WinHTTPSocket.Options = .init(maximumMessageSize: ACPBridgeProtocol.maximumMessageSize)) {
        self.options = options
    }

    deinit {
        session.end()
    }

    func makeSocket(url: URL, headers: [String: String], delegate: any ACPRemoteSocketDelegate) -> any ACPRemoteSocket {
        Socket(WinHTTPSocket(session: session, url: url, headers: headers, options: options, handlers: SocketHandlers(
            opened: { delegate.socketDidOpen() },
            text: { delegate.socketDidReceiveText($0) },
            closed: { reason in
                delegate.socketDidClose(error: reason.map { ACPRemoteError(code: nil, message: $0) })
            })))
    }

    private final class Socket: ACPRemoteSocket {
        private let socket: WinHTTPSocket

        init(_ socket: WinHTTPSocket) {
            self.socket = socket
        }

        func connect() {
            socket.connect()
        }

        func sendText(_ text: String) {
            socket.send(text)
        }

        /// WinHTTP sends pings itself.
        func sendPing(onPong: @escaping @Sendable ((any Error)?) -> Void) {
            onPong(nil)
        }

        func close() {
            socket.close()
        }
    }
}

extension ACPRemoteTransport {
    /// With WinHTTP.
    convenience init(config: ChatTransportConfig, logger: any ChatLogger) throws {
        try self.init(config: config, logger: logger, socketFactory: WinHTTPSocketFactory())
    }
}

#endif
