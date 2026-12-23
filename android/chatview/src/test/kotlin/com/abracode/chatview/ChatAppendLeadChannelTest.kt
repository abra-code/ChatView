package com.abracode.chatview

import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.put
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.util.UUID

/**
 * The append and lead channels. A port of ChatAppendChannelTests, ChatAppendContextStateTests and
 * ChatLeadChannelTests in Tests/ChatViewTests/ChatTranscriptTests.swift, with a few cases of its own.
 */
class ChatAppendLeadChannelTest {

    private val source = FakeContentSource()
    private val entries = EntrySink()
    private val warnings = mutableListOf<String>()
    private val box = TransportBox()
    private val sendMoment = "2026-08-21T06:55:12Z"

    private fun makeStore(properties: JsonObject = buildJsonObject {}): ChatStore {
        val configuration = ChatConfiguration.fromJson(properties, noopLogger())
        configuration.emitsEntryEvents = true
        val store = ChatStore(
            config = configuration,
            logger = object : ChatLogger {
                override fun log(message: String, level: ChatLogLevel) {
                    if (level == ChatLogLevel.WARNING) warnings.add(message)
                }
            },
            contentSource = source,
            hostEvents = { event -> if (event is ChatHostEvent.Entry) entries.add(event.json) },
            scheduler = ManualChatScheduler(),
            scope = inertScope(),
        )
        store.now = { ChatTimestamp.parse(sendMoment)!!.plusMillis(345) }
        store.start()
        return store
    }

    /** A store with a transport, over the conversation m0, m1. contextState changes only when there is a transport. */
    private fun makePrimedStore(prime: Boolean = true): ChatStore {
        val name = "append-test-" + UUID.randomUUID()
        ChatTransportRegistry.shared.register(name) { _, _ -> FakeInjectTransport().also { box.transport = it } }
        source.config = mapOf("protocol" to name)
        val store = makeStore()
        source.content = mapOf(
            "version" to 1,
            "prime" to prime,
            "items" to listOf(message("m0", "hello", "local"), message("m1", "hi")),
        )
        return store
    }

    private val primeCount get() = box.transport!!.primedHistories.size

    private fun message(id: String, text: String, role: String = "agent"): Map<String, Any> =
        mapOf("type" to "message", "message" to mapOf("id" to id, "role" to role, "text" to text))

    private fun marker(id: String, model: String = "Qwen3 4B", timestamp: String? = "2026-08-21T04:30:00Z"): Map<String, Any> =
        mapOf(
            "type" to "sessionEvent",
            "sessionEvent" to listOfNotNull(
                "id" to id, "kind" to "resumed", "model" to model, timestamp?.let { "timestamp" to it },
            ).toMap(),
        )

    private fun markerJSON(id: String, model: String = "Qwen3 4B", timestamp: String? = "2026-08-21T04:30:00Z"): String =
        anyToJsonElement(marker(id, model, timestamp)).toString()

    private fun restore(vararg items: Map<String, Any>) = mapOf("version" to 1, "items" to items.toList())

    private fun ChatStore.ids() = items.map { it.id }
    private fun ChatStore.event(index: Int = 0) = (items[index] as ChatItem.SessionEventItem).event

    // --- Append. ---

    @Test
    fun appendAddsOneItemAndFiresNoEntry() {
        val store = makeStore()
        source.content = restore(message("m1", "hi"))

        source.appended = marker("se-1")

        assertEquals(listOf("m1", "se-1"), store.ids())
        assertEquals("Qwen3 4B", store.event(1).model)
        assertTrue(entries.rawJSONs().isEmpty())
    }

    @Test
    fun appendTakesEveryShapeAHostMayDeliver() {
        val store = makeStore()
        source.appended = markerJSON("string")
        source.appended = markerJSON("bytes").toByteArray()
        source.appended = anyToJsonElement(marker("json"))
        source.appended = ChatItem.System("item", "Note")
        assertEquals(listOf("string", "bytes", "json", "item"), store.ids())
    }

    @Test
    fun theSameIdIsNotAppendedTwice() {
        val store = makeStore()
        source.appended = marker("se-1")
        source.appended = marker("se-1", model = "a different label")
        assertEquals(listOf("se-1"), store.ids())
        store.teardown()
        store.start()   // subscribes again, which delivers the current value again
        assertEquals(listOf("se-1"), store.ids())
        source.appended = marker("se-2")
        assertEquals(listOf("se-1", "se-2"), store.ids())
    }

