package com.abracode.chatview

// Port of Tests/ChatViewTests/ChatPeopleTests.swift: items that arrive more than once, and what people were doing when a
// session ends - typing, sending, or loading earlier history.

import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.awaitCancellation
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.test.TestCoroutineScheduler
import kotlinx.coroutines.test.UnconfinedTestDispatcher
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.put
import kotlinx.serialization.json.putJsonObject
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.util.UUID

@OptIn(ExperimentalCoroutinesApi::class)
class ChatPeopleTest {
    private val protocolName = "people-" + UUID.randomUUID()
    private val source = FakeContentSource(initialConfig = mapOf("protocol" to protocolName))
    private val clock = TestCoroutineScheduler()
    private val transports = mutableListOf<PeopleTransport>()
    private val stores = mutableListOf<ChatStore>()

    /** Each entry as "type id", with "updated" when the host has it already. */
    private val entries = mutableListOf<String>()
    private var onEntry: (() -> Unit)? = null
    private var onStop: (() -> Unit)? = null
    private var onFinalized: (() -> Unit)? = null

    /** For the transports after the first, when they are to be different from it. */
    private var capabilitiesOfTheNext: ChatTransportCapabilities? = null
    private var promptsReturn = true

    private class PeopleTransport(override val capabilities: ChatTransportCapabilities) : ChatTransport {
        override val events = Channel<ChatEvent>(Channel.UNLIMITED)
        val commands = mutableListOf<String>()
        val primed = mutableListOf<List<String>>()
        var isStopped = false

        var promptsReturn = true

        override suspend fun start() {
            if (!promptsReturn) commands.add("start")
        }
        override suspend fun stop() {
            if (!promptsReturn) commands.add("end")
            isStopped = true
            events.close()
        }
        override suspend fun send(command: ChatCommand) {
            commands.add(
                when (command) {
                    is ChatCommand.SetTyping -> "typing ${command.isTyping}"
                    is ChatCommand.SendMessage -> "message ${command.localID}" + (command.replyTo?.let { " to $it" } ?: "")
                    is ChatCommand.ResendMessage -> "resend ${command.itemID}"
                    is ChatCommand.LoadEarlier -> "load ${command.beforeItemID}"
                    is ChatCommand.Prompt -> "prompt"
                    is ChatCommand.Cancel -> "stop"
                    is ChatCommand.PermissionResponse -> "answer ${command.requestID}"
                    else -> command.toString()
                },
            )
            if (command is ChatCommand.Prompt && !promptsReturn) awaitCancellation()
        }
        override fun primeHistory(messages: List<ChatMessage>) {
            primed.add(messages.map { it.text })
        }
    }

    private fun makeStore(capabilities: ChatTransportCapabilities = allCaps()): ChatStore {
        capabilitiesOfTheNext = null
        source.config = mapOf("protocol" to protocolName)
        ChatTransportRegistry.shared.register(protocolName) { _, _ ->
            PeopleTransport(capabilitiesOfTheNext ?: capabilities).also {
                it.promptsReturn = promptsReturn
                transports.add(it)
            }
        }
        val configuration = ChatConfiguration.fromJson(
            buildJsonObject { putJsonObject("features") { listOf("replies", "editing", "deletion", "reactions").forEach { put(it, true) } } }, noopLogger(),
        )
        configuration.emitsEntryEvents = true
        val store = ChatStore(
            config = configuration,
            logger = noopLogger(),
            contentSource = source,
            hostEvents = { event ->
                if (event is ChatHostEvent.Stop) onStop?.invoke()
                if (event is ChatHostEvent.MessageFinalized) onFinalized?.invoke()
                if (event is ChatHostEvent.Entry) {
                    val entry = chatJson.parseToJsonElement(event.json).jsonObject
                    fun text(key: String) = (entry[key] as? JsonPrimitive)?.content
                    entries.add("${text("type")} ${text("id") ?: "-"}" + if (text("updated") == "true") " updated" else "")
                    onEntry?.invoke()
                }
            },
            scheduler = ManualChatScheduler(),
            scope = CoroutineScope(UnconfinedTestDispatcher(clock)),
        )
        stores.add(store)
        store.start()
        return store
    }

    @After
    fun tearDown() = stores.forEach { it.teardown() }

    private fun switchTransport() {
        source.config = mapOf("protocol" to protocolName, "transport" to mapOf("model" to "B"))
    }

    private fun commands(transport: Int): List<String> = transports[transport].commands

    private fun message(id: String, text: String = "hi", role: ChatRole = ChatRole.REMOTE, status: MessageStatus? = null) =
        ChatMessage(id = id, role = role, text = text, isStreaming = false, status = status)

    private fun ChatStore.firstStatus() = (items.first() as ChatItem.Message).message.status

    private fun ChatStore.firstText() = (items.first() as ChatItem.Message).message.text

    // --- Sending. ---

    @Test
    fun aMessageWithALocalIDWaitsForNoReply() {
        val store = makeStore()
        store.send("hi")
        assertEquals(listOf("message user-1"), commands(0))
        assertFalse(store.awaitingReply)
    }

    @Test
    fun aMessageWhoseChatIsClosedFromItsEntryFails() {
        val store = makeStore()
        onEntry = {
            onEntry = null
            store.teardown()
        }
        store.send("hi")
        assertEquals(MessageStatus.FAILED, store.firstStatus())
        assertEquals(listOf("message user-1", "message user-1 updated"), entries)
        assertEquals(emptyList<String>(), commands(0))
    }

