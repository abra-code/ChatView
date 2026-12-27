package com.abracode.chatview.openai

// Port of the parsing half of Sources/OpenAI/OpenAIChatTransport.swift: what goes to the server and what comes back.

import com.abracode.chatview.ChatJson
import com.abracode.chatview.UsageInfo
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.booleanOrNull
import kotlinx.serialization.json.doubleOrNull
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.put
import kotlinx.serialization.json.putJsonObject

internal object OpenAIWire {

    /** What one streamed piece brings. */
    class Chunk(
        val content: String? = null,
        val reasoning: String? = null,
        val toolCalls: List<ToolCallFragment> = emptyList(),
        val finishReason: String? = null,
        val usage: UsageInfo? = null,
    )

    /** A piece of a tool call. The pieces of one call have the same [index]. */
    class ToolCallFragment(val index: Int, val id: String?, val name: String?, val arguments: String?)

    /** What the server says when it gives up in the middle of an answer. */
    class Failure(val message: String, val isCut: Boolean)

    /** The most that is shown of what a server says in an error: bytes of a refusal, characters of an error in an answer. */
    const val ERROR_LIMIT = 8192

    /**
     * The text after an SSE `data:` field, without the spaces, tabs and CR around it. Null for any other line (event: / id: /
     * comment / blank).
     */
    fun ssePayload(line: String): String? =
        if (line.startsWith("data:")) line.substring("data:".length).trim(' ', '\t', '\r') else null

    /**
     * One chat.completion.chunk. The servers differ: some send `reasoning_content` and some `reasoning`, and the usage can
     * come in a last chunk without choices.
     */
    fun parseChunk(chunk: JsonObject): Chunk {
        val usage = (chunk["usage"] as? JsonObject)?.let(::parseUsage)
        val choice = (chunk["choices"] as? JsonArray)?.firstOrNull() as? JsonObject ?: return Chunk(usage = usage)
        val delta = choice["delta"] as? JsonObject ?: JsonObject(emptyMap())
        val toolCalls = (delta["tool_calls"] as? JsonArray).orEmpty().filterIsInstance<JsonObject>().map { call ->
            val function = call["function"] as? JsonObject
            ToolCallFragment(
                index = int(call["index"]) ?: 0,
                id = call.string("id"),
                name = function?.string("name"),
                arguments = function?.string("arguments"),
            )
        }
        return Chunk(
            content = delta.string("content"),
            reasoning = delta.string("reasoning_content") ?: delta.string("reasoning"),
            toolCalls = toolCalls,
            finishReason = choice.string("finish_reason"),
            usage = usage,
        )
    }

    /**
     * `total_tokens`, or else the sum of the other two. The server tells neither the size of the context window nor a cost.
     */
    fun parseUsage(usage: JsonObject): UsageInfo? {
        val used = int(usage["total_tokens"])
            ?: int(usage["prompt_tokens"])?.let { it + (int(usage["completion_tokens"]) ?: 0) }
        return used?.let { UsageInfo(used = it) }
    }

    /** The ids in the answer of GET /models: `{ data: [{ id }] }`. */
    fun parseModelsList(body: ByteArray): List<String> =
        (parse(String(body, Charsets.UTF_8))?.get("data") as? JsonArray).orEmpty()
            .mapNotNull { (it as? JsonObject)?.string("id") }

    /**
     * [params] first, so that the transport's own keys win. A `max_tokens` of 0 stands for "unlimited" and is left out, as
     * servers refuse it.
     */
    fun chatRequestBody(model: String, messages: List<JsonObject>, params: JsonObject): JsonObject = buildJsonObject {
        params.forEach { (key, value) ->
            if (key != "max_tokens" || int(value) != 0) {
                put(key, value)
            }
        }
        put("model", model)
        put("messages", JsonArray(messages))
        put("stream", true)
        putJsonObject("stream_options") { put("include_usage", true) }
    }

    /** The arguments of a tool call for people. As they came when they are not valid JSON. Null when there are none. */
    fun prettyArguments(raw: String): String? {
        val trimmed = raw.trim()
        if (trimmed.isEmpty()) {
            return null
        }
        return ChatJson.parse(trimmed)?.let(ChatJson::readable) ?: trimmed
    }

    /** Null when the chunk holds no error. Many servers have an `error` of null in every chunk. Of one without a message, all is shown. */
    fun errorInAnswer(chunk: JsonObject): Failure? {
        val error = chunk["error"]
        val text = when {
            error is JsonObject -> error.string("message")?.trim()?.takeIf { it.isNotEmpty() }
                ?: ChatJson.compact(error) ?: "unknown error"
            error is JsonPrimitive && error.isString -> error.content.trim()
            else -> ""
        }
        if (text.isEmpty()) {
            return null
        }
        // Counted in characters, as in Swift, so that a cut never splits one in two halves.
        val isCut = text.codePointCount(0, text.length) > ERROR_LIMIT
        return Failure(if (isCut) text.substring(0, text.offsetByCodePoints(0, ERROR_LIMIT)) else text, isCut)
    }

    /** The server's own message, `{ error: { message } }`, when the body has one, or else the body. */
    fun errorText(body: ByteArray, status: Int): String {
        // The read stops at a byte count, which can be inside a character. The rest of it is dropped here.
        val text = String(body, Charsets.UTF_8).removeSuffix("\uFFFD")
        val message = (parse(text)?.get("error") as? JsonObject)?.string("message") ?: text.trim()
        return if (message.isEmpty()) "openai-sse HTTP $status" else "openai-sse HTTP $status: $message"
    }

    /** Null when the text is no JSON object. */
    fun parse(text: String): JsonObject? = ChatJson.parse(text) as? JsonObject

    private fun JsonObject.string(key: String): String? = (this[key] as? JsonPrimitive)?.takeIf { it.isString }?.content

    /** Any number or Bool, cut to a whole number. */
    private fun int(value: JsonElement?): Int? {
        val number = (value as? JsonPrimitive)?.takeUnless { it.isString } ?: return null
        return number.booleanOrNull?.let { if (it) 1 else 0 } ?: number.doubleOrNull?.toInt()
    }
}