    @Test
    fun anItemARestoreAlreadyCarriesIsNotAppended() {
        val store = makeStore()
        source.content = restore(marker("se-1"))
        source.appended = marker("se-1")
        assertEquals(listOf("se-1"), store.ids())
    }

    @Test
    fun aRestoreLetsTheSameMarkerReturn() {
        val store = makeStore()
        source.appended = marker("se-1")
        source.content = restore(message("m0", "hi"))
        assertEquals(listOf("m0"), store.ids())
        source.appended = marker("se-1")
        assertEquals(listOf("m0", "se-1"), store.ids())
    }

    @Test
    fun aValueThatIsNotAnItemIsIgnoredAndReportedOnce() {
        val store = makeStore()
        source.content = restore(message("m1", "hi"))
        source.appended = mapOf("type" to "notAnItemType")
        source.appended = mapOf("type" to "notAnItemType")
        source.appended = "   "
        source.appended = null
        assertEquals(listOf("m1"), store.ids())
        assertEquals(1, warnings.size)
        assertNull("no placeholder, unlike in a transcript", ChatItem.decode(mapOf("id" to "condense-1", "kind" to "resumed")))
    }

    @Test
    fun appendWorksInAReadOnlyViewer() {
        val store = makeStore(buildJsonObject { put("readOnly", true) })
        source.appended = marker("se-1")
        assertEquals(listOf("se-1"), store.ids())
    }

    @Test
    fun findSeesAnAppendedMessage() {
        val store = makeStore()
        store.setFindQuery("needle")
        source.appended = message("h1", "a needle here")
        assertEquals(1, store.find.hits.size)
    }

    @Test
    fun anAppendedIdIsKeptClearOf() {
        val store = makePrimedStore()
        source.appended = message("user-7", "from another session", "local")
        assertTrue(box.transport!!.reservedIDs.last().contains("user-7"))
        store.send("next")
        assertEquals("user-8", store.ids().last())
    }

    @Test
    fun anAppendedMarkerLeavesTheContextSynced() {
        val store = makePrimedStore()
        val before = primeCount
        source.appended = marker("se-1")
        assertEquals(ChatContextState.SYNCED, store.contextState)
        assertEquals(before, primeCount)
    }

    @Test
    fun anAppendedMessageMarksTheContextPendingUnlessItIsEmpty() {
        val store = makePrimedStore()
        source.appended = message("h1", "")
        assertEquals(ChatContextState.SYNCED, store.contextState)
        source.appended = message("h2", "never sent")
        assertEquals(ChatContextState.PENDING, store.contextState)
    }

    @Test
    fun aMarkerDuringATurnLeavesTheContextSynced() {
        val store = makePrimedStore()
        store.send("and now?")
        store.route(ChatEvent.MessageStart("a2", ChatRole.AGENT))
        store.route(ChatEvent.MessageDelta("a2", "answering"))

        source.appended = marker("se-1")

        assertEquals(ChatContextState.SYNCED, store.contextState)
        store.route(ChatEvent.MessageEnd("a2", "end_turn"))
        val before = primeCount
        store.send("still here")
        assertEquals("nothing is primed again", before, primeCount)
    }

    @Test
    fun aMessageDuringATurnStillMarksTheContextPending() {
        val store = makePrimedStore()
        store.send("and now?")
        store.route(ChatEvent.MessageStart("a2", ChatRole.AGENT))
        source.appended = message("h1", "never sent")
        assertEquals(ChatContextState.PENDING, store.contextState)
    }

    @Test
    fun aMarkerDoesNotMakeACanceledTurnLookClean() {
        val store = makePrimedStore()
        store.send("and now?")
        store.route(ChatEvent.MessageStart("a2", ChatRole.AGENT))
        source.appended = marker("se-2")
        store.route(ChatEvent.MessageEnd("a2", "cancelled"))
        assertEquals(ChatContextState.PENDING, store.contextState)
        val before = primeCount
        store.send("again")
        assertEquals(before + 1, primeCount)
    }

    @Test
    fun anAppendedMessageLeavesAFreshContextFresh() {
        val store = makePrimedStore(prime = false)
        val before = primeCount
        source.appended = message("h1", "never sent")
        assertEquals(ChatContextState.FRESH, store.contextState)
        assertEquals(before, primeCount)
    }