    @Test
    fun aMessageWithoutAStatusGetsNoneWhenItsChatIsClosedFromItsEntry() {
        val store = makeStore(ChatTransportCapabilities())
        onEntry = { store.teardown() }
        store.send("hi")
        assertNull(store.firstStatus())
        assertEquals(listOf("message user-1"), entries)
    }

    @Test
    fun aRetryWhileTheChatIsClosedChangesNothing() {
        val store = makeStore()
        store.route(ChatEvent.FileAdded(ChatFile(id = "f1", role = ChatRole.LOCAL, name = "a.pdf", transferStatus = FileTransferStatus.FAILED)))
        store.route(ChatEvent.MessageReceived(message("m1", role = ChatRole.LOCAL, status = MessageStatus.FAILED)))
        store.teardown()
        val items = store.items.toList()
        val told = entries.toList()

        store.resendMessage("f1")
        store.resendMessage("m1")

        assertEquals(items, store.items.toList())
        assertEquals(told, entries)
    }

    // --- Sending from inside a switch or close. ---

    /** Something the end of a session closes, and tells the host of while the old transport is still there. */
    private val openCall = ChatEvent.ToolCall(
        ToolCallModel(id = "t", title = "Read", kind = ToolCallModel.Kind.READ, status = ToolCallModel.Status.IN_PROGRESS, contentText = ""),
    )
    private val failedMessage = ChatEvent.MessageReceived(message("m1", role = ChatRole.LOCAL, status = MessageStatus.FAILED))
    private val failedFile =
        ChatEvent.FileAdded(ChatFile(id = "f1", role = ChatRole.LOCAL, name = "a.pdf", transferStatus = FileTransferStatus.FAILED))

    private fun onNextEntry(action: () -> Unit) {
        onEntry = {
            onEntry = null
            action()
        }
    }

    private fun ChatStore.status(index: Int) = (items[index] as ChatItem.Message).message.status

    @Test
    fun messagesSentFromInsideASwitchGoToTheNewTransportInOrder() {
        val store = makeStore(ChatTransportCapabilities())
        store.send("before")
        store.route(openCall)
        onNextEntry {
            store.send("one")
            store.send("two")
        }
        switchTransport()
        assertEquals(listOf(listOf("prompt"), listOf("prompt", "prompt")), transports.map { it.commands })
        assertEquals("each is a prompt, so it is not in the history too", listOf(listOf("before")), transports[1].primed)
        assertTrue(store.awaitingReply)
    }

    @Test
    fun aMessageSentWhileTheWaitingOnesGoOutComesAfterThem() {
        val store = makeStore()
        store.route(openCall)
        capabilitiesOfTheNext = ChatTransportCapabilities(messageIdentity = true)
        onNextEntry {
            store.send("one")
            store.send("two")
            onEntry = {
                if (entries.last() == "message user-1 updated") {
                    onEntry = null
                    store.send("three")   // the host answers the first one that goes out
                }
            }
        }
        switchTransport()
        assertEquals(listOf("message user-1", "message user-2", "message user-3"), commands(1))
    }

    @Test
    fun theWaitingMessagesGoOutAlsoWhenTheHostThrowsAtOne() {
        val store = makeStore()
        store.route(openCall)
        capabilitiesOfTheNext = ChatTransportCapabilities(messageIdentity = true)
        onNextEntry {
            store.send("one")
            store.send("two")
            onEntry = {
                onEntry = null
                throw IllegalStateException("host")   // at the first one that goes out
            }
        }
        val thrown = runCatching { switchTransport() }.exceptionOrNull()
        assertEquals("host", thrown?.message)
        assertEquals(listOf("message user-1", "message user-2"), commands(1))
        store.send("three")
        assertEquals("nothing holds up a later one", listOf("message user-1", "message user-2", "message user-3"), commands(1))
    }

    @Test
    fun aMessageSentFromInsideASwitchFollowsAFurtherSwitch() {
        val store = makeStore(ChatTransportCapabilities())
        store.route(openCall)
        onNextEntry {
            store.send("hi")
            source.config = mapOf("protocol" to protocolName, "transport" to mapOf("model" to "C"))
        }
        switchTransport()
        assertEquals(listOf(emptyList(), emptyList(), listOf("prompt")), transports.map { it.commands })
    }

    @Test
    fun aMessageSentFromInsideASwitchFailsWhenTheChatIsClosedThere() {
        val store = makeStore()
        store.route(openCall)
        onNextEntry {
            store.send("hi")
            store.teardown()
        }
        switchTransport()
        assertEquals(MessageStatus.FAILED, store.status(1))
        assertTrue(transports.all { it.commands.isEmpty() })
        assertEquals("the chat stays closed", listOf(true, true), transports.map { it.isStopped })
    }

    @Test
    fun aMessageSentFromInsideACloseFails() {
        val store = makeStore()
        store.route(openCall)
        onNextEntry { store.send("hi") }
        store.teardown()
        assertEquals(MessageStatus.FAILED, store.status(1))
        assertEquals(listOf("toolCall t", "message user-1", "message user-1 updated"), entries)
        assertEquals(emptyList<String>(), commands(0))
        assertFalse(store.awaitingReply)
    }

    @Test
    fun aRetryFromInsideASwitchGoesToTheNewTransportAndFromInsideACloseItFailsAgain() {
        for (id in listOf("m1", "f1")) {
            val store = makeStore()
            transports.subList(0, transports.size - 1).clear()
            store.route(failedMessage)
            store.route(failedFile)
            store.route(openCall)
            onNextEntry { store.resendMessage(id) }
            switchTransport()
            assertEquals(listOf(emptyList(), listOf("resend $id")), transports.map { it.commands })

            store.route(failedMessage)
            store.route(failedFile)
            store.route(ChatEvent.MessageDelta("open", "half"))
            onNextEntry { store.resendMessage(id) }
            store.teardown()
            assertEquals(id, 1, commands(1).size)
            assertEquals(id, MessageStatus.FAILED, store.status(0))
            assertEquals(id, FileTransferStatus.FAILED, (store.items[1] as ChatItem.File).file.transferStatus)
        }
    }

