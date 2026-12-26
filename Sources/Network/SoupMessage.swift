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
        // libsoup writes the host into the Host header as it is, and leaves a header with a line break out, so that the
        // request would go without it.
        if let text = HTTPText.refusal(url: url, headers: headers, schemes: schemes) {
            return .failure(Refusal(text: text))
        }
        guard let scheme = url.scheme?.lowercased(), let host = url.host else {
            return .failure(Refusal(text: HTTPText.unusableAddress))
        }
        if scheme == "https" || scheme == "wss", g_tls_backend_supports_tls(g_tls_backend_get_default()) == 0 {
            return .failure(Refusal(text: "\(scheme) needs the package glib-networking, which is not installed"))
        }
        guard let message = soup_message_new(method, url.absoluteString) else {
            return .failure(Refusal(text: HTTPText.unusableAddress))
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

    /// A sentence about the redirect that `message` was answered with, or nil if it was not.
    static func redirectText(of message: OpaquePointer, from url: URL) -> String? {
        let location = soup_message_headers_get_one(soup_message_get_response_headers(message), "Location")
        return HTTPText.redirect(status: status(of: message), location: location.map { String(cString: $0) }, from: url)
    }

    static func text(of error: UnsafeMutablePointer<GError>?) -> String {
        guard let error else {
            return "the request failed"
        }
        if error.pointee.domain == g_io_error_quark(), error.pointee.code == gint(G_IO_ERROR_TIMED_OUT.rawValue) {
            return HTTPText.timeout
        }
        return String(cString: error.pointee.message)
    }
}

#endif
