package com.abracode.chatview

import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.channels.ReceiveChannel
import kotlinx.coroutines.test.UnconfinedTestDispatcher
import kotlinx.coroutines.test.advanceTimeBy
import kotlinx.coroutines.test.runTest
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.put
import kotlinx.serialization.json.putJsonObject
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test
import java.time.Instant
import java.util.UUID
import kotlin.time.Duration

/**
 * A turn that a new configuration or a teardown interrupts, and configurations the host injects while one is being
 * applied. The first part ports the same section of Tests/ChatViewTests/ChatConfigInjectionTests.swift; the rest
 * covers further orders of events, among them the ones only an inline (Main.immediate) dispatcher produces, and event
 * handlers and user actions whose own entry makes the host switch, restore or tear down.
 */
class ChatInterruptedTurnTest {

    /** Its events are queued by the test. stop() leaves the channel open, so only the store can stop routing them. */
    private class QueuedTransport(
        val model: String,
        queued: List<ChatEvent>,
        override val capabilities: ChatTransportCapabilities,
    ) : ChatTransport {
        private val channel = Channel<ChatEvent>(Channel.UNLIMITED).also { c -> queued.forEach { c.trySend(it) } }
        override val events: ReceiveChannel<ChatEvent> = channel
        val primed = mutableListOf<List<ChatMessage>>()

        override suspend fun start() {}
        val commands = mutableListOf<ChatCommand>()
        override suspend fun send(command: ChatCommand) {
            commands.add(command)
        }
        override suspend fun stop() {}
        override fun primeHistory(messages: List<ChatMessage>) {
            primed.add(messages)
        }

        fun emit(event: ChatEvent) {
            channel.trySend(event)
        }
    }

    /** Remembers what was scheduled and never runs it. */
    private class RecordingScheduler : ChatScheduler {
        val keys = mutableListOf<String>()
        override val now: Instant = Instant.EPOCH

        override fun schedule(key: String, after: Duration, body: () -> Unit) {
            keys.add(key)
        }

        override fun cancel(key: String) {
            keys.remove(key)
        }
    }

    private var capabilities = ChatTransportCapabilities()
    private val scheduler = RecordingScheduler()
    private var finalizedCount = 0
    private val protocolName = "interrupted-turn-" + UUID.randomUUID()
    private val built = mutableListOf<QueuedTransport>()
    private val queuedByModel = mutableMapOf<String, List<ChatEvent>>()
    private val entries = EntrySink()
    private val source = FakeContentSource(initialConfig = config("A"))
    private var onEntry: ((String) -> Unit)? = null
    private var onEvent: ((ChatHostEvent) -> Unit)? = null
    private var store: ChatStore? = null

    private fun config(model: String): Map<String, Any> =
        mapOf("protocol" to protocolName, "transport" to mapOf("model" to model))

