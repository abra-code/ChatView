package com.abracode.chatview.openai

import java.net.IDN

/**
 * The configured address, taken apart here so that the host that is checked is the one that is connected to. Libraries
 * differ on what they make of an unusual one.
 */
internal class OpenAIAddress private constructor(
    private val server: String,
    /** Without the brackets of an IPv6 address. */
    val host: String,
    val isSecure: Boolean,
    private val path: String,
    private val query: String,
) {
    /** The address of [name] below this one. What follows a "?" stays at the end, as some servers want their version there. */
    fun of(name: String): String = "$server$path$name$query"

    /** The text of an exception never holds the address, as that can have a password or a key in it. */
    companion object {
        private const val INVALID = "transport.baseURL is not a valid URL; it has to look like http://127.0.0.1:8080/v1"

        fun parse(base: String): OpenAIAddress {
            val scheme = base.substringBefore("://", "").lowercase()
            if (scheme != "http" && scheme != "https") {
                throw IllegalArgumentException(INVALID)
            }
            // What follows a "#" is dropped.
            val rest = base.substringAfter("://").substringBefore("#")
            val authority = rest.takeWhile { it != '/' && it != '?' }
            val user = authority.substringBeforeLast("@", "")
            if (user != "" && user != ":") {
                throw IllegalArgumentException("transport.baseURL has a user name or a password in it; use transport.apiKey")
            }
            val (host, port) = hostAndPort(authority.substringAfterLast("@")) ?: throw IllegalArgumentException(INVALID)
            val shownHost = if (host.contains(":")) "[$host]" else host
            val place = rest.substring(authority.length)
            return OpenAIAddress(
                server = "$scheme://$shownHost$port",
                host = host,
                isSecure = scheme == "https",
                path = encoded(place.substringBefore("?").trimEnd('/')),
                query = encoded(place.substring(place.substringBefore("?").length)),
            )
        }

        /** The host, and the port with its colon, or "". Null when it is neither a name nor an address. */
        private fun hostAndPort(server: String): Pair<String, String>? {
            val hostEnd = if (server.startsWith("[")) server.indexOf(']') + 1 else server.indexOf(':').let { if (it < 0) server.length else it }
            val host = server.substring(0, hostEnd)
            val port = server.substring(hostEnd)
            if (port.length > 1) {
                val number = port.drop(1).takeIf { digits -> digits.all { it in '0'..'9' } }?.toIntOrNull()
                if (port[0] != ':' || number == null || number !in 1..65535) {
                    return null
                }
            } else if (port.isNotEmpty() && port != ":") {
                return null
            }
            val shownPort = if (port == ":") "" else port
            if (host.startsWith("[")) {
                val address = host.substring(1, host.length - 1)
                val isAddress = address.contains(":") && address.all { it in "0123456789abcdefABCDEF:." }
                return if (isAddress) address to shownPort else null
            }
            // A name with other letters is looked up in its ASCII form.
            val name = try {
                IDN.toASCII(host)
            } catch (_: IllegalArgumentException) {
                return null
            }
            val isName = name.isNotEmpty() && name.all { it in 'a'..'z' || it in 'A'..'Z' || it in '0'..'9' || it in "-._" }
            return if (isName) name to shownPort else null
        }

        /** With "%20" and the like for what an address cannot hold. What is written so already stays. */
        private fun encoded(text: String): String = buildString {
            for (byte in text.toByteArray()) {
                val character = byte.toInt().toChar()
                if (byte > ' '.code && byte < 0x7F && character !in "\"<>\\^`{|}") {
                    append(character)
                } else {
                    append("%%%02X".format(byte.toInt() and 0xFF))
                }
            }
        }
    }
}