    // --- Lead. ---

    @Test
    fun aHeldItemIsShownOnlyInFrontOfTheNextMessage() {
        val store = makeStore()
        source.content = restore(message("m1", "hi"))
        source.lead = markerJSON("se-1")
        assertEquals(listOf("m1"), store.ids())

        store.send("what changed?")

        assertEquals(listOf("m1", "se-1", "user-1"), store.ids())
    }

    @Test
    fun theMessagesEntryCarriesTheItemAsPlaced() {
        val store = makeStore()
        source.lead = markerJSON("se-1", timestamp = null)

        store.send("what changed?")
        store.send("and then?")

        assertEquals("the marker has no entry of its own", listOf("user-1", "user-2"), entries.envelopes().map { it.id })
        val (first, second) = entries.rawJSONs()
        // The exact spelling, which a host may look for before it parses.
        assertTrue(first, first.contains("\"lead\":["))
        val lead = chatJson.parseToJsonElement(first).jsonObject.getValue("lead").jsonArray
        assertEquals(listOf(store.items[0]), lead.map { ChatItem.decode(it) })
        assertEquals(sendMoment, store.event().timestamp)
        assertFalse(second, second.contains("\"lead\""))
    }

    @Test
    fun anItemWithATimestampKeepsIt() {
        val store = makeStore()
        source.lead = markerJSON("se-1", timestamp = "2026-08-21T04:30:00Z")
        store.send("what changed?")
        assertEquals("2026-08-21T04:30:00Z", store.event().timestamp)
    }

    @Test
    fun everyKindThatCanCarryATimestampIsStamped() {
        val image = ChatImage(url = "https://example.com/a.png")
        fun items(stamp: String?) = listOf(
            ChatItem.Message(ChatMessage(id = "1", role = ChatRole.AGENT, text = "a", timestamp = stamp)),
            ChatItem.Thought(ChatMessage(id = "2", role = ChatRole.AGENT, text = "a", timestamp = stamp)),
            ChatItem.File(ChatFile(id = "3", role = ChatRole.AGENT, name = "a", timestamp = stamp)),
            ChatItem.Image(ChatImageItem(id = "4", role = ChatRole.AGENT, image = image, timestamp = stamp)),
            ChatItem.MemberEventItem(MemberEvent(id = "5", kind = MemberEvent.Kind.JOINED, timestamp = stamp)),
            ChatItem.CallEventItem(CallEvent(id = "6", kind = CallEvent.Kind.COMPLETED, timestamp = stamp)),
            ChatItem.SessionEventItem(SessionEvent(id = "7", kind = SessionEvent.Kind.STARTED, timestamp = stamp)),
            ChatItem.System("8", "a"),
            ChatItem.Error("9", "a"),
        )
        assertEquals(items("now"), items(null).map { it.stampedIfUnstamped("now") })
        assertEquals(items("then"), items("then").map { it.stampedIfUnstamped("now") })
    }

    @Test
    fun theValueIsTheWholeListInOrder() {
        val store = makeStore()
        source.lead = markerJSON("old")
        source.lead = markerJSON("se-1", timestamp = null) + "\n\n" + markerJSON("se-2", timestamp = null) + "\n"
        store.send("go on")
        assertEquals(listOf("se-1", "se-2", "user-1"), store.ids())
        assertEquals("one moment for both", store.event(0).timestamp, store.event(1).timestamp)
    }

    @Test
    fun aLineSeparatorInsideAStringDoesNotSplitTheItem() {
        val model = "Qwen" + String(Character.toChars(0x2028)) + "3"
        val store = makeStore()
        source.lead = markerJSON("se-1", model = model)
        store.send("go on")
        assertEquals(model, store.event().model)
    }

    @Test
    fun anEmptyValueWithdraws() {
        for (empty in listOf("", " \n ", null, emptyList<Any>(), ByteArray(0))) {
            val store = makeStore()
            source.lead = listOf(marker("se-1"))
            source.lead = empty
            store.send("hello")
            assertEquals("$empty", listOf("user-1"), store.ids())
            store.teardown()
        }
        assertTrue(warnings.isEmpty())
    }

