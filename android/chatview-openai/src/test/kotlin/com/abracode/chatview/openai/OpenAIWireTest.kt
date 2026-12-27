package com.abracode.chatview.openai

// Port of Tests/OpenAITests/OpenAISSEParsingTests.swift, and of the tests of the splitter, of the errors and of the secrets
// in ChatHTTPClientTests.swift.

import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.buildJsonObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test

class OpenAIWireTest {

    private fun chunk(json: String) = OpenAIWire.parseChunk(OpenAIWire.parse(json)!!)

    @Test
    fun theTextAfterData() {
        assertEquals("{\"a\":1}", OpenAIWire.ssePayload("data: {\"a\":1}"))
        assertEquals("the space is optional", "[DONE]", OpenAIWire.ssePayload("data:[DONE]"))
        assertEquals("only spaces, tabs and CR go", "a \u00A0", OpenAIWire.ssePayload("data:  \t a \u00A0 \t\r"))
        assertEquals("", OpenAIWire.ssePayload("data: \r"))
        for (line in listOf("", "event: message", ": a comment", "id: 42")) {
            assertNull(line, OpenAIWire.ssePayload(line))
        }
    }

    @Test
    fun chunks() {
        val content = chunk("""{"choices":[{"index":0,"delta":{"content":"Hello"},"finish_reason":null}]}""")
        assertEquals("Hello", content.content)
        assertNull(content.reasoning)
        assertNull(content.finishReason)
        assertEquals("a", chunk("""{"choices":[{"delta":{"reasoning_content":"a"}}]}""").reasoning)
        assertEquals("b", chunk("""{"choices":[{"delta":{"reasoning_content":null,"reasoning":"b"}}]}""").reasoning)
        assertEquals("stop", chunk("""{"choices":[{"finish_reason":"stop"}]}""").finishReason)
        val call = chunk("""{"choices":[{"delta":{"tool_calls":[{"index":2,"id":"c","function":{"name":"n","arguments":"{"}}]}}]}""")
            .toolCalls.single()
        assertEquals(listOf(2, "c", "n", "{"), listOf(call.index, call.id, call.name, call.arguments))
        for (odd in listOf("{}", """{"choices":5}""", """{"choices":[5]}""", """{"choices":[{"delta":{"content":5,"tool_calls":[7]}}]}""")) {
            assertNull(odd, chunk(odd).content)
        }
    }

    @Test
    fun usage() {
        fun used(json: String) = chunk("""{"choices":[],"usage":$json}""").usage?.used
        assertEquals(141, used("""{"prompt_tokens":100,"completion_tokens":40,"total_tokens":141}"""))
        assertEquals(140, used("""{"prompt_tokens":100,"completion_tokens":40}"""))
        assertEquals(100, used("""{"prompt_tokens":100.0}"""))
        assertNull(used("{}"))
        assertNull(used("null"))
    }

    @Test
    fun modelsList() {
        fun ids(text: String) = OpenAIWire.parseModelsList(text.toByteArray())
        assertEquals(listOf("llama-3.1", "qwen"), ids("""{"object":"list","data":[{"id":"llama-3.1"},{"name":"x"},{"id":"qwen"}]}"""))
        for (odd in listOf("not json", "", "[]", """{"data":"nope"}""")) {
            assertEquals(odd, emptyList<String>(), ids(odd))
        }
    }

    @Test
    fun aMaximumOfZeroTokensIsLeftOut() {
        fun body(value: Int) = OpenAIWire.chatRequestBody("m", emptyList(), buildJsonObject { put("max_tokens", JsonPrimitive(value)) })
        assertFalse("max_tokens" in body(0))
        assertEquals(JsonPrimitive(256), body(256)["max_tokens"])
    }

    @Test
    fun argumentsForPeople() {
        assertEquals("{\n  \"a\" : 1,\n  \"b\" : 2\n}", OpenAIWire.prettyArguments(" {\"b\":2,\"a\":1}\n"))
        assertEquals("a part of one", "{\"city\":", OpenAIWire.prettyArguments("{\"city\":"))
        assertNull(OpenAIWire.prettyArguments("   "))
        val deep = "[".repeat(100_000) + "]".repeat(100_000)
        assertEquals(deep, OpenAIWire.prettyArguments(deep))
    }

    @Test
    fun whatIsAnErrorInAPiece() {
        fun message(json: String) = OpenAIWire.errorInAnswer(OpenAIWire.parse("{$json}")!!)?.message
        for (none in listOf(
            "", "\"error\":null", "\"error\":false", "\"error\":true", "\"error\":5", "\"error\":[]", "\"error\":[\"a\"]",
            "\"error\":\"\"", "\"error\":\" \\n\"",
        )) {
            assertNull(none, message(none))
        }
        assertEquals("x", message("\"error\":\" x \""))
        assertEquals("m", message("""  "error":{"message":" m ","code":1}"""))
        assertEquals("""{"code":1,"message":""}""", message(""""error":{"message":"","code":1}"""))
        assertEquals("""{"code":"a/b","message":5}""", message(""""error":{"message":5,"code":"a/b"}"""))
        assertEquals("{}", message("\"error\":{}"))
        fun long(length: Int) = OpenAIWire.errorInAnswer(JsonObject(mapOf("error" to JsonPrimitive("y".repeat(length)))))!!
        assertEquals(8192, long(9000).message.length)
        assertTrue(long(9000).isCut)
        assertFalse(long(8192).isCut)
        // The limit counts characters: one outside the BMP is two chars of a Kotlin string, and is never cut in half.
        val wide = OpenAIWire.errorInAnswer(JsonObject(mapOf("error" to JsonPrimitive("a" + "\uD83D\uDE00".repeat(8192)))))!!
        assertTrue(wide.isCut)
        assertEquals("a" + "\uD83D\uDE00".repeat(8191), wide.message)
        assertFalse(OpenAIWire.errorInAnswer(JsonObject(mapOf("error" to JsonPrimitive("\uD83D\uDE00".repeat(8192)))))!!.isCut)
    }

