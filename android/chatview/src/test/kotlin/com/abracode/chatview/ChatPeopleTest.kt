package com.abracode.chatview

// Port of Tests/ChatViewTests/ChatPeopleTests.swift: items that arrive more than once, and what people were doing when a
// session ends - typing, sending, or loading earlier history.

import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.ExperimentalCoroutinesApi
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
    private val sinks = mutableListOf<CommandSink>()
    private val stores = mutableListOf<ChatStore>()

    /** Each entry as "type id", with "updated" when the host has it already. */
    private val entries = mutableListOf<String>()
    private var onEntry: (() -> Unit)? = null

    private fun makeStore(capabilities: ChatTransportCapabilities = allCaps()): ChatStore {
        ChatTransportRegistry.shared.register(protocolName) { _, _ ->
            MockP2PTransport(capabilities, CommandSink().also { sinks.add(it) })
        }
        val configuration = ChatConfiguration.fromJson(
            buildJsonObject { putJsonObject("features") { put("replies", true) } }, noopLogger(),
        )
        configuration.emitsEntryEvents = true
        val store = ChatStore(
            config = configuration,
            logger = noopLogger(),
            contentSource = source,
            hostEvents = { event ->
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

    private fun commands(transport: Int) = sinks[transport].all().map {
        when (it) {
            is ChatCommand.SetTyping -> "typing ${it.isTyping}"
            is ChatCommand.SendMessage -> "message ${it.localID}"
            is ChatCommand.LoadEarlier -> "load ${it.beforeItemID}"
            else -> it.toString()
        }
    }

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

    @Test
    fun aLostConnectionForgetsTheRequestedPage() {
        for (state in listOf(ChatConnectionState.RECONNECTING, ChatConnectionState.OFFLINE)) {
            sinks.clear()
            val store = makeStore()
            store.route(ChatEvent.MessageReceived(message("top")))
            store.scrolledNearTop()
            store.route(ChatEvent.ConnectionStateChanged(ChatConnectionState.CONNECTED))
            assertTrue(store.isLoadingEarlier)
            store.route(ChatEvent.ConnectionStateChanged(state))
            assertFalse("$state", store.isLoadingEarlier)
            store.scrolledNearTop()
            assertEquals(listOf("load top", "load top"), commands(0))
        }
    }
}
