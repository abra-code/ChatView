// Tests/Loopback/LoopbackServer.swift
//
// A small server on the loopback address for the tests of the network transports. A test writes the answer itself, byte by
// byte if it wants to, so it can be slow, silent, wrong or cut off.

#if os(Linux)

import Dispatch
import Foundation
import Glibc

/// A signal between a test and its server.
package final class Signal: @unchecked Sendable {
    private let condition = NSCondition()
    private var isSet = false

    package init() {}

    package func set() {
        condition.lock()
        isSet = true
        condition.broadcast()
        condition.unlock()
    }

    @discardableResult
    package func wait(_ seconds: TimeInterval = 10) -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        condition.lock()
        defer { condition.unlock() }
        while !isSet {
            guard condition.wait(until: deadline) else {
                return isSet
            }
        }
        return true
    }
}

package final class LoopbackServer: @unchecked Sendable {

    package let port: UInt16
    private let listener: Int32
    private let lock = NSLock()
    private var accepted = 0

    /// How many connections came in.
    package var connectionCount: Int {
        lock.withLock { accepted }
    }

    package var base: String {
        "http://127.0.0.1:\(port)"
    }

    /// `serve` runs once for each connection, on a thread of its own. The connection closes when it returns.
    package init(_ serve: @escaping @Sendable (Connection) -> Void) throws {
        let listener = socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = UInt32(0x7F00_0001).bigEndian
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { address in
                bind(listener, address, length) == 0 && listen(listener, 64) == 0 && getsockname(listener, address, &length) == 0
            }
        }
        guard listener >= 0, bound else {
            throw POSIXError(.EADDRNOTAVAIL)
        }
        self.listener = listener
        port = UInt16(bigEndian: address.sin_port)
        Thread.detachNewThread { [weak self] in
            while true {
                let client = accept(listener, nil, nil)
                guard client >= 0 else {
                    return
                }
                self?.count()
                Thread.detachNewThread {
                    let connection = Connection(client)
                    serve(connection)
                    connection.close()
                }
            }
        }
    }

    private func count() {
        lock.withLock { accepted += 1 }
    }

    package func stop() {
        // Closing alone would leave accept() waiting.
        shutdown(listener, Int32(SHUT_RDWR))
        close(listener)
    }

    package final class Connection: @unchecked Sendable {
        private let descriptor: Int32
        private var received = Data()
        private var isOpen = true

        init(_ descriptor: Int32) {
            self.descriptor = descriptor
            // Small pieces go out at once, and do not wait for the client's acknowledgment of the one before.
            var isOn: Int32 = 1
            setsockopt(descriptor, Int32(IPPROTO_TCP), TCP_NODELAY, &isOn, socklen_t(MemoryLayout<Int32>.size))
        }

        /// The next request, or nil when the client closed the connection.
        package func readRequest() -> (head: String, body: Data)? {
            let end = Data("\r\n\r\n".utf8)
            var headEnd = received.range(of: end)
            while headEnd == nil {
                guard receive() else {
                    return nil
                }
                headEnd = received.range(of: end)
            }
            let head = String(decoding: received[..<headEnd!.lowerBound], as: UTF8.self)
            received = Data(received[headEnd!.upperBound...])
            let length = head.split(separator: "\r\n").first { $0.lowercased().hasPrefix("content-length:") }
                .flatMap { Int($0.split(separator: ":")[1].trimmingCharacters(in: .whitespaces)) } ?? 0
            while received.count < length {
                guard receive() else {
                    return nil
                }
            }
            let body = Data(received.prefix(length))
            received = Data(received.dropFirst(length))
            return (head, body)
        }

        /// Exactly `count` bytes, or nil when the client is gone.
        func read(_ count: Int) -> Data? {
            while received.count < count {
                guard receive() else {
                    return nil
                }
            }
            let bytes = Data(received.prefix(count))
            received = Data(received.dropFirst(count))
            return bytes
        }

        private func receive() -> Bool {
            var buffer = [UInt8](repeating: 0, count: 256 * 1024)
            let count = recv(descriptor, &buffer, buffer.count, 0)
            guard count > 0 else {
                return false
            }
            received.append(contentsOf: buffer[..<count])
            return true
        }

        /// False when the client is gone.
        @discardableResult
        package func write(_ text: String) -> Bool {
            write(Data(text.utf8))
        }

        @discardableResult
        package func write(_ data: Data) -> Bool {
            var rest = data[...]
            while !rest.isEmpty {
                let count = rest.withUnsafeBytes { send(descriptor, $0.baseAddress, $0.count, Int32(MSG_NOSIGNAL)) }
                guard count > 0 else {
                    return false
                }
                rest = rest.dropFirst(count)
            }
            return true
        }

        /// Writes `piece` again and again until the client has taken nothing for a second and a half, and says how much
        /// went out. It gives up at 256 MB.
        package func writeUntilStuck(_ piece: Data) -> Int {
            var limit = timeval(tv_sec: 1, tv_usec: 500_000)
            setsockopt(descriptor, SOL_SOCKET, SO_SNDTIMEO, &limit, socklen_t(MemoryLayout<timeval>.size))
            var total = 0
            while total < 256 * 1024 * 1024 {
                let count = piece.withUnsafeBytes { send(descriptor, $0.baseAddress, $0.count, Int32(MSG_NOSIGNAL)) }
                guard count > 0 else {
                    break
                }
                total += count
            }
            return total
        }

        package func writeChunk(_ data: Data) {
            write(Data("\(String(data.count, radix: 16))\r\n".utf8) + data + Data("\r\n".utf8))
        }

        /// Waits until the client closes the connection; false after ten seconds.
        package func waitForClose() -> Bool {
            var limit = timeval(tv_sec: 10, tv_usec: 0)
            setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &limit, socklen_t(MemoryLayout<timeval>.size))
            var byte: UInt8 = 0
            while true {
                let count = recv(descriptor, &byte, 1, 0)
                if count <= 0 {
                    return count == 0 || errno == ECONNRESET
                }
            }
        }

        /// Ends the connection with a reset, as when the server's machine drops it.
        package func reset() {
            var linger = linger(l_onoff: 1, l_linger: 0)
            setsockopt(descriptor, SOL_SOCKET, SO_LINGER, &linger, socklen_t(MemoryLayout<Glibc.linger>.size))
            close()
        }

        package func close() {
            if isOpen {
                isOpen = false
                Glibc.close(descriptor)
            }
        }
    }
}

#endif
