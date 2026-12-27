package com.abracode.chatview.openai

import com.abracode.chatview.ChatCommand
import com.abracode.chatview.ChatEvent
import com.abracode.chatview.ChatLogLevel
import com.abracode.chatview.ChatLogger
import com.abracode.chatview.ChatTransportConfig
import kotlinx.coroutines.awaitCancellation
import kotlinx.coroutines.withTimeout
import kotlinx.serialization.json.JsonObjectBuilder
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.put
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.atomic.AtomicInteger

/** Answers every request with the same pieces. */
internal class ScriptedClient(
    private val pieces: List<ByteArray>,
    private val status: Int = 200,
    private val end: End = End.Finish,
) : ChatHttpClient {

    sealed interface End {
        data object Finish : End
        data class Fail(val message: String) : End
        data object Hang : End
    }

    constructor(vararg events: String, status: Int = 200, end: End = End.Finish) :
        this(events.map { "data: $it\n\n".toByteArray() }, status, end)

    val requests = CopyOnWriteArrayList<ChatHttpRequest>()

    /** How many answers were given up before their end. */
    val stopped = AtomicInteger()

    override suspend fun send(request: ChatHttpRequest): ChatHttpResponse {
        requests.add(request)
        return Answer()
    }

    private inner class Answer : ChatHttpResponse {
        override val status = this@ScriptedClient.status
        private val rest = ArrayDeque(pieces)
        private var isAtEnd = false

        override suspend fun nextPiece(): ByteArray? {
            rest.removeFirstOrNull()?.let { return it }
            when (end) {
                is End.Finish -> isAtEnd = true
                is End.Fail -> throw ChatHttpException(end.message)
                is End.Hang -> awaitCancellation()
            }
            return null
        }

        override fun close() {
            if (!isAtEnd) {
                stopped.incrementAndGet()
            }
        }
    }
}

internal class WarningLogger : ChatLogger {
    val warnings = CopyOnWriteArrayList<String>()

    override fun log(message: String, level: ChatLogLevel) {
        if (level == ChatLogLevel.WARNING) {
            warnings.add(message)
        }
    }
}

internal fun transport(
    client: ChatHttpClient = ScriptedClient(),
    logger: ChatLogger = WarningLogger(),
    settings: JsonObjectBuilder.() -> Unit = {},
): OpenAIChatTransport {
    val config = buildJsonObject {
        put("baseURL", "http://stub.local/v1")
        put("model", "m")
        settings()
    }
    return OpenAIChatTransport(ChatTransportConfig("openai-sse", config), logger, client)
}

/** The events up to the first that [isLast] accepts. */
internal suspend fun OpenAIChatTransport.eventsUntil(isLast: (ChatEvent) -> Boolean): List<ChatEvent> = withTimeout(5_000) {
    val collected = mutableListOf<ChatEvent>()
    for (event in events) {
        collected.add(event)
        if (isLast(event)) {
            break
        }
    }
    collected
}

/** Sends one prompt, and returns the events up to the end of its turn. */
internal suspend fun OpenAIChatTransport.turn(prompt: String = "hi"): List<ChatEvent> {
    send(ChatCommand.Prompt(prompt))
    return eventsUntil { it is ChatEvent.MessageEnd }
}

internal val List<ChatEvent>.text: String get() = filterIsInstance<ChatEvent.MessageDelta>().joinToString("") { it.text }
internal val List<ChatEvent>.error: String? get() = filterIsInstance<ChatEvent.Error>().firstOrNull()?.message
internal val List<ChatEvent>.stopReason: String? get() = (lastOrNull() as? ChatEvent.MessageEnd)?.stopReason

internal val OpenAIChatTransport.roles: List<String> get() = history.map { (it["role"] as JsonPrimitive).content }
internal val OpenAIChatTransport.texts: List<String> get() = history.map { (it["content"] as JsonPrimitive).content }
