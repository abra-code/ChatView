// Sources/Network/HTTPExchange.swift
//
// One HTTP request and its answer, as the platform's library gives it: libsoup on Linux and WinHTTP on Windows. And what
// both have to check and to say.

#if os(Linux) || os(Windows)

import FoundationEssentials

package enum HTTPEnd: Equatable, Sendable {
    case complete
    case canceled
    /// With a sentence for people.
    case failed(String)
}

/// What `start` and `read` are answered with. After an end, every answer is that end.
package enum HTTPAnswer: Equatable, Sendable {
    case status(Int)
    case piece(Data)
    case end(HTTPEnd)
}

package protocol HTTPExchange: Sendable {
    /// Called once, on a thread of the library's or on the caller's.
    typealias Reply = @Sendable (HTTPAnswer) -> Void

    /// Sends the request, and answers with its status or its end. Called once.
    func start(_ reply: @escaping Reply)
    /// Answers with the next piece of the body or with its end. Nothing is read before it is asked for, so a slow
    /// reader slows the server down and the answer does not pile up here. Called after the answer to the call before.
    func read(_ reply: @escaping Reply)
    /// Ends the request, from any thread, before `start` too. A call that waits is answered soon, with the end.
    func cancel()
}

enum HTTPText {
    static let unusableAddress = "the address cannot be used for a request"
    static let timeout = "the server did not answer in time"

    /// Why a request cannot be made of these, or nil. A URL's host comes decoded, and a line break in it (%0D%0A) or in
    /// a header would start another header. Port 0 is none, and WinHTTP would take the scheme's own port for it.
    static func refusal(url: URL, headers: [String: String], schemes: Set<String>) -> String? {
        guard let scheme = url.scheme?.lowercased(), schemes.contains(scheme), let host = url.host, !host.isEmpty,
              !host.utf8.contains(where: { $0 < 0x20 || $0 == 0x7F }), url.port != 0 else {
            return unusableAddress
        }
        let broken = headers.first { $0.value.utf8.contains { $0 == 0x0D || $0 == 0x0A || $0 == 0 } }
        return broken.map { "the \($0.key) header has a line break in it" }
    }

    /// A sentence about a redirect, or nil if the answer is none. It names the new address by its scheme and host only.
    /// The rest can hold a password or a key.
    static func redirect(status: Int, location: String?, from url: URL) -> String? {
        guard [301, 302, 303, 307, 308].contains(status) else {
            return nil
        }
        let target = location.flatMap { URL(string: $0, relativeTo: url) }?.absoluteURL
        // The host comes decoded: a %0D%0A or a direction mark of the server's would be in the text.
        guard let scheme = target?.scheme, let host = target?.host, !host.isEmpty,
              host.utf8.allSatisfy({ $0 > 0x20 && $0 < 0x7F }) else {
            return "the server redirects to another address, which is not followed"
        }
        let shownHost = host.contains(":") && !host.hasPrefix("[") ? "[\(host)]" : host
        return "the server redirects to \(scheme)://\(shownHost), which is not followed"
    }

    /// "localhost." is the same name. An address with a dot at its end is none, and is looked up as a name.
    static func isLocalName(_ host: String) -> Bool {
        let name = host.lowercased()
        let withoutRootDot = name.hasSuffix(".") ? String(name.dropLast()) : name
        return withoutRootDot == "localhost" || withoutRootDot.hasSuffix(".localhost")
    }
}

#endif