    @Test
    fun aMessageLosesItsStatusWhenItGoesToATransportThatReportsNone() {
        for (reports in listOf(false, true)) {
            transports.clear()
            val store = makeStore()
            store.route(openCall)
            capabilitiesOfTheNext = ChatTransportCapabilities(readReceipts = reports, messageIdentity = true)
            onNextEntry { store.send("hi") }
            switchTransport()
            assertEquals(listOf("message user-1"), commands(1))
            assertEquals(if (reports) MessageStatus.SENDING else null, store.status(1))
            assertEquals(if (reports) "message user-1" else "message user-1 updated", entries.last())
            store.teardown()
        }
    }

    @Test
    fun aClosedChatFailsOnlyTheMessageItWasSending() {
        val other = ChatItem.Message(message("user-1", "another conversation", ChatRole.LOCAL, MessageStatus.SENDING))
        val transcript = chatJson.encodeToJsonElement(ChatTranscript.serializer(), ChatTranscript(items = listOf(other)))
        for (isRetry in listOf(false, true)) {
            val store = makeStore()
            if (isRetry) {
                store.route(ChatEvent.MessageReceived(message("user-1", role = ChatRole.LOCAL, status = MessageStatus.FAILED)))
            }
            onNextEntry {
                store.reconcileRestoredContent(transcript)
                store.teardown()
            }
            if (isRetry) store.resendMessage("user-1") else store.send("hi")
            assertEquals("retry: $isRetry", listOf(other), store.items.toList())
        }
    }

    // --- Typing. ---

    @Test
    fun whoWasTypingIsForgottenWhenTheSessionEnds() {
        val store = makeStore()
        val typing = ChatEvent.TypingChanged(isTyping = true, senderID = "p2", senderName = "Alex")
        store.route(typing)
        store.teardown()
        assertTrue(store.typingParticipants.isEmpty())
        store.start()
        assertTrue(store.typingParticipants.isEmpty())

        store.route(typing)
        switchTransport()
        assertTrue(store.typingParticipants.isEmpty())
    }

    @Test
    fun aNewTransportIsNotToldOfTheEndOfTypingItNeverHeardOf() {
        val store = makeStore()
        store.notifyComposerActivity()
        switchTransport()
        store.stopTypingSignal()
        assertEquals(listOf("typing true"), commands(0))
        assertEquals(emptyList<String>(), commands(1))

        store.notifyComposerActivity()   // at once, although the last signal was a moment ago
        assertEquals(listOf("typing true"), commands(1))
    }

    // --- Items that arrive again. ---

    private val photo = ChatImageItem(id = "x", role = ChatRole.REMOTE, image = ChatImage(url = "https://example.test/p.jpg"))
    private val oneOfEachKind = mapOf(
        "message x" to ChatEvent.MessageReceived(message("x")),
        "image x" to ChatEvent.ImageAdded(photo),
        "file x" to ChatEvent.FileAdded(ChatFile(id = "x", role = ChatRole.REMOTE, name = "a.pdf", transferStatus = FileTransferStatus.COMPLETED)),
        "memberEvent x" to ChatEvent.MemberEventReceived(MemberEvent(id = "x", kind = MemberEvent.Kind.JOINED, subjectName = "Sam")),
        "callEvent x" to ChatEvent.CallEventReceived(CallEvent(id = "x", kind = CallEvent.Kind.MISSED_INCOMING)),
    )

    @Test
    fun anItemReceivedAgainUnchangedIsNotToldToTheHostAgain() {
        for ((entry, event) in oneOfEachKind) {
            entries.clear()
            val store = makeStore()
            store.route(event)
            store.route(event)
            assertEquals(entry, 1, store.items.size)
            assertEquals(listOf(entry), entries)
        }
    }

    @Test
    fun anItemWithTheIDOfAnotherKindIsDropped() {
        for ((entry, event) in oneOfEachKind) {
            val store = makeStore()
            store.route(if (entry == "message x") ChatEvent.ImageAdded(photo) else ChatEvent.MessageReceived(message("x")))
            val items = store.items.toList()
            val told = entries.toList()
            store.route(event)
            assertEquals(entry, items, store.items.toList())
            assertEquals(entry, told, entries)
        }
    }

    @Test
    fun aMemberLineOrCallReceivedAgainWithAChangeTakesItsPlace() {
        val store = makeStore()
        val completed = CallEvent(id = "x", kind = CallEvent.Kind.COMPLETED)
        store.route(oneOfEachKind.getValue("callEvent x"))
        store.route(ChatEvent.CallEventReceived(completed))
        assertEquals(listOf(ChatItem.CallEventItem(completed)), store.items.toList())
        assertEquals(listOf("callEvent x", "callEvent x updated"), entries)
    }

    @Test
    fun aHistoryPageAddsOnlyWhatIsNotThere() {
        val store = makeStore()
        fun page(vararg ids: String, hasMore: Boolean) = ChatEvent.HistoryPage(ids.map { ChatItem.Message(message(it)) }, hasMore)
        store.route(ChatEvent.MessageReceived(message("m3")))
        store.route(page("m1", "m2", "m2", "m3", hasMore = true))
        store.route(page("m0", "m1", hasMore = false))
        assertEquals(listOf("m0", "m1", "m2", "m3"), store.items.map { it.id })
        assertFalse(store.hasEarlier)
    }

