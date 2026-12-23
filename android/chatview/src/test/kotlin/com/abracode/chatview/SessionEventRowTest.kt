package com.abracode.chatview

import com.abracode.chatview.ui.displayedSessionEventLines
import com.abracode.chatview.ui.sessionEventLines
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.jsonObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * The words of a session marker, the find over them, and the two events beside it. The words are ported from
 * Tests/ChatViewTests/SessionEventTests.swift.
 */
class SessionEventRowTest {

    private val moment = "2026-08-17T15:42:00Z"

    private fun event(
        kind: SessionEvent.Kind = SessionEvent.Kind.RESUMED,
        timestamp: String? = null,
        model: String? = null,
        digest: SessionDigest? = null,
    ) = SessionEvent(id = "se-1", kind = kind, timestamp = timestamp, model = model, digest = digest)

    // --- The words. ---

    @Test
    fun theHeadlineSaysWhatIsKnown() {
        assertEquals("Started", sessionEventLines(event(SessionEvent.Kind.STARTED)).joined)
        assertEquals("an empty model is no model", "Started", sessionEventLines(event(SessionEvent.Kind.STARTED, model = "")).joined)
        assertEquals("Resumed with Qwen3 4B", sessionEventLines(event(model = "Qwen3 4B")).joined)
        assertEquals("Switched to Llama 3.1 8B", sessionEventLines(event(SessionEvent.Kind.MODEL_CHANGED, model = "Llama 3.1 8B")).joined)
    }

    @Test
    fun theTimeIsALineOfItsOwn() {
        val lines = sessionEventLines(event(timestamp = moment))
        assertEquals("Resumed", lines.headline)
        // The format depends on the locale, so this says what the time is not: the wire string.
        assertFalse(lines.timestamp!!, lines.timestamp!!.contains("T15:42:00Z"))
        assertTrue(lines.timestamp!!, lines.timestamp!!.contains("2026"))
        assertEquals("Resumed ${lines.timestamp}", lines.joined)
        assertNull("a time that does not parse is not shown", sessionEventLines(event(timestamp = "not-a-date")).timestamp)
    }

    @Test
    fun aDigestHeadlineSaysHowMuchWasSummarizedAndByWhom() {
        fun headline(digest: SessionDigest) = sessionEventLines(event(timestamp = moment, model = "Qwen3 30B"), digest).headline
        assertEquals(
            "Resumed - 64 earlier messages summarized by Qwen3 4B",
            headline(SessionDigest(summarizer = "Qwen3 4B", droppedTurns = 64)),
        )
        assertEquals("Resumed - 1 earlier message summarized", headline(SessionDigest(summarizer = "", droppedTurns = 1)))
        assertEquals("Resumed - earlier messages summarized", headline(SessionDigest()))
    }

    @Test
    fun aDigestWithNothingToShowDoesNotChangeTheRow() {
        val lines = displayedSessionEventLines(event(model = "Gemma 4", digest = SessionDigest(droppedTurns = 64)))
        assertEquals("Resumed with Gemma 4", lines.headline)
        val full = displayedSessionEventLines(event(model = "Gemma 4", digest = SessionDigest(decisions = listOf("a"))))
        assertEquals("Resumed - earlier messages summarized", full.headline)
    }

    // --- Find. ---

    @Test
    fun findSearchesTheDrawnHeadline() {
        val item = ChatItem.SessionEventItem(event(timestamp = moment, model = "Gemma 4", digest = SessionDigest(droppedTurns = 64)))
        val hit = ChatSearch.matches(listOf(item), "gemma").single()
        assertEquals(ChatSearchField.CAPTION, hit.field)
        val drawn = displayedSessionEventLines(item.event).headline
        assertEquals("Gemma", drawn.substring(hit.range.start, hit.range.end))
        assertTrue("the time is not searched", ChatSearch.matches(listOf(item), "2026").isEmpty())
        assertTrue(ChatSearch.matches(listOf(item), "gemma", scope = setOf(ChatSearchScope.THOUGHTS)).isEmpty())
    }

    // --- The events. ---

    private val entries = EntrySink()

    private fun makeStore(): ChatStore {
        val configuration = ChatConfiguration.fromJson(buildJsonObject {}, noopLogger())
        configuration.emitsEntryEvents = true
        return ChatStore(
            config = configuration,
            logger = noopLogger(),
            hostEvents = { event -> if (event is ChatHostEvent.Entry) entries.add(event.json) },
            scheduler = ManualChatScheduler(),
            scope = inertScope(),
        )
    }

    @Test
    fun aReportedMarkerIsShownAndItsEntryRestores() {
        val store = makeStore()
        store.setFindQuery("gemma")
        val marker = ChatItem.SessionEventItem(event(model = "Gemma 4", digest = SessionDigest(decisions = listOf("a"), droppedTurns = 2)))
        store.route(ChatEvent.SessionEventReceived(marker.event.copy(digest = null)))
        store.route(ChatEvent.SessionEventReceived(marker.event.copy(id = "se-2")))

        assertEquals(listOf("se-1", "se-2"), store.items.map { it.id })
        assertEquals(1, store.find.hits.size)
        val envelopes = entries.envelopes()
        assertEquals(listOf("sessionEvent", "sessionEvent"), envelopes.map { it.type })
        // The payload is the item with its type, or the host could not give it back.
        assertEquals(store.items.toList(), entries.rawJSONs().map { ChatItem.decode(chatJson.parseToJsonElement(it).jsonObject["data"]) })
    }

    @Test
    fun aTransientLineIsShownOnceAndNeverJournaled() {
        val store = makeStore()
        store.route(ChatEvent.TransientSystem("Not summarized"))
        store.route(ChatEvent.TransientSystem("Not summarized"))
        assertEquals(listOf<ChatItem>(ChatItem.System("system-1", "Not summarized")), store.items.toList())
        assertTrue(entries.rawJSONs().isEmpty())

        store.route(ChatEvent.System("Journaled"))
        store.route(ChatEvent.TransientSystem("Not summarized"))
        assertEquals(listOf("system-1", "system-2", "system-3"), store.items.map { it.id })
        assertEquals(listOf("system-2"), entries.envelopes().map { it.id })
    }
}
