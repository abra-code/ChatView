package com.abracode.chatview

import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.channels.ReceiveChannel
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.buildJsonObject
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import java.util.UUID

/**
 * A turn that a new configuration or a teardown interrupts, and configurations the host injects while one is being
 * applied. The first part ports the same section of Tests/ChatViewTests/ChatConfigInjectionTests.swift; the rest
 * covers further orders of events, among them the ones only an inline (Main.immediate) dispatcher produces.
 */
class ChatInterruptedTurnTest {

    /** Its events are queued by the test. stop() leaves the channel open, so only the store can stop routing them. */
    private class QueuedTransport(val model: String, queued: List<ChatEvent>) : ChatTransport {
        private val channel = Channel<ChatEvent>(Channel.UNLIMITED).also { c -> queued.forEach { c.trySend(it) } }
        override val events: ReceiveChannel<ChatEvent> = channel
        val primed = mutableListOf<List<ChatMessage>>()

        override suspend fun start() {}
        override suspend fun send(command: ChatCommand) {}
        override suspend fun stop() {}
        override fun primeHistory(messages: List<ChatMessage>) {
            primed.add(messages)
        }

        fun emit(event: ChatEvent) {
            channel.trySend(event)
        }
    }

    private val protocolName = "interrupted-turn-" + UUID.randomUUID()
    private val built = mutableListOf<QueuedTransport>()
    private val queuedByModel = mutableMapOf<String, List<ChatEvent>>()
    private val entries = EntrySink()
    private val source = FakeContentSource(initialConfig = config("A"))
    private var onEntry: ((String) -> Unit)? = null
    private var store: ChatStore? = null

    private fun config(model: String): Map<String, Any> =
        mapOf("protocol" to protocolName, "transport" to mapOf("model" to model))

    private fun startedStore(scope: CoroutineScope = inertScope()): ChatStore {
        ChatTransportRegistry.shared.register(protocolName) { config, _ ->
            val model = (config.settings["model"] as? JsonPrimitive)?.content ?: throw IllegalStateException("no model")
            QueuedTransport(model, queuedByModel[model].orEmpty()).also { built.add(it) }
        }
        val configuration = ChatConfiguration.fromJson(buildJsonObject {}, noopLogger())
        configuration.emitsEntryEvents = true
        val store = ChatStore(
            config = configuration,
            logger = noopLogger(),
            contentSource = source,
            hostEvents = { event ->
                if (event is ChatHostEvent.Entry) {
                    entries.add(event.json)
                    onEntry?.invoke(event.json)
                }
            },
            scheduler = ManualChatScheduler(),
            scope = scope,
        )
        this.store = store
        store.start()
        return store
    }

    /** Runs [answer] inside the next entry only. */
    private fun onNextEntry(answer: () -> Unit) {
        onEntry = {
            onEntry = null
            answer()
        }
    }

    private fun models() = built.map { it.model }
    private fun entryTypes() = entries.envelopes().map { it.type }

    private fun ChatStore.startAnswer(id: String, text: String) {
        route(ChatEvent.MessageStart(id, ChatRole.AGENT))
        route(ChatEvent.MessageDelta(id, text))
    }

    private fun message(id: String, text: String, isStreaming: Boolean = false) =
        ChatItem.Message(ChatMessage(id = id, role = ChatRole.AGENT, text = text, isStreaming = isStreaming))

    private fun toolCall(status: ToolCallModel.Status, contentText: String = "") =
        ToolCallModel(id = "tool1", title = "Read", kind = ToolCallModel.Kind.READ, status = status, contentText = contentText)

    @After
    fun tearDown() {
        onEntry = null
        store?.teardown()
    }

    // --- Closing the turn (ported from Swift). ---

    @Test
    fun aConfigChangeMidAnswerFinalizesThePartialAnswerFirst() {
        val store = startedStore()
        store.startAnswer("a1", "partial")
        assertTrue(store.isStreaming)
        assertEquals(emptyList<String>(), entryTypes())

        source.config = config("B")

        assertEquals(listOf("A", "B"), models())
        assertEquals("the buffered text is in the item, which no longer streams", listOf(message("a1", "partial")), store.items)
        assertEquals(listOf("message"), entryTypes())
        assertTrue(entries.rawJSONs().single().contains("partial"))
        assertFalse(store.isStreaming)
        assertFalse(store.awaitingReply)
        assertEquals("the new transport is primed with the text", listOf("partial"), built.last().primed.last().map { it.text })
    }