    private fun startedStore(
        scope: CoroutineScope = inertScope(),
        properties: JsonObject = buildJsonObject {},
    ): ChatStore {
        ChatTransportRegistry.shared.register(protocolName) { config, _ ->
            val model = (config.settings["model"] as? JsonPrimitive)?.content ?: throw IllegalStateException("no model")
            QueuedTransport(model, queuedByModel[model].orEmpty(), capabilities).also { built.add(it) }
        }
        val configuration = ChatConfiguration.fromJson(properties, noopLogger())
        configuration.emitsEntryEvents = true
        val store = ChatStore(
            config = configuration,
            logger = noopLogger(),
            contentSource = source,
            hostEvents = { event ->
                onEvent?.invoke(event)
                if (event is ChatHostEvent.MessageFinalized) finalizedCount += 1
                if (event is ChatHostEvent.Entry) {
                    entries.add(event.json)
                    onEntry?.invoke(event.json)
                }
            },
            scheduler = scheduler,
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
        onEvent = null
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

    @Test(timeout = 10_000)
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

    // --- A host that acts from inside an entry which an event handler fires before it is done. ---

    @Test
    fun aSwitchFromTheThoughtThatAMessageEndClosesEndsTheTurnOnce() {
        val store = startedStore()
        store.startAnswer("a1", "answer")
        store.route(ChatEvent.ThoughtDelta("t1", "hm"))
        onNextEntry { source.config = config("B") }

        store.route(ChatEvent.MessageEnd("a1", "cancelled"))

        assertEquals(listOf("A", "B"), models())
        assertEquals(listOf("thought", "message"), entryTypes())
        assertEquals(1, finalizedCount)
        // The old turn was canceled, which says nothing about the new session: it was primed with this transcript.
        assertEquals(ChatContextState.SYNCED, store.contextState)
    }

    @Test
    fun aSwitchFromTheMessageThatEndsItsTurnLeavesTheNewSessionAlone() {
        val store = startedStore()
        store.startAnswer("a1", "answer")
        onNextEntry { source.config = config("B") }

        store.route(ChatEvent.MessageEnd("a1", "cancelled"))

        assertEquals(listOf("message"), entryTypes())
        assertEquals(1, finalizedCount)
        assertEquals(ChatContextState.SYNCED, store.contextState)
    }

    /** The events that close an open thought before they add something of their own. */
    private val eventsThatCloseAThought = listOf(
        ChatEvent.MessageStart("a2", ChatRole.AGENT),
        ChatEvent.ToolCall(toolCall(ToolCallModel.Status.IN_PROGRESS)),
        ChatEvent.PermissionRequestEvent(PermissionRequest(id = "p1", toolCallID = null, title = "Allow?", options = emptyList())),
    )

    @Test
    fun aSwitchFromTheThoughtThatAnEventClosesDropsTheEvent() {
        val store = startedStore()
        eventsThatCloseAThought.forEachIndexed { round, event ->
            store.route(ChatEvent.ThoughtDelta("t$round", "hm"))
            onNextEntry { source.config = config("B$round") }

            store.route(event)

            assertEquals("$event", List(round + 1) { "t$it" }, store.items.map { it.id })
            assertTrue("$event", store.pendingPermissions.isEmpty())
            assertFalse("$event", store.isStreaming)
        }
    }

    @Test
    fun aTeardownFromTheThoughtThatAnEventClosesDropsTheEvent() {
        val store = startedStore()
        eventsThatCloseAThought.forEachIndexed { round, event ->
            store.route(ChatEvent.ThoughtDelta("t$round", "hm"))
            onNextEntry { store.teardown() }

            store.route(event)

            assertEquals("$event", List(round + 1) { "t$it" }, store.items.map { it.id })
            assertTrue("$event", store.pendingPermissions.isEmpty())
            assertFalse("$event", store.isStreaming)
            store.start()
        }
    }

    @Test
    fun aSwitchFromAReceivedItemSchedulesNoReadMarkOnTheNewTransport() {
        capabilities = allCaps()
        val store = startedStore()
        val received = listOf(
            ChatEvent.MessageReceived(ChatMessage(id = "m1", role = ChatRole.REMOTE, text = "hi")),
            ChatEvent.ImageAdded(ChatImageItem(id = "i1", role = ChatRole.REMOTE, image = ChatImage(url = "https://example.com/a.png"))),
            ChatEvent.FileAdded(ChatFile(id = "f1", role = ChatRole.REMOTE, name = "a.pdf")),
            ChatEvent.MemberEventReceived(MemberEvent(id = "e1", kind = MemberEvent.Kind.JOINED)),
            ChatEvent.CallEventReceived(CallEvent(id = "c1", kind = CallEvent.Kind.COMPLETED)),
        )
        received.forEachIndexed { round, event ->
            onNextEntry { source.config = config("B$round") }
            store.route(event)
            assertEquals("$event", emptyList<String>(), scheduler.keys)
        }
        store.route(ChatEvent.MessageReceived(ChatMessage(id = "m2", role = ChatRole.REMOTE, text = "hi")))
        assertEquals("without a switch a received message schedules one", 1, scheduler.keys.size)
    }

    private fun ownMessage(id: String, status: MessageStatus) =
        ChatItem.Message(ChatMessage(id = id, role = ChatRole.LOCAL, text = id, status = status))

    private fun ChatStore.statuses() = items.map { (it as ChatItem.Message).message.status }

    private fun ChatStore.sendThree() = listOf("o1", "o2", "o3").forEach {
        route(ChatEvent.MessageReceived(ownMessage(it, MessageStatus.SENT).message))
    }

    @Test
    fun aSwitchDuringAStatusWatermarkStopsIt() {
        val store = startedStore()
        store.sendThree()
        onNextEntry { source.config = config("B") }

        store.route(ChatEvent.MessageStatusWatermark(MessageStatus.READ, "o3"))

        assertEquals(listOf(MessageStatus.READ, MessageStatus.SENT, MessageStatus.SENT), store.statuses())
    }

    @Test
    fun aRestoreDuringAStatusWatermarkAppliesItToTheSameMessagesOnly() {
        val store = startedStore()
        store.sendThree()
        // Shorter than before, and with another message where o2 was.
        onNextEntry {
            source.content = ChatTranscript(items = listOf(ownMessage("o3", MessageStatus.SENT), ownMessage("o9", MessageStatus.SENT)))
        }

        store.route(ChatEvent.MessageStatusWatermark(MessageStatus.READ, "o3"))

        assertEquals(listOf(MessageStatus.READ, MessageStatus.SENT), store.statuses())
    }

    @Test
    fun aRestoreFromTheThoughtThatAMessageStartClosesKeepsTheEvent() {
        // Not a switch: the transport is the same one, and it still ends the message it has started.
        val store = startedStore()
        store.route(ChatEvent.ThoughtDelta("t1", "hm"))
        onNextEntry { source.content = ChatTranscript(items = listOf(message("r1", "restored"))) }

        store.route(ChatEvent.MessageStart("a2", ChatRole.AGENT))
        store.route(ChatEvent.MessageDelta("a2", "late"))
        store.route(ChatEvent.MessageEnd("a2", "cancelled"))

        assertEquals(listOf(message("r1", "restored"), message("a2", "late")), store.items)
        assertFalse(store.isStreaming)
        assertEquals("the end of a superseded turn does not count", ChatContextState.SYNCED, store.contextState)
    }

    // --- A host that acts from inside the entry of a call the user made. Unconfined, so commands arrive at once. ---

    private fun inlineStore() = startedStore(CoroutineScope(Dispatchers.Unconfined))

    private fun restored(prime: Any, vararg ids: String) = mapOf(
        "version" to 1,
        "prime" to prime,
        "items" to ids.map { mapOf("type" to "message", "message" to mapOf("id" to it, "role" to "agent", "text" to it)) },
    )

    private fun QueuedTransport.primedIDs() = primed.map { history -> history.map { it.id } }

    @Test
    fun aSwitchFromTheSentMessageGivesItToTheNewAgentOnceAsThePrompt() {
        val store = inlineStore()
        source.content = restored(true, "m0")
        val isTheMoment = listOf<(ChatHostEvent) -> Boolean>(
            { it is ChatHostEvent.Send }, { it is ChatHostEvent.MessageFinalized }, { it is ChatHostEvent.Entry },
        )
        val known = mutableListOf("m0")
        isTheMoment.forEachIndexed { round, matches ->
            onEvent = { event ->
                if (matches(event)) {
                    onEvent = null
                    source.config = config("B$round")
                }
            }

            store.send("question $round")

            assertEquals(listOf<List<String>>(known.toList()), built.last().primedIDs())
            assertEquals(listOf<ChatCommand>(ChatCommand.Prompt("question $round")), built.last().commands)
            assertTrue(built[built.size - 2].commands.none { it == ChatCommand.Prompt("question $round") })
            assertTrue(store.awaitingReply)
            assertEquals(ChatContextState.SYNCED, store.contextState)
            known.add("user-${round + 1}")   // from now on it is history like any other
        }
    }

    @Test
    fun aSwitchFromTheSentMessageHonorsADeferredPrime() {
        val store = inlineStore()
        source.content = restored("defer", "m0")
        onNextEntry { source.config = config("B") }

        store.send("question")

        assertEquals(listOf(listOf("m0")), built.last().primedIDs())
        assertEquals(listOf<ChatCommand>(ChatCommand.Prompt("question")), built.last().commands)
        assertEquals(ChatContextState.SYNCED, store.contextState)
    }

    @Test
    fun aSwitchFromTheSentMessageHonorsAnEmptyContext() {
        val store = inlineStore()
        source.content = restored(false, "m0")
        onNextEntry { source.config = config("B") }

        store.send("question")

        assertEquals(listOf(emptyList<String>()), built.last().primedIDs())
        assertEquals(listOf<ChatCommand>(ChatCommand.Prompt("question")), built.last().commands)
        assertEquals(ChatContextState.FRESH, store.contextState)
    }

    @Test
    fun anEmptyContextUnderNothingButTheSentMessageIsInSync() {
        val store = inlineStore()
        source.content = restored(false)
        onNextEntry { source.config = config("B") }

        store.send("question")

        assertEquals(ChatContextState.SYNCED, store.contextState)
    }

    @Test
    fun aRestoreFromTheSentMessageDoesNotPrimeItEither() {
        // A host that writes the conversation back with the message it was just told about.
        for (prime in listOf<Any>(true, "defer")) {
            val store = inlineStore()
            onNextEntry {
                source.content = mapOf(
                    "version" to 1,
                    "prime" to prime,
                    "items" to listOf(
                        mapOf("type" to "message", "message" to mapOf("id" to "m0", "role" to "agent", "text" to "m0")),
                        mapOf("type" to "message", "message" to mapOf("id" to "user-1", "role" to "local", "text" to "question")),
                    ),
                )
            }

            store.send("question")

            assertEquals("$prime", listOf("m0"), built.last().primedIDs().last())
            assertEquals("$prime", listOf<ChatCommand>(ChatCommand.Prompt("question")), built.last().commands)
            store.teardown()
            source.content = null
        }
    }

    @Test
    fun aConversationLoadedFromTheSentMessageKeepsItsOwnMessageOfThatId() {
        val store = inlineStore()
        onNextEntry { source.content = restored(true, "user-1") }

        store.send("question")

        assertEquals(listOf("user-1"), built.last().primedIDs().last())
    }

    @Test
    fun aTeardownFromTheSentMessageLeavesNothingWaiting() {
        val store = inlineStore()
        onNextEntry { store.teardown() }

        store.send("question")

        assertFalse(store.awaitingReply)
        store.start()
        assertFalse(store.awaitingReply)
        assertEquals("the message is kept as history", listOf(listOf("user-1")), built.last().primedIDs())
        assertTrue(built.all { it.commands.isEmpty() })
    }

    @Test
    fun aTeardownAndStartFromTheSentMessageStillSendsIt() {
        val store = inlineStore()
        onNextEntry { store.teardown(); store.start() }

        store.send("question")

        assertEquals(listOf(emptyList<String>()), built.last().primedIDs())
        assertEquals(listOf<ChatCommand>(ChatCommand.Prompt("question")), built.last().commands)
        assertTrue(store.awaitingReply)
    }

    @Test
    fun aReplyGoesAsAPlainPromptToANewTransportWithoutReplies() {
        capabilities = ChatTransportCapabilities(replies = true)
        val store = startedStore(CoroutineScope(Dispatchers.Unconfined), buildJsonObject { putJsonObject("features") { put("replies", true) } })
        source.content = restored(true, "m0")
        capabilities = ChatTransportCapabilities()
        onNextEntry { source.config = config("B") }

        store.send("question", replyTo = "m0")

        assertEquals("m0", (store.items.last() as ChatItem.Message).message.replyTo?.itemID)
        assertEquals(listOf<ChatCommand>(ChatCommand.Prompt("question")), built.last().commands)
    }

    @Test
    fun aSendFromInsideTheEntryAndASwitchGiveEachMessageOnce() {
        // The switch inside the inner message's entry: neither message is history yet.
        val store = inlineStore()
        source.content = restored(true, "m0")
        onNextEntry {
            onNextEntry { source.config = config("B") }
            store.send("second")
        }

        store.send("first")

        assertEquals(listOf(listOf("m0")), built.last().primedIDs())
        assertEquals(listOf<ChatCommand>(ChatCommand.Prompt("second"), ChatCommand.Prompt("first")), built.last().commands)
    }

    @Test
    fun aSwitchAfterASendFromInsideTheEntryGivesTheOuterMessageOnce() {
        // The inner message went to the old transport, so the new one gets it as history, and the outer one as the prompt.
        val store = inlineStore()
        source.content = restored(true, "m0")
        onNextEntry {
            store.send("second")
            source.config = config("B")
        }

        store.send("first")

        assertEquals(listOf(listOf("m0", "user-2")), built.last().primedIDs())
        assertEquals(listOf<ChatCommand>(ChatCommand.Prompt("first")), built.last().commands)
    }

    @Test
    fun aHostThatThrowsFromTheSentMessageDoesNotHideItFromLaterPrimes() {
        val store = inlineStore()
        onEvent = { event ->
            if (event is ChatHostEvent.Send) {
                onEvent = null
                throw IllegalStateException("host")
            }
        }
        assertThrows(IllegalStateException::class.java) { store.send("question") }

        source.config = config("B")

        assertEquals(listOf(listOf("user-1")), built.last().primedIDs())
    }

    @Test
    fun aSwitchFromTheStopEventDoesNotCancelTheNewSession() {
        val store = inlineStore()
        store.stop()
        assertEquals(listOf<ChatCommand>(ChatCommand.Cancel), built.last().commands)
        onEvent = { source.config = config("B") }

        store.stop()

        assertEquals(listOf("A", "B"), models())
        assertTrue(built.last().commands.isEmpty())
    }

    @Test
    fun aRetryDuringASwitchReachesTheNewTransportAndDuringATeardownFailsAgain() {
        val store = inlineStore()
        store.route(ChatEvent.MessageReceived(ownMessage("o1", MessageStatus.FAILED).message))
        onNextEntry { source.config = config("B") }
        store.resendMessage("o1")
        assertEquals(listOf<ChatCommand>(ChatCommand.ResendMessage("o1")), built.last().commands)
        assertEquals(listOf(MessageStatus.SENDING), store.statuses())

        store.route(ChatEvent.MessageStatusChanged("o1", MessageStatus.FAILED))
        onNextEntry { store.teardown() }
        store.resendMessage("o1")
        assertEquals(listOf(MessageStatus.FAILED), store.statuses())
    }

    @Test
    fun aSwitchCancelsAScheduledReadMark() {
        capabilities = ChatTransportCapabilities(readReceipts = true)
        val store = inlineStore()
        store.route(ChatEvent.MessageReceived(ChatMessage(id = "m1", role = ChatRole.REMOTE, text = "hi")))
        assertEquals(1, scheduler.keys.size)

        source.config = config("B")

        assertTrue(scheduler.keys.isEmpty())
    }

    // --- A text flush that was scheduled before the session ended. ---

    @OptIn(ExperimentalCoroutinesApi::class)
    @Test
    fun aScheduledFlushDoesNotEmptyAFinishedMessageWhoseIDIsUsedAgain() = runTest {
        val endings = mapOf<String, (ChatStore) -> Unit>(
            "switch" to { source.config = config("B") },
            "restore" to { source.content = restored(true, "m1") },
            "teardown" to { it.teardown(); it.start() },
        )
        for ((name, end) in endings) {
            source.config = config("A")
            val store = startedStore(CoroutineScope(UnconfinedTestDispatcher(testScheduler)))
            store.route(ChatEvent.MessageStart("m1", ChatRole.AGENT))
            store.route(ChatEvent.MessageDelta("m1", "m1"))

            end(store)
            store.route(ChatEvent.MessageStart("m1", ChatRole.AGENT))
            advanceTimeBy(150)   // the flush is due after 50 ms

            assertEquals(name, "m1", (store.items.first() as ChatItem.Message).message.text)
            store.teardown()
        }
    }

    // --- Paging. A page that was asked for may never come once its session is gone. ---

    private fun QueuedTransport.pageRequests() = commands.filterIsInstance<ChatCommand.LoadEarlier>().map { it.beforeItemID }

    /** A store that shows one message and can load earlier ones. */
    private fun pagingStore(): ChatStore {
        capabilities = ChatTransportCapabilities(paging = true)
        return inlineStore().also { it.route(ChatEvent.MessageReceived(message("top", "hi").message)) }
    }

    @Test
    fun aSwitchForgetsTheRequestedPage() {
        val store = pagingStore()
        store.setNearTop(true)
        assertTrue(store.isLoadingEarlier)
        store.setNearTop(false)   // the next session would ask at once

        source.config = config("B")

        assertFalse(store.isLoadingEarlier)
        store.setNearTop(true)
        assertEquals("the new session can page", listOf("top"), built.last().pageRequests())
    }

    @Test
    fun aRestoreForgetsTheRequestedPage() {
        val store = pagingStore()
        store.setNearTop(true)

        source.content = restored(true, "m0")

        assertFalse(store.isLoadingEarlier)
        store.setNearTop(true)
        assertEquals(listOf("top", "m0"), built.last().pageRequests())
    }

    @Test
    fun aTeardownForgetsTheRequestedPage() {
        val store = pagingStore()
        store.setNearTop(true)
        store.setNearTop(false)   // the next session would ask at once

        store.teardown()

        assertFalse(store.isLoadingEarlier)
        store.start()
        store.setNearTop(true)
        assertEquals(listOf("top"), built.last().pageRequests())
    }

    @Test
    fun theEndOfTheHistoryHoldsForItsSessionAndConversationOnly() {
        val store = pagingStore()
        val end = ChatEvent.HistoryPage(items = emptyList(), hasMore = false)
        store.route(end)
        store.teardown()
        store.start()
        assertFalse("the same session settings and conversation", store.hasEarlier)

        source.config = config("B")
        assertTrue(store.hasEarlier)

        store.route(end)
        source.content = restored(true, "m0")
        assertTrue(store.hasEarlier)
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
