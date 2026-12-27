package com.abracode.chatview

// The JSON text of Sources/ChatView/ChatHostValue.swift. Public, as the transports that need it are modules of their own.

import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive

/**
 * For transports: reads JSON that the other side of a connection sent, and writes it the way the Swift transports show it,
 * with the keys sorted and "/" as it is.
 */
object ChatJson {
    /** How many arrays and objects can be inside each other. Without a limit a text could use up the stack. */
    private const val MAXIMUM_DEPTH = 64

    /** The array or object that [text] holds. Null for any other text, and when it is nested too deep. */
    fun parse(text: String): JsonElement? {
        // The library reads arrays with a call inside a call, however many there are.
        if (isTooDeep(text)) {
            return null
        }
        return try {
            Json.parseToJsonElement(text).takeIf { it !is JsonPrimitive }
        } catch (_: IllegalArgumentException) {
            null
        }
    }

    private fun isTooDeep(text: String): Boolean {
        var depth = 0
        var isInString = false
        var index = 0
        while (index < text.length) {
            when (text[index]) {
                '"' -> isInString = !isInString
                '\\' -> if (isInString) index += 1   // what follows does not end the string
                '[', '{' -> if (!isInString) depth += 1
                ']', '}' -> if (!isInString) depth -= 1
            }
            if (depth > MAXIMUM_DEPTH) {
                return true
            }
            index += 1
        }
        return false
    }

    /**
     * For people: a two-space indent, and a SPACE either side of the key colon, as Foundation's `JSONSerialization` writes it.
     * So the details of a tool card are the same text on both platforms, also in the transcript entries a host persists.
     * Numbers stay as they arrived.
     *
     * @return Null when [value] is nested too deep.
     */
    fun readable(value: JsonElement): String? = text(value, isReadable = true)

    /** On one line, without spaces. Null when [value] is nested too deep. */
    fun compact(value: JsonElement): String? = text(value, isReadable = false)

    private fun text(value: JsonElement, isReadable: Boolean): String? {
        val result = StringBuilder()
        return if (result.append(value, isReadable, 0)) result.toString() else null
    }

    private fun StringBuilder.append(value: JsonElement, isReadable: Boolean, depth: Int): Boolean = when (value) {
        is JsonPrimitive -> {
            if (value.isString) appendQuoted(value.content) else append(value.content)
            true
        }
        is JsonObject -> appendContainer("{", "}", value.entries.sortedBy { it.key }, isReadable, depth) { (key, child) ->
            appendQuoted(key)
            append(if (isReadable) " : " else ":")
            append(child, isReadable, depth + 1)
        }
        is JsonArray -> appendContainer("[", "]", value, isReadable, depth) { child -> append(child, isReadable, depth + 1) }
    }

    private fun <Item> StringBuilder.appendContainer(
        start: String,
        end: String,
        items: List<Item>,
        isReadable: Boolean,
        depth: Int,
        appendItem: (Item) -> Boolean,
    ): Boolean {
        if (depth >= MAXIMUM_DEPTH) {
            return false
        }
        append(start)
        items.forEachIndexed { index, item ->
            if (index > 0) {
                append(",")
            }
            if (isReadable) {
                append("\n").append("  ".repeat(depth + 1))
            }
            if (!appendItem(item)) {
                return false
            }
        }
        if (isReadable) {
            // Foundation leaves a blank line inside an empty container.
            append(if (items.isEmpty()) "\n\n" else "\n").append("  ".repeat(depth))
        }
        append(end)
        return true
    }

    private fun StringBuilder.appendQuoted(value: String) {
        append('"')
        for (character in value) {
            when (character) {
                '"' -> append("\\\"")
                '\\' -> append("\\\\")
                '\n' -> append("\\n")
                '\r' -> append("\\r")
                '\t' -> append("\\t")
                '\b' -> append("\\b")
                '\u000C' -> append("\\f")
                else -> if (character < ' ') append("\\u%04x".format(character.code)) else append(character)
            }
        }
        append('"')
    }
}