    @Test
    fun aConfigChangeBetweenTurnsFiresNoEntry() {
        val store = startedStore()
        store.startAnswer("a1", "done")
        store.route(ChatEvent.MessageEnd("a1", "end_turn"))

        source.config = config("B")

        assertEquals("only the finished turn's own entry", listOf("message"), entryTypes())
        assertEquals(1, store.items.size)
    }

    @Test
    fun aThoughtOnlyTurnIsClosed() {
        val store = startedStore()
        store.route(ChatEvent.ThoughtDelta("t1", "thinking it over"))

        source.config = config("B")

        val thought = (store.items.single() as ChatItem.Thought).thought
        assertEquals("thinking it over", thought.text)
        assertFalse(thought.isStreaming)
        assertEquals(listOf("thought"), entryTypes())
    }

    @Test
    fun anOpenToolCallFailsWithAReason() {
        val store = startedStore()
        store.route(ChatEvent.ToolCall(toolCall(ToolCallModel.Status.IN_PROGRESS)))

        source.config = config("B")

        val call = (store.items.single() as ChatItem.ToolCall).call
        assertEquals(ToolCallModel.Status.FAILED, call.status)
        assertTrue(call.contentText.isNotEmpty())
        assertEquals(listOf("toolCall"), entryTypes())
    }

    @Test
    fun entriesFireInTranscriptOrder() {
        val store = startedStore()
        store.route(ChatEvent.ToolCall(toolCall(ToolCallModel.Status.IN_PROGRESS)))
        store.route(ChatEvent.ThoughtDelta("t1", "still going"))

        source.config = config("B")

        assertEquals(listOf("toolCall", "thought"), entryTypes())
    }

    @Test
    fun teardownMidAnswerFinalizesItToo() {
        val store = startedStore()
        store.startAnswer("a1", "half an answer")

        store.teardown()
        store.teardown()

        assertEquals(listOf(message("a1", "half an answer")), store.items)
        assertEquals("the host is told once", listOf("message"), entryTypes())
    }

    @Test
    fun aRestoreMadeFromAnEntryIsNotOverwrittenByTheClose() {
        val store = startedStore()
        store.startAnswer("a1", "partial")
        store.route(ChatEvent.ToolCall(toolCall(ToolCallModel.Status.IN_PROGRESS)))
        store.startAnswer("a2", "half of the second")
        val restored = listOf(
            message("a1", "partial"),
            ChatItem.ToolCall(toolCall(ToolCallModel.Status.COMPLETED, "the real output")),
            message("a2", "the persisted answer"),
        )
        onNextEntry { source.content = ChatTranscript(items = restored) }

        source.config = config("B")

        assertEquals(restored, store.items)
        assertEquals(listOf("message"), entryTypes())
    }

    // --- Configurations injected while one is applied (the first and last are ported). ---

    @Test
    fun aConfigInjectedFromInsideTheSwitchIsAppliedAfterIt() {
        val store = startedStore(CoroutineScope(Dispatchers.Unconfined))
        store.startAnswer("a1", "partial")
        onNextEntry { source.config = config("C") }

        source.config = config("B")

        assertEquals(listOf("A", "B", "C"), models())
        assertEquals("the last one gets the whole answer", listOf("partial"), built.last().primed.last().map { it.text })
        // C is the live transport, and B is abandoned.
        built[1].emit(ChatEvent.System("from B"))
        built[2].emit(ChatEvent.System("from C"))
        assertEquals(listOf("from C"), store.items.filterIsInstance<ChatItem.System>().map { it.text })
    }

    @Test
    fun theSameConfigReDeliveredDuringTheSwitchIsNotAppliedTwice() {
        val store = startedStore()
        store.startAnswer("a1", "partial")
        onNextEntry { source.config = config("B") }

        source.config = config("B")

        assertEquals(listOf("A", "B"), models())
    }

    @Test
    fun onlyTheLastOfSeveralHeldConfigsIsApplied() {
        val store = startedStore()
        store.startAnswer("a1", "partial")
        onNextEntry {
            source.config = config("C")
            source.config = config("D")
        }

        source.config = config("B")

        assertEquals(listOf("A", "B", "D"), models())
        // The guard is released: a later change applies at once.
        source.config = config("E")
        assertEquals(listOf("A", "B", "D", "E"), models())
    }

    @Test
    fun aHostThatNeverSettlesIsCutOff() {
        val store = startedStore()
        store.startAnswer("a1", "partial")
        var round = 0
        onEntry = {
            round += 1
            source.content = ChatTranscript(items = listOf(message("r$round", "open", isStreaming = true)))
            source.config = config("round-$round")
        }

        source.config = config("B")

        assertEquals("A, B and the eight held ones", 10, built.size)
    }