    @Test
    fun aWholeMessageTakesThePlaceOfTheOneThatIsStreaming() {
        val store = makeStore()
        val whole = message("m1", "whole", ChatRole.AGENT)
        store.route(ChatEvent.MessageStart("m1", ChatRole.AGENT))
        store.route(ChatEvent.MessageDelta("m1", "par"))
        store.route(ChatEvent.MessageReceived(whole))
        clock.advanceTimeBy(120)   // the flush is due after 50 ms
        assertEquals(listOf(ChatItem.Message(whole)), store.items.toList())

        store.teardown()
        assertEquals(listOf(ChatItem.Message(whole)), store.items.toList())
        assertEquals(listOf("message m1 updated"), entries)
    }

    @Test
    fun aWholeMessageKeepsItsTextWhenItsIDBelongedToAStreamingOne() {
        val store = makeStore()
        store.route(ChatEvent.MessageStart("x", ChatRole.AGENT))
        store.route(ChatEvent.MessageDelta("x", "half"))
        store.route(ChatEvent.MessageIDConfirmed(localID = "x", serverID = "y"))
        store.route(ChatEvent.MessageReceived(message("x", "whole")))
        clock.advanceTimeBy(120)   // the flush is due after 50 ms
        assertEquals(ChatItem.Message(message("x", "whole")), store.items.last())

        store.teardown()
        assertEquals(ChatItem.Message(message("x", "whole")), store.items.last())
        assertEquals(listOf("message x"), entries.filter { it.startsWith("message x") })
    }

    // --- Streamed events for an item that is there. ---

    private fun waitForFlush() = clock.advanceTimeBy(120)   // it is due after 50 ms

    @Test
    fun aMessageThatStartsAgainIsWrittenAnewInItsPlace() {
        val store = makeStore()
        store.route(ChatEvent.MessageReceived(message("x", "old")))
        store.route(ChatEvent.MessageStart("x", ChatRole.REMOTE))
        waitForFlush()
        assertEquals(listOf("x"), store.items.map { it.id })
        assertEquals("until the new text comes", "old", store.firstText())

        store.route(ChatEvent.MessageDelta("x", "new"))
        store.route(ChatEvent.MessageEnd("x", "end_turn"))
        assertEquals(listOf(ChatItem.Message(message("x", "new"))), store.items.toList())
    }

    @Test
    fun aMessageThatStartsAgainAndGetsNoTextKeepsTheOld() {
        val store = makeStore()
        store.route(ChatEvent.MessageReceived(message("x", "old")))
        store.route(ChatEvent.MessageStart("x", ChatRole.REMOTE))
        store.route(ChatEvent.MessageDelta("y", "another"))   // a flush looks at all that is open
        waitForFlush()
        store.route(ChatEvent.MessageEnd("x", null))
        assertEquals(ChatItem.Message(message("x", "old")), store.items.first())
    }

    @Test
    fun textThatComesAfterTheWholeMessageIsDropped() {
        val store = makeStore()
        store.route(ChatEvent.MessageStart("x", ChatRole.REMOTE))
        store.route(ChatEvent.MessageDelta("x", "who"))
        store.route(ChatEvent.MessageReceived(message("x", "whole")))
        store.route(ChatEvent.MessageDelta("x", "le"))
        waitForFlush()
        store.route(ChatEvent.MessageEnd("x", "end_turn"))
        assertEquals(listOf(ChatItem.Message(message("x", "whole"))), store.items.toList())
        assertFalse(store.isStreaming)
    }

    @Test
    fun aMessageOrTextWithTheIDOfAnotherKindIsDropped() {
        val store = makeStore()
        store.route(ChatEvent.ImageAdded(photo))
        val told = entries.toList()
        store.route(ChatEvent.MessageStart("x", ChatRole.AGENT))
        store.route(ChatEvent.MessageDelta("x", "a"))
        store.route(ChatEvent.ThoughtDelta("x", "a"))
        store.route(ChatEvent.MessageEnd("x", "end_turn"))
        assertEquals(listOf(ChatItem.Image(photo)), store.items.toList())
        assertEquals(told, entries)
        assertFalse(store.isStreaming)
    }

    @Test
    fun aThoughtThatGoesOnAfterItWasClosedStaysOne() {
        val store = makeStore()
        store.route(ChatEvent.ThoughtDelta("t", "one"))
        store.route(ChatEvent.PermissionRequestEvent(PermissionRequest(id = "p", toolCallID = null, title = "Allow?", options = emptyList())))
        store.route(ChatEvent.ThoughtDelta("t", " two"))
        store.route(ChatEvent.MessageStart("m", ChatRole.AGENT))
        assertEquals(listOf("t", "m"), store.items.map { it.id })
        val thought = (store.items.first() as ChatItem.Thought).thought
        assertEquals("one two", thought.text)
        assertFalse(thought.isStreaming)
        assertEquals(listOf("thought t", "thought t"), entries)
    }

    @Test
    fun textOfAThoughtThatComesAfterItsTurnIsDropped() {
        val ends = mapOf<String, (ChatStore) -> Unit>(
            "the end" to { it.route(ChatEvent.MessageEnd("m", "end_turn")) },
            "a switch" to { switchTransport() },
            "a close" to { it.teardown() },
        )
        for ((name, end) in ends) {
            val store = makeStore()
            store.route(ChatEvent.ThoughtDelta("t", "one"))
            end(store)
            val items = store.items.toList()
            entries.clear()
            store.route(ChatEvent.ThoughtDelta("t", " two"))
            assertFalse(name, store.isStreaming)

            store.route(ChatEvent.ThoughtDelta("u", "next"))   // of the next turn
            store.route(ChatEvent.ThoughtDelta("t", " two"))
            store.route(ChatEvent.MessageEnd("n", "end_turn"))
            assertEquals(name, items, store.items.dropLast(1))
            assertEquals(name, listOf("thought u"), entries)
        }
    }

