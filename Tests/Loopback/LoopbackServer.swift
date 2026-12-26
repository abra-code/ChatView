// Tests/Loopback/LoopbackServer.swift
//
// A small server on the loopback address for the tests of the network transports. A test writes the answer itself, byte by
// byte if it wants to, so it can be slow, silent, wrong or cut off.

#if os(Linux) || os(Windows)

import Dispatch
import Foundation
#if os(Linux)
import Glibc

private typealias Descriptor = Int32
private let sendFlags = Int32(MSG_NOSIGNAL)
private let streamType = Int32(SOCK_STREAM.rawValue)
private let tcp = Int32(IPPROTO_TCP)
private let bothWays = Int32(SHUT_RDWR)

private func setTimeLimit(_ seconds: Double, _ option: Int32, on descriptor: Descriptor) {
    var limit = timeval(tv_sec: Int(seconds), tv_usec: Int((seconds - seconds.rounded(.down)) * 1_000_000))
    setOption(descriptor, SOL_SOCKET, option, &limit, socklen_t(MemoryLayout<timeval>.size))
}

private func isReset() -> Bool { errno == ECONNRESET }
private func closeSocket(_ descriptor: Descriptor) { Glibc.close(descriptor) }

private func startThread(_ work: @escaping @Sendable () -> Void) {
    Thread.detachNewThread(work)
}
#else
import WinSDK

private typealias Descriptor = SOCKET
private typealias socklen_t = Int32
private let sendFlags: Int32 = 0
private let streamType = SOCK_STREAM
private let tcp = Int32(IPPROTO_TCP.rawValue)
private let bothWays = SD_BOTH
private let isStarted: Bool = {
    var data = WSADATA()
    return WSAStartup(0x0202, &data) == 0
}()

private func setTimeLimit(_ seconds: Double, _ option: Int32, on descriptor: Descriptor) {
    var limit = DWORD(seconds * 1000)
    setOption(descriptor, SOL_SOCKET, option, &limit, socklen_t(MemoryLayout<DWORD>.size))
}

private func isReset() -> Bool { [WSAECONNRESET, WSAECONNABORTED].contains(WSAGetLastError()) }
private func closeSocket(_ descriptor: Descriptor) { closesocket(descriptor) }

private final class Work {
    let run: @Sendable () -> Void
    init(_ run: @escaping @Sendable () -> Void) { self.run = run }
}

/// Foundation's Thread never closes the handle of a thread on Windows, and the tests count handles.
private func startThread(_ work: @escaping @Sendable () -> Void) {
    let thread = CreateThread(nil, 0, { data in
        Unmanaged<Work>.fromOpaque(data!).takeRetainedValue().run()
        return 0
    }, Unmanaged.passRetained(Work(work)).toOpaque(), 0, nil)
    CloseHandle(thread)
}
#endif

@discardableResult
private func setOption(_ descriptor: Descriptor, _ level: Int32, _ name: Int32, _ value: UnsafeRawPointer, _ size: socklen_t) -> Int32 {
    #if os(Linux)
    setsockopt(descriptor, level, name, value, size)
    #else
    setsockopt(descriptor, level, name, value.assumingMemoryBound(to: CChar.self), size)
    #endif
}

private func receiveBytes(_ descriptor: Descriptor, _ buffer: UnsafeMutableRawPointer, _ count: Int) -> Int {
    #if os(Linux)
    recv(descriptor, buffer, count, 0)
    #else
    Int(recv(descriptor, buffer.assumingMemoryBound(to: CChar.self), Int32(count), 0))
    #endif
}

private func sendBytes(_ descriptor: Descriptor, _ bytes: UnsafeRawBufferPointer) -> Int {
    #if os(Linux)
    send(descriptor, bytes.baseAddress, bytes.count, sendFlags)
    #else
    Int(send(descriptor, bytes.baseAddress?.assumingMemoryBound(to: CChar.self), Int32(bytes.count), sendFlags))
    #endif
}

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
    private let listener: Descriptor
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
        #if os(Windows)
        precondition(isStarted, "no sockets")
        #endif
        let listener = socket(AF_INET, streamType, 0)
        var address = sockaddr_in()
        address.sin_family = .init(AF_INET)
        #if os(Linux)
        address.sin_addr.s_addr = UInt32(0x7F00_0001).bigEndian
        #else
        address.sin_addr.S_un.S_addr = UInt32(0x7F00_0001).bigEndian
        #endif
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { address in
                bind(listener, address, length) == 0 && listen(listener, 64) == 0 && getsockname(listener, address, &length) == 0
            }
        }
        guard bound else {
            throw CocoaError(.featureUnsupported)
        }
        self.listener = listener
        port = UInt16(bigEndian: address.sin_port)
        startThread { [weak self] in
            while true {
                let client = accept(listener, nil, nil)
                #if os(Linux)
                let isClient = client >= 0
                #else
                let isClient = client != INVALID_SOCKET
                #endif
                guard isClient else {
                    return
                }
                self?.count()
                startThread {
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
        shutdown(listener, bothWays)
        closeSocket(listener)
    }

    package final class Connection: @unchecked Sendable {
        private let descriptor: Descriptor
        private var received = Data()
        private var isOpen = true

        fileprivate init(_ descriptor: Descriptor) {
            self.descriptor = descriptor
            // Small pieces go out at once, and do not wait for the client's acknowledgment of the one before.
            var isOn: Int32 = 1
            setOption(descriptor, tcp, TCP_NODELAY, &isOn, socklen_t(MemoryLayout<Int32>.size))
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
            let count = buffer.withUnsafeMutableBytes { receiveBytes(descriptor, $0.baseAddress!, $0.count) }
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
                let count = rest.withUnsafeBytes { sendBytes(descriptor, $0) }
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
            setTimeLimit(1.5, SO_SNDTIMEO, on: descriptor)
            var total = 0
            while total < 256 * 1024 * 1024 {
                let count = piece.withUnsafeBytes { sendBytes(descriptor, $0) }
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
            setTimeLimit(10, SO_RCVTIMEO, on: descriptor)
            var byte: UInt8 = 0
            while true {
                let count = receiveBytes(descriptor, &byte, 1)
                if count <= 0 {
                    return count == 0 || isReset()
                }
            }
        }

        /// Ends the connection with a reset, as when the server's machine drops it.
        package func reset() {
            var ending = linger(l_onoff: 1, l_linger: 0)
            setOption(descriptor, SOL_SOCKET, SO_LINGER, &ending, socklen_t(MemoryLayout.size(ofValue: ending)))
            close()
        }

        package func close() {
            if isOpen {
                isOpen = false
                closeSocket(descriptor)
            }
        }
    }
}

#endif
