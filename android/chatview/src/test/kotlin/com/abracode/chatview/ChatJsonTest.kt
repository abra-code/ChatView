package com.abracode.chatview

import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonPrimitive
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Test

class ChatJsonTest {

    private val value = Json.parseToJsonElement(
        """{"b":[1,2.50,"a/b\"\u0001"],"a":{"y":null,"x":true},"empty":{},"none":[]}""",
    )

    @Test
    fun compactTextHasItsKeysSorted() {
        assertEquals(
            """{"a":{"x":true,"y":null},"b":[1,2.50,"a/b\"\u0001"],"empty":{},"none":[]}""",
            ChatJson.compact(value),
        )
    }

    @Test
    fun readableTextIsFoundations() {
        assertEquals(
            """
            {
              "a" : {
                "x" : true,
                "y" : null
              },
              "b" : [
                1,
                2.50,
                "a/b\"\u0001"
              ],
              "empty" : {

              },
              "none" : [

              ]
            }
            """.trimIndent(),
            ChatJson.readable(value),
        )
    }

    @Test
    fun onlyArraysAndObjectsAreRead() {
        assertEquals(value, ChatJson.parse(ChatJson.readable(value)!!))
        for (other in listOf("", "5", "\"a\"", "null", "{\"a\":", "[1,]", "[1] 2", "no")) {
            assertNull(other, ChatJson.parse(other))
        }
    }

    @Test
    fun whatIsNestedTooDeepIsNeitherReadNorWritten() {
        fun nested(depth: Int) = "[".repeat(depth) + "]".repeat(depth)
        assertNotNull(ChatJson.parse(nested(64)))
        assertNull(ChatJson.parse(nested(65)))
        assertNull(ChatJson.parse(nested(100_000)))
        assertNull(ChatJson.parse("{\"a\":".repeat(100_000) + "1" + "}".repeat(100_000)))
        // Brackets in a string, also after an escaped quote, are text.
        val text = "[\"\\\"" + "[".repeat(100) + "\\\\\"]"
        assertEquals("\"" + "[".repeat(100) + "\\", ((ChatJson.parse(text) as JsonArray).single() as JsonPrimitive).content)

        var value: JsonElement = JsonArray(emptyList())
        repeat(63) { value = JsonArray(listOf(value)) }
        assertNotNull(ChatJson.compact(value))
        assertNull(ChatJson.compact(JsonArray(listOf(value))))
        assertNull(ChatJson.readable(JsonArray(listOf(value))))
    }
}