    // --- The order of the commands. ---

    @Test
    fun commandsBeginInOrderAndNoneWaitsForAPromptToEnd() {
        promptsReturn = false
        val store = makeStore(ChatTransportCapabilities())
        store.send("a")
        store.stop()
        store.respondToPermission("p", null)
        store.send("b")
        switchTransport()
        store.send("c")
        assertEquals(listOf("start", "prompt", "stop", "answer p", "prompt", "end"), commands(0))
        assertEquals(listOf("start", "prompt"), commands(1))
    }

    /** What is launched there does not begin at once, but when the event has been handled. */
    @Test
    fun commandsGivenWhileAnEventIsHandledBeginInOrderToo() {
        promptsReturn = false
        val store = makeStore(ChatTransportCapabilities())
        onEntry = {
            onEntry = null
            store.send("a")
            store.stop()
            store.respondToPermission("p", null)
        }
        transports[0].events.trySend(openCall)
        transports[0].events.trySend(ChatEvent.ToolCallUpdateEvent(ToolCallUpdate(id = "t", status = ToolCallModel.Status.COMPLETED)))
        assertEquals(listOf("start", "prompt", "stop", "answer p"), commands(0))
    }

    // --- Permission requests. ---

    private fun request(id: String, title: String) =
        ChatEvent.PermissionRequestEvent(PermissionRequest(id = id, toolCallID = null, title = title, options = emptyList()))

    /** An answer names only the id, so with two of one id the answer to the first would count for the second too. */
    @Test
    fun aRequestWithAWaitingIDTakesThePlaceOfTheFirst() {
        val store = makeStore()
        store.route(request("p", "List the files?"))
        store.route(request("q", "Read a file?"))
        store.route(request("p", "Delete the files?"))
        assertEquals(listOf("Delete the files?", "Read a file?"), store.pendingPermissions.map { it.title })
        store.respondToPermission("p", null)
        assertEquals(listOf("q"), store.pendingPermissions.map { it.id })
    }

    @Test
    fun stopDropsTheRequestsBeforeTheHostHearsOfIt() {
        val store = makeStore()
        store.route(request("p", "Allow?"))
        store.route(request("q", "Allow?"))
        val waiting = mutableListOf<Int>()
        onStop = { waiting.add(store.pendingPermissions.size) }
        store.stop()
        assertEquals(listOf(0), waiting)
        assertTrue("the turn goes on until its transport ends it", store.isStreaming)

        // The agent waits for this one, and it can be stopped again.
        store.route(request("late", "Allow?"))
        assertEquals(listOf("late"), store.pendingPermissions.map { it.id })
        store.stop()
        assertEquals(listOf(0, 0), waiting)
    }

    // --- Tool calls. ---

    private fun call(id: String, title: String, status: ToolCallModel.Status) =
        ToolCallModel(id = id, title = title, kind = ToolCallModel.Kind.READ, status = status, contentText = "")

    private fun ChatStore.receive(id: String, title: String, status: ToolCallModel.Status) =
        route(ChatEvent.ToolCall(call(id, title, status)))

    private fun ChatStore.update(id: String, status: ToolCallModel.Status) =
        route(ChatEvent.ToolCallUpdateEvent(ToolCallUpdate(id = id, status = status)))

    private fun ChatStore.calls() = items.filterIsInstance<ChatItem.ToolCall>().map { it.call }

    @Test
    fun aToolCallWithTheIDOfAnOpenOneTakesItsPlace() {
        val store = makeStore()
        store.receive("t", "one", ToolCallModel.Status.PENDING)
        store.route(ChatEvent.MessageReceived(message("m")))
        store.receive("t", "two", ToolCallModel.Status.IN_PROGRESS)
        assertEquals(
            listOf(ChatItem.ToolCall(call("t", "two", ToolCallModel.Status.IN_PROGRESS)), ChatItem.Message(message("m"))),
            store.items.toList(),
        )

        store.update("t", ToolCallModel.Status.COMPLETED)
        assertEquals(listOf(call("t", "two", ToolCallModel.Status.COMPLETED)), store.calls())
        assertEquals(listOf("message m", "toolCall t"), entries)
    }

    @Test
    fun aToolCallWithTheIDOfAnEndedOneGetsACardOfItsOwn() {
        val store = makeStore()
        store.receive("t", "one", ToolCallModel.Status.COMPLETED)
        store.receive("t", "two", ToolCallModel.Status.PENDING)
        store.route(ChatEvent.PermissionRequestEvent(PermissionRequest(id = "p", toolCallID = "t", title = "Allow?", options = emptyList())))
        assertEquals(listOf<String?>("t-2"), store.pendingPermissions.map { it.toolCallID })
        store.receive("t", "two again", ToolCallModel.Status.IN_PROGRESS)
        store.update("t", ToolCallModel.Status.FAILED)
        store.receive("t", "three", ToolCallModel.Status.COMPLETED)
        assertEquals(
            listOf(
                call("t", "one", ToolCallModel.Status.COMPLETED),
                call("t-2", "two again", ToolCallModel.Status.FAILED),
                call("t-3", "three", ToolCallModel.Status.COMPLETED),
            ),
            store.calls(),
        )
        assertEquals(listOf("toolCall t", "toolCall t-2", "toolCall t-3"), entries)
    }

