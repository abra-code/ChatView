package com.abracode.chatview

// Port of Sources/ChatView/ChatHost.swift. Public, as the transports that need it are modules of their own.

/** For transports: whether a server is on this device or in a private network. */
object ChatHost {
    /**
     * Loopback, `.local`, RFC 1918, link-local, CGNAT (Tailscale), and their IPv6 twins.
     *
     * For acp-remote this gate decides whether a token that is remote code execution on the bridge host may travel in
     * cleartext, so it fails CLOSED and parses strictly. Splitting on "." and keeping only the numeric labels would make
     * `127.0.0.1.evil.com` look like 127.0.0.1 - an attacker who registers that name gets the token over plain ws://.
     * Every label must parse, or the host is public.
     *
     * @param host The host of the address that is connected to, as the library that connects reads it.
     */
    fun isPrivate(host: String): Boolean {
        val name = host.lowercase()
        // "mac.local." is the same name as "mac.local". An address has no such form: "10.0.0.1." is looked up as a name,
        // and the answer can be any address.
        val withoutRootDot = name.removeSuffix(".")
        if (withoutRootDot == "localhost" || withoutRootDot.endsWith(".local") || withoutRootDot.endsWith(".localhost")) {
            return true
        }
        // An IPv6 address as it stands in a URL.
        if (name.length >= 2 && name.startsWith("[") && name.endsWith("]")) {
            val address = name.substring(1, name.length - 1)
            return address.contains(":") && isPrivateIPv6(address)
        }
        if (name.contains(":")) {
            return isPrivateIPv6(name)
        }

        // Exactly four labels, every one a plain decimal 0...255. No octal, no hex, no shorthand forms, and crucially no
        // non-numeric labels sneaking through.
        val labels = name.split(".")
        if (labels.size != 4) {
            return false
        }
        val parts = labels.map { label ->
            val isPlain = label.length in 1..3 && label.all { it in '0'..'9' } &&
                (label.length == 1 || label.first() != '0')   // 0177 must not read as 127
            if (!isPlain || label.toInt() > 255) {
                return false
            }
            label.toInt()
        }
        return when {
            parts[0] == 127 || parts[0] == 10 -> true
            parts[0] == 192 && parts[1] == 168 -> true
            parts[0] == 169 && parts[1] == 254 -> true
            parts[0] == 172 && parts[1] in 16..31 -> true
            parts[0] == 100 && parts[1] in 64..127 -> true    // CGNAT / Tailscale
            else -> false
        }
    }

    /** IPv6 loopback, unique-local (fc00::/7), and link-local (fe80::/10). A zone id ("fe80::1%en0") is stripped first. */
    private fun isPrivateIPv6(name: String): Boolean {
        val address = name.substringBefore("%")
        // Anything that is not hex digits and colons is not an address literal at all.
        if (!address.all { it == ':' || it in '0'..'9' || it in 'a'..'f' } || !hasIPv6Shape(address)) {
            return false
        }
        if (address == "::1") {
            return true
        }
        val leading = address.substringBefore(":").toIntOrNull(16) ?: return false
        return leading and 0xFE00 == 0xFC00 ||     // fc00::/7, unique local
            leading and 0xFFC0 == 0xFE80           // fe80::/10, link local
    }

    /** Eight groups of one to four hex digits, or fewer with one "::" in place of the missing ones. */
    private fun hasIPv6Shape(address: String): Boolean {
        // A colon at either end must be half of a "::".
        if (address.startsWith(":") != address.startsWith("::") || address.endsWith(":") != address.endsWith("::")) {
            return false
        }
        var groups = address.split(":")
        if (address.startsWith("::")) {
            groups = groups.drop(1)
        }
        if (address.endsWith("::")) {
            groups = groups.dropLast(1)
        }
        val gaps = groups.count { it.isEmpty() }
        if (gaps > 1 || groups.size > 8 || (gaps == 0 && groups.size != 8)) {
            return false
        }
        return groups.all { it.length <= 4 }
    }
}