    // --- Other states a switch can find. ---

    @Test
    fun aConfigThatIsNotViableLeavesTheTurnRunning() {
        val store = startedStore()
        store.startAnswer("a1", "partial")

        source.config = mapOf("protocol" to protocolName)

        assertTrue(store.isStreaming)
        assertEquals(emptyList<String>(), entryTypes())
        store.route(ChatEvent.MessageDelta("a1", " and the rest"))
        store.route(ChatEvent.MessageEnd("a1", "end_turn"))
        assertEquals(listOf(message("a1", "partial and the rest")), store.items)
    }

    @Test
    fun aPromptWithoutAnyReplyYetOnlyStopsWaiting() {
        val store = startedStore()
        store.send("a question")
        assertTrue(store.awaitingReply)

        source.config = config("B")

        assertFalse(store.awaitingReply)
        assertEquals("the prompt's own entry", listOf("message"), entryTypes())
        assertEquals(listOf("a question"), built.last().primed.last().map { it.text })
    }

    @Test
    fun aWaitingPermissionIsDroppedAndItsToolCallFails() {
        val store = startedStore()
        store.route(ChatEvent.ToolCall(toolCall(ToolCallModel.Status.PENDING)))
        store.route(
            ChatEvent.PermissionRequestEvent(
                PermissionRequest(id = "p1", toolCallID = "tool1", title = "Allow?", options = emptyList()),
            ),
        )

        source.config = config("B")

        assertTrue(store.pendingPermissions.isEmpty())
        assertEquals(ToolCallModel.Status.FAILED, (store.items.single() as ChatItem.ToolCall).call.status)
    }

    @Test
    fun findSeesTheTextOfAClosedAnswer() {
        val store = startedStore()
        store.startAnswer("a1", "a needle here")
        store.setFindQuery("needle")
        assertTrue("a streaming answer is not searched", store.find.hits.isEmpty())

        source.config = config("B")

        assertEquals(1, store.find.hits.size)
    }

    @Test
    fun aRestoreThatShortensTheTranscriptDuringAThoughtSweepDoesNotCrash() {
        val store = startedStore()
        store.route(ChatEvent.ThoughtDelta("t1", "one"))
        store.route(ChatEvent.ThoughtDelta("t2", "two"))
        onNextEntry { source.content = ChatTranscript(items = emptyList()) }

        store.route(ChatEvent.MessageStart("a1", ChatRole.AGENT))

        assertEquals(listOf("a1"), store.items.map { it.id })
    }

    // --- Events of an abandoned transport. Dispatchers.Unconfined runs the drain inline, as Main.immediate does. ---

    @Test
    fun eventsQueuedBehindTheOneThatCausedTheSwitchAreNotRouted() {
        queuedByModel["B"] = listOf(ChatEvent.System("from B"))
        val store = startedStore(CoroutineScope(Dispatchers.Unconfined))
        onNextEntry {
            built.first().emit(ChatEvent.System("late"))
            source.config = config("B")
        }

        built.first().emit(ChatEvent.System("first"))

        assertEquals(listOf("A", "B"), models())
        assertEquals(listOf("first", "from B"), store.items.map { (it as ChatItem.System).text })
    }

    @Test
    fun aConfigInjectedWhileTheFirstTransportAttachesWaitsForIt() {
        // The first transport is not abandoned until the held config is applied, so its queued events still count.
        queuedByModel["A"] = listOf(ChatEvent.System("one"), ChatEvent.System("two"))
        onNextEntry { source.config = config("B") }

        val store = startedStore(CoroutineScope(Dispatchers.Unconfined))

        assertEquals(listOf("A", "B"), models())
        assertEquals(listOf("one", "two"), store.items.map { (it as ChatItem.System).text })
        built.last().emit(ChatEvent.System("from B"))
        assertEquals("B is the one being drained", 3, store.items.size)
    }

    @Test
    fun aSwitchDuringTheRebuildAfterReappearingKeepsTheNewTransportsJob() {
        val store = startedStore(CoroutineScope(Dispatchers.Unconfined))
        store.teardown()
        queuedByModel["A"] = listOf(ChatEvent.System("hello again"))
        onNextEntry { source.config = config("B") }

        store.start()

        assertEquals(listOf("A", "A", "B"), models())
        built.last().emit(ChatEvent.System("from B"))
        assertEquals(listOf("hello again", "from B"), store.items.map { (it as ChatItem.System).text })
        // Teardown must cancel the job of B, not the finished one of A.
        store.teardown()
        built.last().emit(ChatEvent.System("after teardown"))
        assertEquals(2, store.items.size)
    }
}