    @Test
    fun aToolCallWithTheIDThatTheStoreGaveToAnotherOneGetsACardOfItsOwn() {
        val store = makeStore()
        store.receive("t", "one", ToolCallModel.Status.COMPLETED)
        store.receive("t", "two", ToolCallModel.Status.PENDING)
        store.receive("t-2", "other", ToolCallModel.Status.PENDING)
        store.update("t", ToolCallModel.Status.COMPLETED)
        store.update("t-2", ToolCallModel.Status.FAILED)
        assertEquals(
            listOf(
                call("t", "one", ToolCallModel.Status.COMPLETED),
                call("t-2", "two", ToolCallModel.Status.COMPLETED),
                call("t-2-2", "other", ToolCallModel.Status.FAILED),
            ),
            store.calls(),
        )
    }

    @Test
    fun anotherTransportStartsAnewWithTheIDsOfToolCalls() {
        val store = makeStore()
        store.receive("t", "one", ToolCallModel.Status.COMPLETED)
        store.receive("t", "two", ToolCallModel.Status.COMPLETED)
        switchTransport()
        store.route(ChatEvent.PermissionRequestEvent(PermissionRequest(id = "p", toolCallID = "t", title = "Allow?", options = emptyList())))
        assertEquals(listOf<String?>("t"), store.pendingPermissions.map { it.toolCallID })
        store.receive("t", "three", ToolCallModel.Status.COMPLETED)
        assertEquals(listOf("t", "t-2", "t-3"), store.items.map { it.id })
    }

    @Test
    fun aToolCallAfterARestoreIsMatchedWithWhatWasRestored() {
        val store = makeStore()
        store.receive("t", "one", ToolCallModel.Status.COMPLETED)
        store.receive("t", "two", ToolCallModel.Status.COMPLETED)
        val saved = """{"id": "t", "title": "restored", "kind": "read", "status": "in_progress", "contentText": ""}"""
        store.reconcileRestoredContent("""{"version": 2, "items": [{"type": "toolCall", "toolCall": $saved}]}""")
        store.update("t", ToolCallModel.Status.COMPLETED)
        store.receive("t", "new", ToolCallModel.Status.COMPLETED)
        assertEquals(
            listOf(call("t", "restored", ToolCallModel.Status.COMPLETED), call("t-2", "new", ToolCallModel.Status.COMPLETED)),
            store.calls(),
        )
    }

    @Test
    fun aToolCallWithTheIDOfAnotherKindIsDropped() {
        val store = makeStore()
        store.route(ChatEvent.MessageReceived(message("x")))
        store.receive("x", "one", ToolCallModel.Status.COMPLETED)
        assertEquals(listOf(ChatItem.Message(message("x"))), store.items.toList())
        assertEquals(listOf("message x"), entries)
        assertFalse(store.isStreaming)
    }

    @Test
    fun anImageOfAnAgentWithAnIDThatIsThereTakesItsPlaceOrIsDropped() {
        val store = makeStore()
        store.route(ChatEvent.Image("x", ChatRole.REMOTE, photo.image))
        store.route(ChatEvent.Image("x", ChatRole.REMOTE, photo.image))
        assertEquals(listOf(ChatItem.Image(photo)), store.items.toList())
        assertEquals(listOf("image x"), entries)

        store.route(ChatEvent.MessageReceived(message("m")))
        store.route(ChatEvent.Image("m", ChatRole.AGENT, photo.image))
        assertEquals(listOf(ChatItem.Image(photo), ChatItem.Message(message("m"))), store.items.toList())
        assertEquals(listOf("image x", "message m"), entries)
    }

    @Test
    fun aStreamingMessageThatGetsAnotherIDKeepsItsTextAndEnds() {
        val store = makeStore()
        store.route(ChatEvent.MessageStart("x", ChatRole.AGENT))
        store.route(ChatEvent.MessageDelta("x", "one"))
        store.route(ChatEvent.MessageIDConfirmed(localID = "x", serverID = "y"))
        waitForFlush()
        assertEquals("one", store.firstText())

        store.route(ChatEvent.MessageDelta("y", " two"))
        store.route(ChatEvent.MessageEnd("y", "end_turn"))
        assertEquals(listOf(ChatItem.Message(message("y", "one two", ChatRole.AGENT))), store.items.toList())
        assertEquals(listOf("messageIdConfirmed y", "message y"), entries)
    }

    @Test
    fun aStreamingMessageThatTheServerHasDeliveredAlreadyLeavesNoTextBehind() {
        val store = makeStore()
        store.route(ChatEvent.MessageStart("x", ChatRole.AGENT))
        store.route(ChatEvent.MessageDelta("x", "half"))
        store.route(ChatEvent.MessageReceived(message("y", "whole")))
        store.route(ChatEvent.MessageIDConfirmed(localID = "x", serverID = "y"))
        store.route(ChatEvent.MessageDelta("x", "new"))   // the old id is free again
        store.route(ChatEvent.MessageEnd("x", "end_turn"))
        val expected = listOf(message("y", "whole"), message("x", "new", ChatRole.AGENT))
        assertEquals(expected.map { ChatItem.Message(it) }, store.items.toList())
    }

    // --- Ids. ---

    /** Whom each message quotes. */
    private fun quotes(store: ChatStore): List<String?> = store.items.map { (it as? ChatItem.Message)?.message?.replyTo?.itemID }

