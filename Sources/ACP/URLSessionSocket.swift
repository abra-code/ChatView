// Sources/ACP/URLSessionSocket.swift
//
// ACPRemoteSocket with URLSession, for Apple platforms.

#if canImport(Darwin)

import Foundation
import ChatView

final class URLSessionSocketFactory: ACPRemoteSocketFactory {

    init() {}

    func makeSocket(url: URL,
                    headers: [String: String],
                    delegate: any ACPRemoteSocketDelegate) -> any ACPRemoteSocket {
        URLSessionSocket(url: url, headers: headers, delegate: delegate)
    }
}

/// Refuses to follow a redirect on the upgrade.
///
/// A 3xx that moves the endpoint would carry the client to a host the transport's scheme policy
/// never approved - and the bridge token travels in the `initialize` params, which no
/// header-stripping rule protects, so a redirected socket hands a code-execution credential to
/// wherever the redirect points, in cleartext if it says `ws://`. A WebSocket upgrade has no
/// legitimate reason to be redirected; the config names the bridge.
private final class NoRedirectSessionDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(_ session: URLSession,
                    task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

private final class URLSessionSocket: NSObject, ACPRemoteSocket, @unchecked Sendable {

    private let session: URLSession
    private let task: URLSessionWebSocketTask
    private let delegate: any ACPRemoteSocketDelegate
    private let lock = ChatLock()
    private var opened = false
    private var finished = false

    init(url: URL, headers: [String: String], delegate: any ACPRemoteSocketDelegate) {
        var request = URLRequest(url: url)
        for (name, value) in headers {
            request.setValue(value, forHTTPHeaderField: name)
        }
        // A private session rather than URLSession.shared, purely so the redirect policy above can
        // be installed: a shared session takes no delegate. Invalidated in finish(), which is what
        // releases the delegate the session retains.
        self.session = URLSession(configuration: .default,
                                  delegate: NoRedirectSessionDelegate(),
                                  delegateQueue: nil)
        self.task = session.webSocketTask(with: request)
        // The default is 1 MB. A longer message, such as a large tool result, would close the connection, and
        // again after each reconnect, since the bridge replays it.
        self.task.maximumMessageSize = ACPBridgeProtocol.maximumMessageSize
        self.delegate = delegate
        super.init()
    }

    func connect() {
        task.resume()
        // URLSessionWebSocketTask has no "did open" callback without a session delegate, and a
        // session delegate would need its own queue and lifetime. The first successful receive
        // (or send) means the upgrade completed, so treat the first receive arming as open -
        // the handshake watchdog upstream is what actually decides whether it worked.
        noteOpen()
        receiveNext()
    }

    private func noteOpen() {
        let first: Bool = lock.withLock {
            if opened {
                return false
            }
            opened = true
            return true
        }
        if first {
            delegate.socketDidOpen()
        }
    }

    private func receiveNext() {
        task.receive { [weak self] result in
            guard let self else {
                return
            }
            switch result {
            case .failure(let error):
                self.finish(error: error)
            case .success(let message):
                switch message {
                case .string(let text):
                    self.delegate.socketDidReceiveText(text)
                case .data(let data):
                    if let text = String(data: data, encoding: .utf8) {
                        self.delegate.socketDidReceiveText(text)
                    }
                @unknown default:
                    break
                }
                self.receiveNext()
            }
        }
    }

    func sendText(_ text: String) {
        task.send(.string(text)) { [weak self] error in
            if let error {
                self?.finish(error: error)
            }
        }
    }

    func sendPing(onPong: @escaping @Sendable ((any Error)?) -> Void) {
        task.sendPing { error in
            onPong(error.map(Self.readable))
        }
    }

    func close() {
        finish(error: nil)
    }

    /// URLSession's own error prints the whole address, which can hold a password or a key.
    private static func readable(_ error: any Error) -> any Error {
        ACPRemoteError(code: nil, message: error.localizedDescription)
    }

    private func finish(error: (any Error)?) {
        let first: Bool = lock.withLock {
            if finished {
                return false
            }
            finished = true
            return true
        }
        guard first else {
            return
        }
        task.cancel(with: .goingAway, reason: nil)
        // Releases the session's strong reference to its delegate. A connection object is
        // single-use, so its session is too.
        session.finishTasksAndInvalidate()
        delegate.socketDidClose(error: error.map(Self.readable))
    }
}

extension ACPRemoteTransport {
    /// With URLSession.
    convenience init(config: ChatTransportConfig, logger: any ChatLogger) throws {
        try self.init(config: config, logger: logger, socketFactory: URLSessionSocketFactory())
    }
}

#endif
