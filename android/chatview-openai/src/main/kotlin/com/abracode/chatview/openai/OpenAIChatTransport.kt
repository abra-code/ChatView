package com.abracode.chatview.openai

// Port of Sources/OpenAI/OpenAIChatTransport.swift - the `openai-sse` transport: any server with an OpenAI-compatible
// /v1/chat/completions. The server keeps nothing between two turns, so the whole conversation goes out with each prompt, and
// is owned here. The Swift file is normative for anything left unstated here.

import com.abracode.chatview.ChatCommand
import com.abracode.chatview.ChatEvent
import com.abracode.chatview.ChatHost
import com.abracode.chatview.ChatLogLevel
import com.abracode.chatview.ChatLogger
import com.abracode.chatview.ChatMessage
import com.abracode.chatview.ChatRole
import com.abracode.chatview.ChatTransport
import com.abracode.chatview.ChatTransportConfig
import com.abracode.chatview.SessionConfigOption
import com.abracode.chatview.ToolCallModel
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.DelicateCoroutinesApi
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.async
import kotlinx.coroutines.cancel
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.channels.ReceiveChannel
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.launch
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.put
import java.util.TreeMap
import kotlin.coroutines.cancellation.CancellationException

/**
 * `transport` config: `baseURL` (the OpenAI-compatible endpoint, required, e.g. "http://127.0.0.1:8080/v1"; what follows a "?"
 * stays at the end of each address, and one with a user name or a password is refused), `model` (default "auto": the first
 * of /models), `apiKey` (default "": no Authorization header), `systemPrompt` (default "": no system message), and `params`
 * (merged into the request body as they are, e.g. temperature / max_tokens; a max_tokens of 0 is "unlimited" and left out).
 */