    @Test
    fun aRefusalCutInsideACharacterKeepsItsText() {
        // One byte, then characters of two, three and four bytes, cut at every byte.
        val whole = "a\u00E9\u20AC\uD83D\uDE00"
        val body = whole.toByteArray()
        val lengths = listOf(0, 1, 1, 2, 2, 2, 3, 3, 3, 3, 5)
        lengths.forEachIndexed { count, length ->
            val text = whole.take(length)
            val expected = if (text.isEmpty()) "openai-sse HTTP 500" else "openai-sse HTTP 500: $text"
            assertEquals("$count bytes", expected, OpenAIWire.errorText(body.copyOf(count), 500))
        }
        assertEquals("openai-sse HTTP 500: a\uFFFDb", OpenAIWire.errorText(byteArrayOf(0x61, 0xE9.toByte(), 0x62), 500))
    }

    // MARK: - Secrets

    @Test
    fun partsOfTheAddressAreTakenOut() {
        val query = "version=2&code=s%2Fcret+word%21&t=short"
        val secrets = OpenAISecrets("", "http://a.example/v1?$query#top")
        for (said in listOf(
            query, "code=s%2Fcret+word%21", "s%2Fcret+word%21", "s/cret word!", "s\\/cret word!", "s%2Fcret%20word!",
            "s%2fcret+word%21", "s%2fcret%20word!", "version=2",
        )) {
            assertEquals(said, "no ....", secrets.removed("no $said.", isCut = false))
        }
        assertEquals("too short", secrets.removed("too short", isCut = false))
        // One that begins like another leaves nothing of it.
        assertEquals("...", OpenAISecrets("", "http://a?a=longvalue&b=longvalue42").removed("longvalue42", isCut = false))
        // Such a part can begin like a common word, so its beginning goes only from a text that was cut.
        val version = OpenAISecrets("", "http://a?api-version=2024-10-21")
        assertEquals("Missing parameter api-version", version.removed("Missing parameter api-version", isCut = false))
        assertEquals("Missing parameter ...", version.removed("Missing parameter api-version", isCut = true))
        // The longest beginning goes, also when another secret begins as it ends.
        val two = OpenAISecrets("abcdEFGHIJKLMNOP", "http://a?t=zzzzabcdQQ")
        assertEquals("x ...", two.removed("x zzzzabcd", isCut = true))
        assertEquals("the key's beginning always goes", "x zzzz...", two.removed("x zzzzabcd", isCut = false))
    }

    // MARK: - The splitter

    private fun split(vararg pieces: ByteArray, limit: Int = ChatLineSplitter.MAXIMUM_LINE_SIZE): List<String> {
        val splitter = ChatLineSplitter(limit)
        return pieces.flatMap { splitter.add(it) } + listOfNotNull(splitter.finish())
    }

    @Test
    fun everyCutGivesTheSameLines() {
        val bytes = "one\ntwo\r\n\r\nthr\u00E9\uD83D\uDE00e\rfour\u2028still four\n\nlast".toByteArray()
        val expected = listOf("one", "two", "thr\u00E9\uD83D\uDE00e", "four\u2028still four", "last")
        for (first in 0..bytes.size) {
            for (second in first..bytes.size) {
                val lines = split(bytes.copyOf(first), bytes.copyOfRange(first, second), bytes.copyOfRange(second, bytes.size))
                assertEquals("cut at $first and $second", expected, lines)
            }
        }
    }

    @Test
    fun anUnfinishedLineIsHeldBack() {
        val splitter = ChatLineSplitter()
        assertEquals(emptyList<String>(), splitter.add("data: a".toByteArray()))
        assertEquals(listOf("data: ab"), splitter.add("b\nc".toByteArray()))
        assertEquals("c", splitter.finish())
        assertNull(splitter.finish())
    }

    @Test
    fun aLineHasALimit() {
        assertEquals(listOf("12345", "12345"), split("12345\n123".toByteArray(), "45\n".toByteArray(), limit = 5))
        assertThrows(ChatHttpException::class.java) { split("123".toByteArray(), "456".toByteArray(), limit = 5) }
        assertThrows(ChatHttpException::class.java) { split("123456\n".toByteArray(), limit = 5) }
    }

    @Test
    fun bytesThatAreNoTextAreReplaced() {
        assertEquals(listOf("a\uFFFDb"), split(byteArrayOf(0x61, 0xFF.toByte(), 0x62, 0x0A)))
    }
}