    @Test
    fun aSentMessageHasTheTimeOfSendingUntilTheServerGivesOne() {
        val sent = "2026-08-21T06:55:12Z"
        val given = "2026-08-21T06:55:10Z"
        fun times(store: ChatStore) = store.items.map { (it as ChatItem.Message).message.timestamp }
        fun delivered(id: String, time: String?) =
            ChatEvent.MessageReceived(message(id, "a", ChatRole.LOCAL, MessageStatus.SENT).copy(timestamp = time))
        for (fromServer in listOf(null, given)) {
            // Under the id of the chat, after the id has changed, and as an item of its own before that.
            val store = makeStore()
            store.now = { ChatTimestamp.parse(sent)!! }
            store.send("a")
            assertEquals(listOf(sent), times(store))
            store.route(delivered("user-1", fromServer))
            assertEquals(listOf(fromServer ?: sent), times(store))

            store.send("a")
            store.route(ChatEvent.MessageIDConfirmed(localID = "user-2", serverID = "x"))
            assertEquals(sent, times(store).last())
            store.route(delivered("x", fromServer))
            assertEquals(fromServer ?: sent, times(store).last())

            store.send("a")
            store.route(delivered("y", fromServer))
            store.route(ChatEvent.MessageIDConfirmed(localID = "user-3", serverID = "y"))
            assertEquals(listOf("user-1", "x", "y"), store.items.map { it.id })
            assertEquals(fromServer ?: sent, times(store).last())
            store.teardown()
        }
    }

    @Test
    fun aSentMessageIsNotEarlierThanTheNewestTime() {
        val newest = "2026-08-22T00:00:01Z"
        for (clock in listOf("2026-08-21T23:59:58Z", "2026-08-22T00:00:05Z")) {
            val store = makeStore()
            store.now = { ChatTimestamp.parse(clock)!! }
            for ((id, time) in listOf("a" to newest, "b" to "2026-08-20T10:00:00Z")) {
                store.route(ChatEvent.MessageReceived(message(id).copy(timestamp = time)))
            }
            store.send("b")
            assertEquals(maxOf(clock, newest), store.items.last().timestamp)
        }
    }

    @Test
    fun aTimeMoreThanAnHourAheadDoesNotDateASentMessage() {
        val clock = "2026-08-22T00:00:00Z"
        for ((ahead, expected) in listOf("2026-08-22T01:00:00Z" to "2026-08-22T01:00:00Z", "2026-08-22T01:00:01Z" to "2026-08-22T00:30:00Z",
            "2099-01-01T00:00:00Z" to "2026-08-22T00:30:00Z")) {
            val store = makeStore()
            store.now = { ChatTimestamp.parse(clock)!! }
            for ((id, time) in listOf("a" to "2026-08-22T00:30:00Z", "b" to ahead)) {
                store.route(ChatEvent.MessageReceived(message(id).copy(timestamp = time)))
            }
            store.send("c")
            assertEquals("with $ahead", expected, store.items.last().timestamp)
            store.teardown()
        }
    }

    @Test
    fun anItemOfTheConversationBeforeHasNoEntry() {
        for (loadsAnother in listOf(true, false)) {
            val store = makeStore()
            entries.clear()
            onFinalized = {
                onFinalized = null
                if (loadsAnother) {
                    store.reconcileRestoredContent("""{"version": 2, "items": [{"type": "system", "id": "s", "text": "another conversation"}]}""")
                } else {
                    switchTransport()
                }
            }
            store.route(ChatEvent.MessageReceived(message("m")))
            assertEquals(listOf(if (loadsAnother) "s" else "m"), store.items.map { it.id })
            assertEquals(if (loadsAnother) emptyList<String>() else listOf("message m"), entries)
            store.teardown()
        }
    }

    @Test
    fun aSentMessageOfTheConversationBeforeHasNoEntry() {
        for (loadsAnother in listOf(true, false)) {
            val store = makeStore()
            entries.clear()
            onFinalized = {
                onFinalized = null
                if (loadsAnother) {
                    store.reconcileRestoredContent("""{"version": 2, "items": [{"type": "system", "id": "s", "text": "another conversation"}]}""")
                } else {
                    switchTransport()
                }
            }
            store.send("a")
            assertEquals(listOf(if (loadsAnother) "s" else "user-1"), store.items.map { it.id })
            assertEquals(if (loadsAnother) emptyList<String>() else listOf("message user-1"), entries)
            store.teardown()
        }
    }

    @Test
    fun aRestoredMessageWithoutATimeStaysWithoutOne() {
        val store = makeStore()
        store.reconcileRestoredContent("""{"version": 2, "items": [{"type": "message", "message": {"id": "m", "role": "local", "text": "a"}}]}""")
        assertEquals(null, (store.items.single() as ChatItem.Message).message.timestamp)
    }

    @Test
    fun aQuoteFollowsTheIDOfItsMessage() {
        for (isDeliveredAlready in listOf(false, true)) {
            transports.clear()
            val store = makeStore()
            store.send("a")
            store.send("b", replyTo = "user-1")
            store.send("c", replyTo = "user-1")
            store.send("d", replyTo = "user-2")
            assertEquals(listOf(null, "user-1", "user-1", "user-2"), quotes(store))
            if (isDeliveredAlready) store.route(ChatEvent.MessageReceived(message("y", "a", ChatRole.LOCAL)))
            entries.clear()
            var quotesInTheFirstEntry = emptyList<String?>()
            onEntry = {
                onEntry = null
                quotesInTheFirstEntry = quotes(store)
            }

            store.route(ChatEvent.MessageIDConfirmed(localID = "user-1", serverID = "y"))
            assertEquals("all are changed before the host hears of any", quotes(store), quotesInTheFirstEntry)
            val expected = if (isDeliveredAlready) listOf("y", "y", "user-2", null) else listOf(null, "y", "y", "user-2")
            assertEquals(expected, quotes(store))
            // The item of the server has no time, and gets the one of sending.
            val itsTime = if (isDeliveredAlready) listOf("message y updated") else emptyList()
            assertEquals(listOf("messageIdConfirmed y") + itsTime + listOf("message user-2 updated", "message user-3 updated"), entries)

            // What was begun before.
            store.route(ChatEvent.ReactionsChanged("y", listOf(Reaction("+", 1, mine = true))))
            store.route(ChatEvent.MessageStatusChanged("y", MessageStatus.FAILED))
            store.send("e", replyTo = "user-1")
            assertEquals("y", quotes(store).last())
            store.editMessage("user-1", "new")
            store.deleteMessage("user-1")
            store.toggleReaction("user-1", "+")
            store.resendMessage("user-1")
            assertEquals(
                listOf(
                    "message user-5 to y", ChatCommand.EditMessage("y", "new").toString(), ChatCommand.DeleteMessage("y").toString(),
                    ChatCommand.ToggleReaction("y", "+", add = false).toString(), "resend y",
                ),
                commands(0).takeLast(5),
            )
            store.teardown()
        }
    }

