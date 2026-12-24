// Sources/ACPBridge/BridgeOriginList.swift
//
// The config's `allowedOrigins`: the websites whose pages may connect to the bridge.

#if os(macOS)

import Foundation

/// A list of web origins, such as `https://chat.example` or `http://localhost:8000`: a scheme, a host and a port where it
/// is not the scheme's usual one. An entry that is anything else fails the config, as a list with a mistake in it would
/// refuse the page it was meant to allow.
package struct BridgeOriginList: Decodable, Sendable {

    private let origins: Set<String>

    package init(_ entries: [String]) throws {
        origins = Set(try entries.map { entry in
            guard let origin = Self.normalized(entry) else {
                throw InvalidOrigin(entry: entry)
            }
            return origin
        })
    }

    package init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        try self.init(container.decode([String].self))
    }

    /// Whether the list has the origin that a browser sent, which is always ASCII. Other text is not mapped to it.
    package func contains(_ origin: String) -> Bool {
        guard origin.utf8.allSatisfy({ $0 < 0x80 }) else {
            return false
        }
        return Self.normalized(origin).map(origins.contains) ?? false
    }

    /// The origin as browsers write it, or nil if the text is not one: lower case, without the usual port and without the
    /// slash that an address copied from a browser ends with. A page without an origin of its own sends "null" (a file, a
    /// sandboxed frame); any website can make such a page, so it is never one that a list allows.
    private static func normalized(_ text: String) -> String? {
        guard let parts = URLComponents(string: text),
              let scheme = parts.scheme?.lowercased(), ["http", "https"].contains(scheme),
              let host = parts.encodedHost?.lowercased(), !host.isEmpty, !host.contains("*"),
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
              parts.path.isEmpty || parts.path == "/" else {
            return nil
        }
        guard let port = parts.port, port != (scheme == "https" ? 443 : 80) else {
            return "\(scheme)://\(host)"
        }
        // URLComponents takes any number, and an entry such as :80000 would refuse the page it was meant to allow.
        guard (1...65535).contains(port) else {
            return nil
        }
        return "\(scheme)://\(host):\(port)"
    }

    package struct InvalidOrigin: Error, CustomStringConvertible {
        let entry: String

        package var description: String {
            "allowedOrigins: '\(entry)' is not the address of a website, such as https://chat.example or http://localhost:8000"
        }
    }
}

#endif
