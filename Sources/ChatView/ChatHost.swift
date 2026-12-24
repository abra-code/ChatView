// Sources/ChatView/ChatHost.swift
//
// Tells an address on this machine or a private network from a public one, for the transports that would send a secret
// to it without encryption.

#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif

package enum ChatHost {
    /// Loopback, `.local`, RFC 1918, link-local, CGNAT (Tailscale), and their IPv6 twins.
    ///
    /// For acp-remote this gate decides whether a token that is remote code execution on the bridge
    /// host may travel in cleartext, so it fails CLOSED and parses strictly. An earlier version split on
    /// "." and dropped the labels that were not numbers, which made `127.0.0.1.evil.com` look
    /// like 127.0.0.1 - an attacker who registers that name gets the token over plain ws://.
    /// Every label must parse, or the host is public.
    package static func isPrivate(_ host: String) -> Bool {
        var name = host.lowercased()
        // "mac.local." is the same name as "mac.local". An address has no such form: "10.0.0.1." is looked up as a
        // name, and the answer can be any address.
        let withoutRootDot = name.hasSuffix(".") ? String(name.dropLast()) : name
        if withoutRootDot == "localhost" || withoutRootDot.hasSuffix(".local") || withoutRootDot.hasSuffix(".localhost") {
            return true
        }
        // An IPv6 address as it stands in a URL.
        if name.hasPrefix("["), name.hasSuffix("]") {
            name = String(name.dropFirst().dropLast())
            return name.contains(":") && isPrivateIPv6(name)
        }
        if name.contains(":") {
            return isPrivateIPv6(name)
        }

        // Exactly four labels, every one a plain decimal 0...255. No octal, no hex, no
        // shorthand forms, and crucially no non-numeric labels sneaking through.
        let labels = name.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.count == 4 else {
            return false
        }
        var parts: [Int] = []
        for label in labels {
            guard (1...3).contains(label.count),
                  label.allSatisfy({ $0.isASCII && $0.isNumber }),
                  label.count == 1 || label.first != "0",   // 0177 must not read as 127
                  let value = Int(label), value <= 255 else {
                return false
            }
            parts.append(value)
        }

        switch (parts[0], parts[1]) {
        case (127, _), (10, _):
            return true
        case (192, 168):
            return true
        case (169, 254):
            return true
        case (172, let second) where second >= 16 && second <= 31:
            return true
        case (100, let second) where second >= 64 && second <= 127:   // CGNAT / Tailscale
            return true
        default:
            return false
        }
    }

    /// IPv6 loopback, unique-local (fc00::/7), and link-local (fe80::/10). A zone id ("fe80::1%en0") is stripped first.
    private static func isPrivateIPv6(_ name: String) -> Bool {
        // The zone id follows the first "%". With nothing before that, there is no address.
        let address = String(name.split(separator: "%", maxSplits: 1, omittingEmptySubsequences: false)[0])
        // Anything that is not hex digits and colons is not an address literal at all.
        guard address.allSatisfy({ $0 == ":" || ($0.isASCII && $0.isHexDigit) }), hasIPv6Shape(address) else {
            return false
        }
        if address == "::1" {
            return true
        }
        let head = address.split(separator: ":", omittingEmptySubsequences: false).first.map(String.init) ?? ""
        guard let leading = UInt16(head, radix: 16) else {
            return false
        }
        if leading & 0xFE00 == 0xFC00 {      // fc00::/7, unique local
            return true
        }
        if leading & 0xFFC0 == 0xFE80 {      // fe80::/10, link local
            return true
        }
        return false
    }

    /// Eight groups of one to four hex digits, or fewer with one "::" in place of the missing ones. Apple's URL also
    /// takes forms such as "0fe80::1" or "fe80:::1" as a host.
    private static func hasIPv6Shape(_ address: String) -> Bool {
        // A colon at either end must be half of a "::".
        guard address.hasPrefix(":") == address.hasPrefix("::"), address.hasSuffix(":") == address.hasSuffix("::") else {
            return false
        }
        var groups = address.split(separator: ":", omittingEmptySubsequences: false)
        if address.hasPrefix("::") {
            groups.removeFirst()
        }
        if address.hasSuffix("::") {
            groups.removeLast()
        }
        let gaps = groups.filter(\.isEmpty).count
        guard gaps <= 1, groups.count <= 8, gaps == 1 || groups.count == 8 else {
            return false
        }
        return groups.allSatisfy { $0.count <= 4 }
    }
}
