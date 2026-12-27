package com.abracode.chatview.openai

// Port of Sources/OpenAI/OpenAISecrets.swift. Takes the API key, and what follows the "?" in the configured address, out of
// what a server says before it is shown. Some servers repeat the key they refuse, also as a JSON string or in an address,
// and some the address.

import kotlinx.serialization.json.JsonPrimitive
import java.io.ByteArrayOutputStream

internal class OpenAISecrets(apiKey: String, address: String) {

    private val keyForms = forms(listOf(apiKey))
    private val allForms = forms(listOf(apiKey) + partsOfQuery(address))

    /**
     * [text] with "..." for each secret. The end of a text can be the beginning of a secret that was cut there. That of the
     * key is always taken out; that of a part of the address can be a common word, and goes only when the text is known to
     * be cut.
     */
    fun removed(text: String, isCut: Boolean): String {
        val clean = allForms.fold(text) { result, form -> result.replace(form, "...") }
        // The longest beginning of any of them, as a shorter one of another can be the end of a longer one.
        val cut = (if (isCut) allForms else keyForms).maxOfOrNull { form ->
            (minOf(form.length - 1, clean.length) downTo SHORTEST_BEGINNING).firstOrNull { length ->
                clean.regionMatches(clean.length - length, form, 0, length)
            } ?: 0
        } ?: 0
        return if (cut > 0) clean.dropLast(cut) + "..." else clean
    }

    private companion object {
        /** A shorter one is a word such as "none", which can be in any message. */
        const val SHORTEST_SECRET = 8

        /** Fewer characters at the end of a text are the same in many keys ("sk-"). */
        const val SHORTEST_BEGINNING = 4

        /** The longest first, so that a part is looked for after the whole. */
        fun forms(secrets: List<String>): List<String> =
            secrets.filter { it.length >= SHORTEST_SECRET }.flatMap(::writtenForms).distinct().sortedByDescending { it.length }

        /** All that follows the "?", each part of it, and each value, as they are in the address and as they are read. */
        fun partsOfQuery(address: String): List<String> {
            val query = address.substringBefore("#").substringAfter("?", "")
            val parts = query.split("&").filter { it.isNotEmpty() }
            val values = parts.map { it.substringAfter("=") }
            return listOf(query) + parts + values + values.map(::decoded)
        }

        /** A value of a query as it is read: "+" is a space, and "%2F" a "/". */
        fun decoded(value: String): String {
            val bytes = value.toByteArray()
            val result = ByteArrayOutputStream()
            var index = 0
            while (index < bytes.size) {
                val high = bytes.getOrNull(index + 1)?.let { Character.digit(it.toInt(), 16) } ?: -1
                val low = bytes.getOrNull(index + 2)?.let { Character.digit(it.toInt(), 16) } ?: -1
                if (bytes[index] == '%'.code.toByte() && high >= 0 && low >= 0) {
                    result.write(high * 16 + low)
                    index += 3
                } else {
                    result.write(if (bytes[index] == '+'.code.toByte()) ' '.code else bytes[index].toInt())
                    index += 1
                }
            }
            return String(result.toByteArray(), Charsets.UTF_8)
        }

        /** The ways a server can write it: as it is, in JSON, and in an address or a form, also with "%2f" for "%2F". */
        fun writtenForms(secret: String): List<String> {
            val json = JsonPrimitive(secret).toString().drop(1).dropLast(1)
            val encoded = listOf("%02X", "%02x").flatMap { digits ->
                listOf(percentEncoded(secret, "-_.!~*'()", "%20", digits), percentEncoded(secret, "-_.*", "+", digits))
            }
            return listOf(secret, json, json.replace("/", "\\/")) + encoded
        }

        fun percentEncoded(text: String, unreserved: String, space: String, digits: String): String = buildString {
            for (byte in text.toByteArray()) {
                val character = byte.toInt().toChar()
                when {
                    character == ' ' -> append(space)
                    character in 'a'..'z' || character in 'A'..'Z' || character in '0'..'9' || character in unreserved -> append(character)
                    else -> append("%").append(digits.format(byte.toInt() and 0xFF))
                }
            }
        }
    }
}