    @Test
    fun anotherConversationDoesNotGetTheIDsOfTheOneBefore() {
        val store = makeStore()
        store.send("a")
        store.send("b", replyTo = "user-1")
        val other = mapOf(
            "type" to "message",
            "message" to mapOf(
                "id" to "user-2", "role" to "remote", "text" to "hi", "replyTo" to mapOf("itemID" to "user-1", "excerpt" to "old"),
            ),
        )
        val withTheNewID = mapOf("type" to "message", "message" to mapOf("id" to "y", "role" to "remote", "text" to "hi"))
        onEntry = {   // that of the new id
            onEntry = null
            store.reconcileRestoredContent(mapOf("version" to 2, "items" to listOf(other, withTheNewID)))
        }
        store.route(ChatEvent.MessageIDConfirmed(localID = "user-1", serverID = "y"))
        assertEquals(listOf("user-2", "y"), store.items.map { it.id })
        assertEquals(listOf("user-1", null), quotes(store))
        assertEquals("nothing in the other conversation has changed", "messageIdConfirmed y", entries.last())

        store.send("c", replyTo = "user-1")
        assertEquals("nothing has this id here", listOf("user-1", null, null), quotes(store))
    }

    @Test
    fun theStoreDoesNotGiveOutAnIDThatWasReceivedOrConfirmed() {
        val store = makeStore()
        store.route(ChatEvent.MessageReceived(message("user-7")))
        store.send("a")
        assertEquals("user-8", store.items.last().id)

        store.route(ChatEvent.MessageIDConfirmed(localID = "user-8", serverID = "user-20"))
        store.send("b")
        assertEquals("user-21", store.items.last().id)
    }

    @Test
    fun anIDWithAHugeNumberDoesNotMoveTheStoresNumbers() {
        val store = makeStore()
        store.route(ChatEvent.MessageReceived(message("user-${Long.MAX_VALUE}")))
        store.send("a")
        assertEquals("user-1", store.items.last().id)
    }

    // --- The connection. ---

    private fun pageRequests() = commands(0).count { it.startsWith("load") }

    @Test
    fun aLostConnectionForgetsTheRequestedPage() {
        val connected = ChatEvent.ConnectionStateChanged(ChatConnectionState.CONNECTED)
        for (state in listOf(ChatConnectionState.RECONNECTING, ChatConnectionState.OFFLINE)) {
            transports.clear()
            val store = makeStore()
            store.route(ChatEvent.MessageReceived(message("top")))
            store.route(connected)
            store.setNearTop(true)
            store.route(connected)
            assertTrue(store.isLoadingEarlier)
            store.route(ChatEvent.ConnectionStateChanged(state))
            assertFalse("$state", store.isLoadingEarlier)
            store.route(connected)
            assertEquals(listOf("load top", "load top"), commands(0))
            store.teardown()
        }
    }

    @Test
    fun olderItemsAreAskedForOnlyWhileThereIsAConnection() {
        val store = makeStore()
        val connected = ChatEvent.ConnectionStateChanged(ChatConnectionState.CONNECTED)
        store.route(ChatEvent.MessageReceived(message("top")))
        for (state in listOf(ChatConnectionState.CONNECTING, ChatConnectionState.RECONNECTING, ChatConnectionState.OFFLINE)) {
            store.route(ChatEvent.ConnectionStateChanged(state))
            store.setNearTop(true)
            assertEquals("$state", 0, pageRequests())
            assertFalse("$state", store.isLoadingEarlier)
        }
        store.route(connected)
        store.route(connected)
        assertEquals(1, pageRequests())

        store.route(ChatEvent.HistoryPage(emptyList(), hasMore = true))
        store.setNearTop(false)
        store.route(connected)
        assertEquals("the reader has moved on", 1, pageRequests())

        store.setNearTop(true)
        store.reconcileRestoredContent("""{"version": 2, "items": [{"type": "system", "id": "s", "text": "another conversation"}]}""")
        store.route(connected)
        assertEquals(listOf("s"), store.items.map { it.id })
        assertEquals("it opens at its end", 2, pageRequests())
    }

    @Test
    fun aTransportThatDoesNotReportItsConnectionIsAskedWhenItBegins() {
        for (closes in listOf(false, true)) {
            val store = makeStore(ChatTransportCapabilities(paging = true))
            transports.subList(0, transports.size - 1).clear()
            store.route(ChatEvent.MessageReceived(message("top")))
            store.setNearTop(true)
            if (closes) {
                store.teardown()
                store.start()
            } else {
                switchTransport()
            }
            assertEquals("closes: $closes", listOf(listOf("load top"), listOf("load top")), transports.map { it.commands })
            assertTrue(store.isLoadingEarlier)
            store.teardown()
        }
    }
}
