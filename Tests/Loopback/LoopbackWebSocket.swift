// Tests/Loopback/LoopbackWebSocket.swift
//
// The server's half of a WebSocket, frame by frame, so that a test can leave out or break any part of it. Written from
// RFC 6455 and not with libsoup, which it tests.

#if os(Linux)

import CChatViewSoup
import Foundation

extension LoopbackServer.Connection {

    package struct Frame {
        package let opcode: UInt8
        package let payload: Data

        package var text: String {
            String(decoding: payload, as: UTF8.self)
        }
    }

    /// Reads the upgrade and accepts it. Returns the request's head, or nil when the client is gone.
    package func acceptWebSocket() -> String? {
        guard let head = readRequest()?.head else {
            return nil
        }
        let key = head.split(separator: "\r\n").first { $0.lowercased().hasPrefix("sec-websocket-key:") }
            .map { $0.split(separator: ":", maxSplits: 1)[1].trimmingCharacters(in: .whitespaces) } ?? ""
        let text = key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
        let hex = g_compute_checksum_for_string(G_CHECKSUM_SHA1, text, -1)!
        defer { g_free(hex) }
        let digits = Array(String(cString: hex))
        let digest = Data(stride(from: 0, to: digits.count, by: 2).map { UInt8(String(digits[$0...$0 + 1]), radix: 16)! })
        write("HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
              + "Sec-WebSocket-Accept: \(digest.base64EncodedString())\r\n\r\n")
        return head
    }

    /// The next frame, unmasked, or nil when the client is gone.
    package func readFrame() -> Frame? {
        guard let start = read(2) else {
            return nil
        }
        precondition(start[1] & 0x80 != 0, "a client has to mask its frames")
        var size = Int(start[1] & 0x7F)
        if size >= 126 {
            guard let long = read(size == 126 ? 2 : 8) else {
                return nil
            }
            size = long.reduce(0) { $0 << 8 | Int($1) }
        }
        guard let mask = read(4), let masked = read(size) else {
            return nil
        }
        var payload = [UInt8](masked)
        let key = [UInt8](mask)
        for index in payload.indices {
            payload[index] ^= key[index & 3]
        }
        return Frame(opcode: start[0] & 0x0F, payload: Data(payload))
    }

    @discardableResult
    package func writeFrame(_ opcode: UInt8, _ payload: Data, isLast: Bool = true) -> Bool {
        var head = Data([(isLast ? 0x80 : 0) | opcode])
        switch payload.count {
        case ..<126:
            head.append(UInt8(payload.count))
        case ..<65536:
            head.append(contentsOf: [126, UInt8(payload.count >> 8), UInt8(payload.count & 0xFF)])
        default:
            head.append(127)
            head.append(contentsOf: (0..<8).map { UInt8((payload.count >> (56 - 8 * $0)) & 0xFF) })
        }
        return write(head + payload)
    }

    @discardableResult
    package func writeText(_ text: String) -> Bool {
        writeFrame(1, Data(text.utf8))
    }

    /// Answers a close with a close, and everything else with nothing, until the client is gone.
    package func waitForWebSocketClose() -> Frame? {
        while let frame = readFrame() {
            if frame.opcode == 8 {
                writeFrame(8, frame.payload)
                return frame
            }
        }
        return nil
    }
}

#endif