internal class OpenAIChatTransport(
    config: ChatTransportConfig,
    private val logger: ChatLogger,
    private val client: ChatHttpClient = UrlConnectionHttpClient(),
) : ChatTransport {

    private val channel = Channel<ChatEvent>(Channel.UNLIMITED)
    override val events: ReceiveChannel<ChatEvent> get() = channel

    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)

    private val address: OpenAIAddress
    private val apiKey = config.string("apiKey").orEmpty()
    private val secrets: OpenAISecrets
    private val systemPrompt = config.string("systemPrompt").orEmpty()
    private val params = config.dictionary("params") ?: JsonObject(emptyMap())

    private val lock = Any()
    private var conversation = listOf<JsonObject>()   // the wire history (role / content)
    private var model = config.string("model").orEmpty().ifEmpty { AUTO }   // AUTO until start() has found one
    private var itemCounter = 0
    private var promptJob: Job? = null

    /** Counts the conversations. A turn of an earlier one reports nothing and leaves the history alone. */
    private var generation = 0

    init {
        val base = config.string("baseURL").orEmpty()
        require(base.isNotEmpty()) {
            "transport.baseURL (the OpenAI-compatible endpoint, e.g. \"http://127.0.0.1:8080/v1\") is required for protocol \"openai-sse\""
        }
        address = OpenAIAddress.parse(base)
        secrets = OpenAISecrets(apiKey, base)
        if (apiKey.isNotEmpty() && !address.isSecure && !ChatHost.isPrivate(address.host)) {
            logger.log(
                "openai-sse: the API key goes to ${address.host} over http, where others on the way can read it; " +
                    "use an https address if the server has one",
                ChatLogLevel.WARNING,
            )
        }
    }

    // MARK: - ChatTransport

    override suspend fun start() {
        if (synchronized(lock) { model } == AUTO) {
            val found = try {
                // In the transport's scope, so that stop() ends it.
                scope.async { firstModel() }.await()
            } catch (_: CancellationException) {
                currentCoroutineContext().ensureActive()
                return
            }
            if (found != null) {
                synchronized(lock) { model = found }
            } else {
                logger.log(
                    "openai-sse: could not resolve a model from ${address.host}; sending 'auto' (local servers ignore the model field)",
                    ChatLogLevel.WARNING,
                )
            }
        }
        // With a single choice the status line shows it without a menu: the user cannot switch models yet.
        val current = synchronized(lock) { model }
        val option = SessionConfigOption(
            id = "model", name = "Model", category = "model", currentValue = current,
            options = listOf(SessionConfigOption.Choice(value = current, name = current, description = null)),
        )
        emit(ChatEvent.SessionReady("openai-sse", listOf(option)))
    }

    override suspend fun send(command: ChatCommand) {
        when (command) {
            is ChatCommand.Prompt -> runTurn(command.text)
            is ChatCommand.Cancel -> synchronized(lock) { promptJob }?.cancel()
            is ChatCommand.SetConfigOption ->
                logger.log("openai-sse: session options are read-only in this transport; ignoring setConfigOption", ChatLogLevel.VERBOSE)
            // This transport asks for no permission and has none of the P2P capabilities, so the store sends none of these.
            else -> {}
        }
    }

    /**
     * Local and remote messages go out as "user", an agent's as "assistant" and system ones as "system"; those without text
     * are dropped. A turn that still runs belongs to the conversation before, and ends without a word.
     */
    override fun primeHistory(messages: List<ChatMessage>) {
        val history = messages.filter { it.text.isNotEmpty() }.map { message ->
            val role = when (message.role) {
                ChatRole.LOCAL, ChatRole.REMOTE -> USER
                ChatRole.AGENT -> ASSISTANT
                ChatRole.SYSTEM -> "system"
            }
            wireMessage(role, message.text)
        }
        val stale = synchronized(lock) {
            generation += 1
            conversation = history
            promptJob.also { promptJob = null }
        }
        stale?.cancel()
    }

    /**
     * The ids of a turn come from [itemCounter], which starts at 0 with each transport. So it moves past every id of a
     * restored transcript: with a second item of the same id the store would overwrite the first, and a host's journal would
     * drop it. The thoughts count too, as a turn can have one and no message. The counter never moves back, also when a
     * shorter conversation comes after a longer one.
     */
    override fun reserveIDs(seen: List<String>) {
        val highest = seen.mapNotNull { id ->
            listOf(MESSAGE_PREFIX, THOUGHT_PREFIX).firstOrNull { id.startsWith(it) }?.let { id.substring(it.length).toIntOrNull() }
        }.maxOrNull() ?: return
        synchronized(lock) { itemCounter = maxOf(itemCounter, highest) }
    }

    /** The role and the text of each message of the wire history. For tests. */
    internal val history: List<JsonObject> get() = synchronized(lock) { conversation }

    override suspend fun stop() {
        channel.close()
        scope.cancel()
    }

    // MARK: - A turn

    /** What a turn has got so far. Only its own coroutine uses it. */
    private class Turn(number: Int, val generation: Int, val prompt: JsonObject) {
        val messageID = "$MESSAGE_PREFIX$number"
        val thoughtID = "$THOUGHT_PREFIX$number"
        val text = StringBuilder()
        val toolCalls = TreeMap<Int, ToolCall>()
        var finishReason: String? = null
    }

    /** A tool call that is put together from its pieces. */
    private class ToolCall {
        var id: String? = null
        var name = ""
        val arguments = StringBuilder()
    }

    @OptIn(DelicateCoroutinesApi::class)
    private fun runTurn(text: String) {
        val previous = synchronized(lock) {
            val prompt = wireMessage(USER, text)
            conversation = conversation + prompt
            itemCounter += 1
            val turn = Turn(itemCounter, generation, prompt)
            // ATOMIC: a turn that is canceled before it begins still has to report its end.
            promptJob.also { promptJob = scope.launch(start = CoroutineStart.ATOMIC) { run(turn) } }
        }
        // Else both answers would come in at the same time, and nothing could stop the first.
        previous?.cancel()
    }

    private suspend fun run(turn: Turn) {
        try {
            stream(turn)
        } catch (_: CancellationException) {
            // The user has stopped it, so what has arrived stays, and the prompt too.
            finish(turn, "cancelled")
        } catch (error: ChatHttpException) {
            fail(turn, "openai-sse request failed: " + secrets.removed(error.message.orEmpty(), isCut = false))
        }
    }

    private suspend fun stream(turn: Turn) {
        val body = synchronized(lock) {
            val system = if (systemPrompt.isEmpty()) emptyList() else listOf(wireMessage("system", systemPrompt))
            OpenAIWire.chatRequestBody(model, system + conversation, params)
        }
        val response = client.send(request("POST", "/chat/completions", "text/event-stream", body))
        try {
            if (response.status != 200) {
                val said = response.read(OpenAIWire.ERROR_LIMIT)
                val text = OpenAIWire.errorText(said, response.status)
                fail(turn, secrets.removed(text, isCut = said.size >= OpenAIWire.ERROR_LIMIT))
                return
            }
            val lines = ChatHttpLines(response)
            while (true) {
                val line = lines.next() ?: break
                // The lines of one piece come without a wait, which is where a cancel would show.
                currentCoroutineContext().ensureActive()
                val payload = OpenAIWire.ssePayload(line) ?: continue
                if (payload == "[DONE]") {
                    break
                }
                val json = OpenAIWire.parse(payload) ?: continue
                val failure = OpenAIWire.errorInAnswer(json)
                if (failure != null) {
                    // The answer ends here, whatever else the server sends. Tool calls can be incomplete and are dropped.
                    fail(
                        turn,
                        "openai-sse: the server ended the answer with an error: " + secrets.removed(failure.message, failure.isCut),
                    )
                    return
                }
                take(OpenAIWire.parseChunk(json), turn)
            }
        } finally {
            response.close()
        }
        // The store ends the turn with its MessageEnd, so the cards go before it.
        reportToolCalls(turn)
        finish(turn, turn.finishReason ?: "stop")
    }

    private fun take(chunk: OpenAIWire.Chunk, turn: Turn) {
        if (!chunk.reasoning.isNullOrEmpty()) {
            emit(ChatEvent.ThoughtDelta(turn.thoughtID, chunk.reasoning), turn)
        }
        if (!chunk.content.isNullOrEmpty()) {
            if (turn.text.isEmpty()) {
                emit(ChatEvent.MessageStart(turn.messageID, ChatRole.AGENT), turn)
            }
            turn.text.append(chunk.content)
            emit(ChatEvent.MessageDelta(turn.messageID, chunk.content), turn)
        }
        for (fragment in chunk.toolCalls) {
            val call = turn.toolCalls.getOrPut(fragment.index) { ToolCall() }
            fragment.id?.let { call.id = it }
            fragment.name?.let { call.name = it }
            fragment.arguments?.let { call.arguments.append(it) }
        }
        chunk.usage?.let { emit(ChatEvent.Usage(it), turn) }
        chunk.finishReason?.let { turn.finishReason = it }
    }

    /** Shows the tool calls as completed cards, and says that nothing has run them: that is the work of an agent. */
    private fun reportToolCalls(turn: Turn) {
        if (turn.toolCalls.isEmpty()) {
            return
        }
        for ((index, call) in turn.toolCalls) {
            val card = ToolCallModel(
                id = call.id ?: "openai-tool-$index",
                title = call.name.ifEmpty { "Tool call" },
                kind = ToolCallModel.Kind.OTHER,
                status = ToolCallModel.Status.COMPLETED,
                contentText = "",
                rawInput = OpenAIWire.prettyArguments(call.arguments.toString()),
            )
            emit(ChatEvent.ToolCall(card), turn)
        }
        val notice = "The model requested tool call(s); the openai-sse transport renders them but does not execute them. " +
            "Use an agent transport (e.g. \"acp-remote\") for tool execution."
        emit(ChatEvent.System(notice), turn)
    }

    /** Ends the turn. What has arrived of its answer goes into the history. */
    private fun finish(turn: Turn, stopReason: String) {
        if (turn.text.isNotEmpty()) {
            replacePrompt(turn, listOf(turn.prompt, wireMessage(ASSISTANT, turn.text.toString())))
        }
        emit(ChatEvent.MessageEnd(turn.messageID, stopReason), turn)
    }

    /**
     * Ends the turn with an error the user can recover from. Without any text its prompt is taken back: after several
     * failures the prompts would stand next to each other, which a strict server refuses.
     */
    private fun fail(turn: Turn, message: String) {
        if (turn.text.isEmpty()) {
            replacePrompt(turn, emptyList())
        }
        emit(ChatEvent.Error(message, recoverable = true), turn)
        finish(turn, "error")
    }

    /** Finds the turn's own prompt, as the next one can stand after it already. A history that was primed since has none. */
    private fun replacePrompt(turn: Turn, messages: List<JsonObject>) = synchronized(lock) {
        conversation = conversation.flatMap { if (it === turn.prompt) messages else listOf(it) }
    }

    /** For a turn of the present conversation only. The user has left any other. */
    private fun emit(event: ChatEvent, turn: Turn) {
        synchronized(lock) {
            if (turn.generation == generation) {
                emit(event)
            }
        }
    }

    private fun emit(event: ChatEvent) {
        channel.trySend(event)   // fails after stop(), when nobody listens
    }

    // MARK: - Requests

    private suspend fun firstModel(): String? = try {
        val response = client.send(request("GET", "/models", "application/json", body = null))
        try {
            if (response.status == 200) OpenAIWire.parseModelsList(response.read(MODELS_LIMIT)).firstOrNull() else null
        } finally {
            response.close()
        }
    } catch (_: ChatHttpException) {
        null
    }

    private fun request(method: String, path: String, accept: String, body: JsonObject?): ChatHttpRequest {
        val headers = mutableMapOf("Accept" to accept)
        if (body != null) {
            headers["Content-Type"] = "application/json"
        }
        if (apiKey.isNotEmpty()) {
            headers["Authorization"] = "Bearer $apiKey"
        }
        return ChatHttpRequest(method, address.of(path), headers, body?.toString()?.toByteArray())
    }

    private companion object {
        const val AUTO = "auto"
        const val USER = "user"
        const val ASSISTANT = "assistant"
        const val MESSAGE_PREFIX = "openai-msg-"
        const val THOUGHT_PREFIX = "openai-thought-"
        const val MODELS_LIMIT = 16 * 1024 * 1024

        fun wireMessage(role: String, text: String): JsonObject = buildJsonObject {
            put("role", role)
            put("content", text)
        }
    }
}
