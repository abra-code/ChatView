// Sources/Network/SoupMessage.swift
//
// What a request and a WebSocket's upgrade have in common: making libsoup's message, and texts for what went wrong.

#if os(Linux)

import CChatViewSoup
import FoundationEssentials

enum SoupMessage {

    /// Why there is no message, as a sentence for people.
    struct Refusal: Error {
        let text: String
    }

    /// A message that does not follow redirects, and the host it goes to. The caller releases it.
    static func make(method: String, url: URL, headers: [String: String], schemes: Set<String>)
        -> Result<(message: OpaquePointer, host: String), Refusal> {
        // The host comes decoded, and libsoup writes it into the Host header as it is: a %0D%0A in it would start
        // another header.
        guard let scheme = url.scheme?.lowercased(), schemes.contains(scheme), let host = url.host, !host.isEmpty,
              !host.utf8.contains(where: { $0 < 0x20 || $0 == 0x7F }) else {
            return .failure(Refusal(text: "the address cannot be used for a request"))
        }
        if scheme == "https" || scheme == "wss", g_tls_backend_supports_tls(g_tls_backend_get_default()) == 0 {
            return .failure(Refusal(text: "\(scheme) needs the package glib-networking, which is not installed"))
        }
        for (name, value) in headers where value.utf8.contains(where: { $0 == 0x0D || $0 == 0x0A || $0 == 0 }) {
            // libsoup leaves such a header out, and the request would go without it.
            return .failure(Refusal(text: "the \(name) header has a line break in it"))
        }
        guard let message = soup_message_new(method, url.absoluteString) else {
            return .failure(Refusal(text: "the address cannot be used for a request"))
        }
        SoupLive.track(UnsafeMutableRawPointer(message))
        // libsoup would read the whole body of a redirect, without a limit, before it follows.
        soup_message_add_flags(message, SOUP_MESSAGE_NO_REDIRECT)
        let fields = soup_message_get_request_headers(message)
        for (name, value) in headers {
            soup_message_headers_replace(fields, name, value)
        }
        // An IPv6 address without the brackets it has in a URL.
        let isBracketed = host.hasPrefix("[") && host.hasSuffix("]")
        return .success((message, isBracketed ? String(host.dropFirst().dropLast()) : host))
    }

    static func status(of message: OpaquePointer) -> Int {
        Int(soup_message_get_status(message).rawValue)
    }

    /// A sentence about the redirect that `message` was answered with, or nil if it was not. It names the new address
    /// by its scheme and host only. The rest can hold a password or a key.
    static func redirectText(of message: OpaquePointer, from url: URL) -> String? {
        guard [301, 302, 303, 307, 308].contains(status(of: message)) else {
            return nil
        }
        let location = soup_message_headers_get_one(soup_message_get_response_headers(message), "Location")
        let target = location.flatMap { URL(string: String(cString: $0), relativeTo: url) }?.absoluteURL
        // The host comes decoded: a %0D%0A or a direction mark of the server's would be in the text.
        guard let scheme = target?.scheme, let host = target?.host, !host.isEmpty,
              host.utf8.allSatisfy({ $0 > 0x20 && $0 < 0x7F }) else {
            return "the server redirects to another address, which is not followed"
        }
        let shownHost = host.contains(":") && !host.hasPrefix("[") ? "[\(host)]" : host
        return "the server redirects to \(scheme)://\(shownHost), which is not followed"
    }

    static func text(of error: UnsafeMutablePointer<GError>?) -> String {
        guard let error else {
            return "the request failed"
        }
        if error.pointee.domain == g_io_error_quark(), error.pointee.code == gint(G_IO_ERROR_TIMED_OUT.rawValue) {
            return "the server did not answer in time"
        }
        return String(cString: error.pointee.message)
    }
}

#endif
