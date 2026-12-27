package com.abracode.chatview.openai

// Port of Tests/OpenAITests/OpenAITransportTests.swift and of the transport's part of ChatHTTPClientTests.swift: the
// transport over a scripted client. UrlConnectionHttpClientTest covers the real one.

import com.abracode.chatview.ChatCommand
import com.abracode.chatview.ChatEvent
import com.abracode.chatview.ChatMessage
import com.abracode.chatview.ChatRole
import com.abracode.chatview.ToolCallModel
import com.abracode.chatview.openai.ScriptedClient.End
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.awaitCancellation
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.put
import kotlinx.serialization.json.putJsonObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class OpenAITransportTest {

    private val done = "[DONE]"
    private val key = "sk-ab/cd+ef=0123456789"

    private fun content(text: String) = """{"choices":[{"delta":{"content":"$text"}}]}"""

    // MARK: - Streaming

    @Test
    fun anAnswerArrivesWithItsUsage() = runBlocking {
        val client = ScriptedClient(
            """{"choices":[{"delta":{"role":"assistant","content":"Hello"},"finish_reason":null}]}""",
            """{"error":null,"choices":[{"delta":{"content":" world"},"finish_reason":null}]}""",
            """{"choices":[{"delta":{},"finish_reason":"stop"}]}""",
            """{"choices":[],"usage":{"prompt_tokens":3,"completion_tokens":2,"total_tokens":5}}""",
            done,
        )
        val transport = transport(client)
        transport.start()
        transport.send(ChatCommand.Prompt("hello"))
        val events = transport.eventsUntil { it is ChatEvent.MessageEnd }

        val ready = events.first() as ChatEvent.SessionReady
        assertEquals("openai-sse", ready.sessionID)
        assertEquals("m", ready.configOptions.single().currentValue)
        assertEquals(ChatRole.AGENT, events.filterIsInstance<ChatEvent.MessageStart>().single().role)
        assertEquals("Hello world", events.text)
        assertEquals(5, events.filterIsInstance<ChatEvent.Usage>().single().usage.used)
        assertEquals("stop", events.stopReason)
        assertEquals(listOf("user", "assistant"), transport.roles)
        assertEquals(listOf("hello", "Hello world"), transport.texts)
        assertEquals("what follows [DONE] is not waited for", 1, client.stopped.get())
    }

    @Test
    fun anAnswerInSingleBytes() = runBlocking {
        val said = "Gr\u00FC\u00DFe \uD83D\uDE00"
        val bytes = "data: ${content(said)}\r\n\r\ndata: [DONE]\r\n\r\n".toByteArray().map { byteArrayOf(it) }
        val events = transport(ScriptedClient(bytes)).turn()
        assertEquals(said, events.text)
        assertEquals("stop", events.stopReason)
    }

    @Test
    fun unicodeLineSeparatorsDoNotEndALine() = runBlocking {
        for (separator in listOf("\u2028", "\u2029", "\u0085")) {
            assertEquals("one${separator}two end", transport(ScriptedClient(content("one${separator}two"), content(" end"))).turn().text)
        }
    }

    @Test
    fun reasoningIsAThoughtBeforeTheMessage() = runBlocking {
        val client = ScriptedClient("""{"choices":[{"delta":{"reasoning_content":"Let me think"}}]}""", content("Answer"), done)
        val events = transport(client).turn()
        assertEquals(
            listOf(
                ChatEvent.ThoughtDelta("openai-thought-1", "Let me think"),
                ChatEvent.MessageStart("openai-msg-1", ChatRole.AGENT),
                ChatEvent.MessageDelta("openai-msg-1", "Answer"),
                ChatEvent.MessageEnd("openai-msg-1", "stop"),
            ),
            events,
        )
    }

    @Test
    fun toolCallsAreCompletedCardsAndANotice() = runBlocking {
        val client = ScriptedClient(
            """{"choices":[{"delta":{"tool_calls":[{"index":1,"function":{"arguments":"{"}}]}}]}""",
            """{"choices":[{"delta":{"tool_calls":[{"index":0,"id":"call_1","function":{"name":"get_time","arguments":"{\"tz\":"}}]}}]}""",
            """{"choices":[{"delta":{"tool_calls":[{"index":0,"function":{"arguments":"\"UTC\"}"}}]}}]}""",
            """{"choices":[{"delta":{},"finish_reason":"tool_calls"}]}""",
            done,
        )
        val events = transport(client).turn("what time is it")
        val (first, second) = events.filterIsInstance<ChatEvent.ToolCall>().map { it.call }
        assertEquals("call_1", first.id)
        assertEquals("get_time", first.title)
        assertEquals(ToolCallModel.Status.COMPLETED, first.status)
        assertEquals("{\n  \"tz\" : \"UTC\"\n}", first.rawInput)
        assertEquals("openai-tool-1", second.id)
        assertEquals("Tool call", second.title)
        assertEquals("{", second.rawInput)
        assertTrue(events.filterIsInstance<ChatEvent.System>().single().text.contains("does not execute"))
        assertEquals("tool_calls", events.stopReason)
    }

    // MARK: - The request

    @Test
    fun theRequest() = runBlocking {
        val client = ScriptedClient(content("a"), done)
        val transport = transport(client) {
            put("apiKey", "key")
            put("systemPrompt", "Be brief")
            putJsonObject("params") {
                put("temperature", 0.5)
                put("max_tokens", 0)
                put("model", "not this one")
            }
        }
        transport.turn("one")
        transport.turn("two")
        val request = client.requests.last()
        assertEquals("POST", request.method)
        assertEquals("http://stub.local/v1/chat/completions", request.url)
        assertEquals(
            mapOf("Content-Type" to "application/json", "Accept" to "text/event-stream", "Authorization" to "Bearer key"),
            request.headers,
        )
        val body = OpenAIWire.parse(String(request.body!!))!!
        assertEquals(setOf("temperature", "model", "messages", "stream", "stream_options"), body.keys)
        assertEquals("m", (body["model"] as JsonPrimitive).content)
        val messages = (body["messages"] as JsonArray).map { message ->
            (message as JsonObject).values.joinToString(": ") { (it as JsonPrimitive).content }
        }
        assertEquals(listOf("system: Be brief", "user: one", "assistant: a", "user: two"), messages)
    }

    @Test
    fun theModelIsFoundAtTheServer() = runBlocking {
        val list = """{"object":"list","data":[{"id":"first"},{"id":"second"}]}""".toByteArray()
        for (model in listOf("auto", "")) {
            val client = ScriptedClient(listOf(list.copyOf(20), list.copyOfRange(20, list.size)))
            val transport = transport(client) { put("model", model) }
            transport.start()
            val ready = transport.eventsUntil { it is ChatEvent.SessionReady }.single() as ChatEvent.SessionReady
            assertEquals("first", ready.configOptions.single().currentValue)
            val request = client.requests.single()
            assertEquals("GET", request.method)
            assertEquals("http://stub.local/v1/models", request.url)
            assertEquals(mapOf("Accept" to "application/json"), request.headers)
            assertNull(request.body)
        }
    }

    @Test
    fun withoutAModelAutoIsSentAndTheAddressIsNotLogged() = runBlocking {
        val logger = WarningLogger()
        val transport = transport(ScriptedClient(status = 404), logger) {
            put("baseURL", "https://api.example.com/s3cret/v1?key=s3cret")
            put("model", "auto")
        }
        transport.start()
        val ready = transport.eventsUntil { true }.single() as ChatEvent.SessionReady
        assertEquals("auto", ready.configOptions.single().currentValue)
        val warning = logger.warnings.single()
        assertTrue(warning, warning.contains("from api.example.com;"))
        assertFalse(warning, warning.contains("s3cret"))
    }

    @Test
    fun stopEndsAStartThatWaits() = runBlocking {
        val isAsked = CompletableDeferred<Unit>()
        val transport = transport({ isAsked.complete(Unit); awaitCancellation() }) { put("model", "auto") }
        val start = launch { transport.start() }
        isAsked.await()
        transport.stop()
        withTimeout(5_000) { start.join() }
        assertFalse("the caller itself was not canceled", start.isCancelled)
        assertTrue(transport.events.receiveCatching().isClosed)
    }

    // MARK: - Errors

    @Test
    fun aRefusalShowsTheServersMessageAndTakesThePromptBack() = runBlocking {
        val body = """{"error":{"message":"context length exceeded"}}""".toByteArray()
        val transport = transport(ScriptedClient(listOf(body.copyOf(9), body.copyOfRange(9, body.size)), status = 400))
        val events = transport.turn()
        assertEquals("openai-sse HTTP 400: context length exceeded", events.error)
        assertEquals("error", events.stopReason)
        assertEquals(emptyList<String>(), transport.texts)
    }

    @Test
    fun aRefusalWithoutEndIsReadUpToTheLimit() = runBlocking {
        val client = ScriptedClient(listOf(ByteArray(10_000) { 'a'.code.toByte() }), status = 502, end = End.Hang)
        assertEquals("openai-sse HTTP 502: " + "a".repeat(8192), transport(client).turn().error)
        assertEquals(1, client.stopped.get())
    }

    @Test
    fun aLostConnectionKeepsTheText() = runBlocking {
        val transport = transport(ScriptedClient(content("partial"), end = End.Fail("The connection was lost, $key."))) { put("apiKey", key) }
        val events = transport.turn()
        assertEquals("partial", events.text)
        assertEquals("openai-sse request failed: The connection was lost, ....", events.error)
        assertEquals("error", events.stopReason)
        assertEquals(listOf("hi", "partial"), transport.texts)
    }

    @Test
    fun anErrorInsideAnAnswerEndsItAndKeepsTheText() = runBlocking {
        // The answer does not end by itself: the transport gives it up.
        val client = ScriptedClient(
            content("Half"),
            """{"error":null,"choices":[{"delta":{"content":"."}}]}""",
            """{"choices":[{"delta":{"tool_calls":[{"index":0,"function":{"name":"x"}}]}}]}""",
            """{"error":{"message":"no $key","code":500},"choices":[{"delta":{"content":"not shown"}}],"usage":{"total_tokens":5}}""",
            done, content("nor this"),
            end = End.Hang,
        )
        val transport = transport(client) { put("apiKey", key) }
        val events = transport.turn()
        assertEquals("Half.", events.text)
        assertEquals("start, two pieces, the error and the end: no tool card, no usage", 5, events.size)
        assertEquals(ChatEvent.Error("openai-sse: the server ended the answer with an error: no ...", recoverable = true), events[3])
        assertEquals("error", events.stopReason)
        assertEquals(listOf("hi", "Half."), transport.texts)
        assertEquals(1, client.stopped.get())
    }

    @Test
    fun anErrorInsteadOfAnAnswerTakesThePromptBack() = runBlocking {
        val transport = transport(ScriptedClient("""{"choices":[{"delta":{"reasoning_content":"Hm"}}]}""", """{"error":"too long"}"""))
        assertEquals("openai-sse: the server ended the answer with an error: too long", transport.turn().error)
        assertEquals("thoughts alone are no text", emptyList<String>(), transport.texts)
    }

    @Test
    fun aRefusalDoesNotShowTheKey() = runBlocking {
        suspend fun refusal(body: String, apiKey: String = key): String =
            transport(ScriptedClient(listOf(body.toByteArray()), status = 401)) { put("apiKey", apiKey) }.turn().error!!
        for (written in listOf(key, "sk-ab\\/cd+ef=0123456789", "sk-ab%2Fcd%2Bef%3D0123456789", "sk-ab%2fcd%2bef%3d0123456789")) {
            assertEquals("openai-sse HTTP 401: bad key ...!", refusal("bad key $written!"))
            assertEquals("openai-sse HTTP 401: bad key ...", refusal("""{"error":{"message":"bad key $written"}}"""))
        }
        // The limit cuts the key; three characters of it are the same in many keys.
        assertEquals("openai-sse HTTP 401: " + "x".repeat(8180) + "...", refusal("x".repeat(8180) + key))
        assertEquals("openai-sse HTTP 401: " + "x".repeat(8189) + "sk-", refusal("x".repeat(8189) + key))
        assertEquals("a short key is a word", "openai-sse HTTP 401: none of it", refusal("none of it", apiKey = "none"))
    }

    // MARK: - Cancel

    @Test
    fun stopKeepsWhatHasArrived() = runBlocking {
        val client = ScriptedClient(content("streaming"), end = End.Hang)
        val transport = transport(client)
        transport.send(ChatCommand.Prompt("hi"))
        transport.eventsUntil { it is ChatEvent.MessageDelta }
        transport.send(ChatCommand.Cancel)
        assertEquals(listOf(ChatEvent.MessageEnd("openai-msg-1", "cancelled")), transport.eventsUntil { it is ChatEvent.MessageEnd })
        assertEquals(listOf("hi", "streaming"), transport.texts)
        assertEquals(1, client.stopped.get())
    }

    @Test
    fun aStopAtOnceStillEndsTheTurn() = runBlocking {
        repeat(200) {
            val transport = transport(ScriptedClient(end = End.Hang))
            transport.send(ChatCommand.Prompt("hi"))
            transport.send(ChatCommand.Cancel)
            assertEquals("cancelled", transport.eventsUntil { it is ChatEvent.MessageEnd }.stopReason)
            assertEquals("the prompt stays", listOf("hi"), transport.texts)
            transport.stop()
        }
    }

    @Test
    fun aSecondPromptEndsTheFirstTurn() = runBlocking {
        val transport = transport(ScriptedClient(content("one"), end = End.Hang))
        transport.send(ChatCommand.Prompt("first"))
        transport.eventsUntil { it is ChatEvent.MessageDelta }
        transport.send(ChatCommand.Prompt("second"))
        val ends = mutableListOf<ChatEvent>()
        transport.eventsUntil { event ->
            if (event is ChatEvent.MessageEnd) ends.add(event)
            ends.isNotEmpty() && transport.history.size == 3
        }
        assertEquals(listOf<ChatEvent>(ChatEvent.MessageEnd("openai-msg-1", "cancelled")), ends)
        assertEquals("the answer stands after its own prompt", listOf("first", "one", "second"), transport.texts)
        transport.stop()
    }

    // MARK: - A restored conversation

    private fun message(id: String, role: ChatRole, text: String) = ChatMessage(id = id, role = role, text = text)

    @Test
    fun primedMessagesReplaceTheHistory() = runBlocking {
        val transport = transport(ScriptedClient(content("a2"), done))
        transport.primeHistory(listOf(message("0", ChatRole.LOCAL, "old")))
        transport.primeHistory(
            listOf(
                message("1", ChatRole.LOCAL, "q1"),
                message("2", ChatRole.AGENT, "a1"),
                message("3", ChatRole.SYSTEM, "a note"),
                message("4", ChatRole.REMOTE, "other party"),
                message("5", ChatRole.AGENT, ""),
            ),
        )
        assertEquals(listOf("user", "assistant", "system", "user"), transport.roles)
        transport.turn("q2")
        assertEquals(listOf("q1", "a1", "a note", "other party", "q2", "a2"), transport.texts)
        transport.primeHistory(emptyList())
        assertEquals(emptyList<String>(), transport.texts)
    }

    @Test
    fun aTurnOfTheConversationBeforeEndsWithoutAWord() = runBlocking {
        val client = ScriptedClient(content("stale"), end = End.Hang)
        val transport = transport(client)
        transport.send(ChatCommand.Prompt("mid"))
        transport.eventsUntil { it is ChatEvent.MessageDelta }
        transport.primeHistory(listOf(message("2", ChatRole.AGENT, "B")))
        withTimeout(5_000) {
            while (client.stopped.get() == 0) {
                delay(5)
            }
        }
        delay(50)
        transport.stop()
        assertTrue("no event after the prime", transport.events.receiveCatching().isClosed)
        assertEquals(listOf("B"), transport.texts)
    }

    @Test
    fun aContinuedTurnTakesNoIdOfTheTranscript() = runBlocking {
        val transport = transport(ScriptedClient("""{"choices":[{"delta":{"reasoning":"hm"}}]}""", content("ok"), done))
        // Only the ids of messages and thoughts come from the counter, and a thought can have no message.
        transport.reserveIDs(listOf("user-7", "openai-msg-1", "openai-thought-5", "openai-tool-99", "openai-msg-x"))
        transport.reserveIDs(listOf("openai-msg-2"))
        val events = transport.turn()
        assertEquals("openai-thought-6", (events[0] as ChatEvent.ThoughtDelta).itemID)
        assertEquals("openai-msg-6", (events[1] as ChatEvent.MessageStart).itemID)
        assertEquals("openai-msg-6", (events.last() as ChatEvent.MessageEnd).itemID)
    }

    // MARK: - The address and the key

    @Test
    fun thePathGoesBeforeTheQuery() = runBlocking {
        for ((base, address) in listOf(
            "http://stub.local/v1" to "http://stub.local/v1/chat/completions",
            "http://stub.local" to "http://stub.local/chat/completions",
            "HTTP://stub.local:8080/v1//" to "http://stub.local:8080/v1/chat/completions",
            "http://stub.local/v1/?api-version=2/3&x=a@b?" to "http://stub.local/v1/chat/completions?api-version=2/3&x=a@b?",
            "http://stub.local?a=1#top?b" to "http://stub.local/chat/completions?a=1",
            "https://[2001:db8::1]:8443/v1" to "https://[2001:db8::1]:8443/v1/chat/completions",
            "http://my_server/a b/\u00FC%20\r\nX: 1" to "http://my_server/a%20b/%C3%BC%20%0D%0AX:%201/chat/completions",
            "http://b\u00FCcher.example" to "http://xn--bcher-kva.example/chat/completions",
        )) {
            val client = ScriptedClient(content("a"), done)
            transport(client) { put("baseURL", base) }.turn()
            assertEquals(address, client.requests.single().url)
        }
    }

    private fun refusal(base: String): String = try {
        transport { put("baseURL", base) }
        ""
    } catch (error: IllegalArgumentException) {
        error.message!!
    }

    @Test
    fun anAddressThatCannotBeUsedIsRefusedWithoutShowingIt() {
        for (base in listOf(
            "s3cret", "file:///s3cret", "http://", "http:///s3cret", "http://[broken/v1?key=s3cret", "http://a b/s3cret",
            "http://a:s3cret/v1", "http://a:0/v1", "http://a:65536/v1", "http://a:+80/v1", "http://a%0D%0As3cret/v1",
            "http://127.0.0.1\\s3cret.example/v1", "http://[::1]s3cret/v1", "http://[127.0.0.1]/v1",
        )) {
            assertEquals(base, "transport.baseURL is not a valid URL; it has to look like http://127.0.0.1:8080/v1", refusal(base))
        }
        for (base in listOf(
            "http://s3cret@a.example/v1", "http://a:s3cret@a.example/v1", "http://:s3cret@a.example", "https://a@b@a.example?x",
            "http://user:s3cret@[broken/v1?key=s3cret", "http://127.0.0.1\\@s3cret.example/v1",
        )) {
            assertEquals(base, "transport.baseURL has a user name or a password in it; use transport.apiKey", refusal(base))
        }
        for (base in listOf("http://a.example/@me/v1", "http://a.example?to=a@b.example")) {
            assertEquals(base, "", refusal(base))
        }
        assertTrue(refusal("").contains("is required"))
    }

    @Test
    fun aKeyOverHttpToAPublicAddressIsWarnedAbout() {
        fun warnings(base: String, apiKey: String = "s3cret"): List<String> {
            val logger = WarningLogger()
            transport(logger = logger) {
                put("baseURL", base)
                put("apiKey", apiKey)
            }
            return logger.warnings
        }
        for ((base, host) in listOf(
            "http://api.example.com/v1?key=s3cret" to "api.example.com",
            "HTTP://8.8.8.8:8080/v1" to "8.8.8.8",
            "http://[2001:db8::1]:8080/v1" to "2001:db8::1",
        )) {
            val warning = warnings(base).single()
            assertTrue(warning, warning.contains(host))
            assertFalse(warning, warning.contains("s3cret"))
        }
        for (base in listOf(
            "http://127.0.0.1:8080/v1", "http://localhost:8080/v1", "http://[::1]:8080/v1", "http://[fd00::1]/v1",
            "http://192.168.1.5/v1", "http://mac.local/v1", "https://api.example.com/v1", "HTTPS://8.8.8.8/v1",
        )) {
            assertEquals(base, emptyList<String>(), warnings(base))
        }
        assertEquals(emptyList<String>(), warnings("http://api.example.com/v1", apiKey = ""))
    }
}