    @Test
    fun aValueWithNothingReadableDoesNotWithdraw() {
        for (bad in listOf("{\"type\": \"nonsense\"}", byteArrayOf(-1, -2, -1), 5)) {
            source.lead = null
            warnings.clear()
            val store = makeStore()
            source.lead = markerJSON("se-1")
            source.lead = bad
            source.lead = bad
            store.send("hello")
            assertEquals("$bad", listOf("se-1", "user-1"), store.ids())
            assertEquals("$bad", 1, warnings.size)
            store.teardown()
        }
    }

    @Test
    fun bytesWithABadByteInsideAStringAreRefused() {
        val bytes = markerJSON("bad", model = "#").toByteArray()
        bytes[bytes.indexOf('#'.code.toByte())] = -1
        val store = makeStore()
        source.lead = markerJSON("se-1")
        source.lead = bytes
        source.appended = bytes
        store.send("hello")
        assertEquals(listOf("se-1", "user-1"), store.ids())
    }

    @Test
    fun aLineThatWillNotDecodeCostsOnlyThatLine() {
        val store = makeStore()
        source.lead = "{\"type\": \"nonsense\"}\n" + markerJSON("se-2")
        store.send("hello")
        assertEquals(listOf("se-2", "user-1"), store.ids())
    }

    @Test
    fun aPlacedItemIsNotPlacedAgain() {
        val store = makeStore()
        source.lead = markerJSON("se-1")
        store.send("first")
        source.lead = markerJSON("se-1")
        store.send("second")
        assertEquals(listOf("se-1", "user-1", "user-2"), store.ids())
        // Not even after a restore without it.
        source.content = restore(message("m1", "hi"))
        source.lead = markerJSON("se-1")
        store.send("third")
        assertFalse("se-1" in store.ids())
    }

    @Test
    fun aRestoreLeavesTheWaitingItemWaiting() {
        val store = makeStore()
        source.lead = markerJSON("se-1")
        source.content = restore(message("m1", "hi"))
        store.send("and now?")
        assertEquals(listOf("m1", "se-1", "user-1"), store.ids())
    }

    @Test
    fun anItemTheTranscriptAlreadyHasIsNotPlaced() {
        val store = makeStore()
        source.content = restore(marker("se-1"))
        source.lead = markerJSON("se-1")
        // This one starts waiting, and then a restore brings it.
        source.lead = markerJSON("se-2")
        source.content = restore(marker("se-1"), marker("se-2"))
        store.send("hello")
        assertEquals(listOf("se-1", "se-2", "user-1"), store.ids())
        assertFalse(entries.rawJSONs().single().contains("\"lead\""))
    }

    @Test
    fun anItemInTheTranscriptWhenTheListArrivesIsNotHeld() {
        val store = makeStore()
        source.content = restore(marker("se-1"))
        source.lead = markerJSON("se-1")
        source.content = restore(message("m1", "hi"))
        store.send("hello")
        assertEquals(listOf("m1", "user-1"), store.ids())
    }

    @Test
    fun teardownStopsListening() {
        val store = makeStore()
        store.teardown()
        source.lead = markerJSON("se-1")
        source.appended = marker("se-2")
        store.send("hello")
        assertEquals(listOf("user-1"), store.ids())
    }

    @Test
    fun aPlacedMarkerLeavesTheContextSynced() {
        val store = makePrimedStore()
        val before = primeCount
        source.lead = marker("se-9")
        store.send("and now?")
        assertEquals(ChatContextState.SYNCED, store.contextState)
        assertEquals(before, primeCount)
        assertTrue(box.transport!!.reservedIDs.last().contains("se-9"))
    }

    @Test
    fun aPlacedMessageIsPrimedWithTheSameSend() {
        val store = makePrimedStore()
        val before = primeCount
        source.lead = message("h1", "never sent")
        store.send("and now?")
        assertEquals(listOf("m0", "m1", "h1", "user-1"), store.ids())
        assertEquals(before + 1, primeCount)
        assertEquals(listOf("m0", "m1", "h1"), box.transport!!.primedHistories.last().map { it.id })
        assertEquals(ChatContextState.SYNCED, store.contextState)
    }

    @Test
    fun aPlacedMessageLeavesAFreshContextFresh() {
        val store = makePrimedStore(prime = false)
        val before = primeCount
        source.lead = message("h1", "never sent")
        store.send("and now?")
        assertEquals(listOf("m0", "m1", "h1", "user-1"), store.ids())
        assertEquals(ChatContextState.FRESH, store.contextState)
        assertEquals(before, primeCount)
    }
}
