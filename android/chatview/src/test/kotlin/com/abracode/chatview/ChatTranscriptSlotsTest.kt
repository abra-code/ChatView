package com.abracode.chatview

import com.abracode.chatview.ui.TranscriptSlots
import com.abracode.chatview.ui.drawnItems
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/** Which items get a row in each alignment, and the list indices the scrolling code computes from them. */
class ChatTranscriptSlotsTest {

    private val items: List<ChatItem> = listOf(
        ChatItem.SessionEventItem(SessionEvent(id = "session", kind = SessionEvent.Kind.STARTED)),
        ChatItem.Message(ChatMessage(id = "message", role = ChatRole.LOCAL, text = "Hi")),
        ChatItem.File(ChatFile(id = "file", role = ChatRole.REMOTE, name = "a.pdf")),
        ChatItem.Thought(ChatMessage(id = "thought", role = ChatRole.AGENT, text = "Hm")),
        ChatItem.MemberEventItem(MemberEvent(id = "member", kind = MemberEvent.Kind.JOINED)),
        ChatItem.ToolCall(
            ToolCallModel(
                id = "tool", title = "Read", kind = ToolCallModel.Kind.READ,
                status = ToolCallModel.Status.COMPLETED, contentText = "",
            ),
        ),
        ChatItem.CallEventItem(CallEvent(id = "call", kind = CallEvent.Kind.COMPLETED)),
        ChatItem.Image(ChatImageItem(id = "image", role = ChatRole.AGENT, image = ChatImage(url = "https://example.com/a.png"))),
        ChatItem.System("system", "Note"),
        ChatItem.Error("error", "Failed"),
    )

    private fun slots(isDual: Boolean, loading: Boolean = false, typing: Boolean = false, awaiting: Boolean = false) =
        TranscriptSlots(isDual, isLoadingEarlier = loading, rowCount = 5, isTyping = typing, isAwaiting = awaiting)

    @Test
    fun singleAlignmentLeavesOutPersonToPersonItemsAndSessionMarkers() {
        assertEquals(
            listOf("message", "thought", "tool", "image", "system", "error"),
            drawnItems(items, isDual = false).map { it.id },
        )
    }

    @Test
    fun dualAlignmentKeepsEveryItem() {
        assertEquals(items, drawnItems(items, isDual = true))
    }

    @Test
    fun dualSlotsCountTheSentinelTheHeaderAndTheIndicators() {
        assertEquals(1, slots(isDual = true).firstRowIndex)
        assertEquals(6, slots(isDual = true).bottomIndex)
        assertEquals(2, slots(isDual = true, loading = true).firstRowIndex)
        assertEquals(9, slots(isDual = true, loading = true, typing = true, awaiting = true).bottomIndex)
    }

    @Test
    fun singleSlotsHaveOnlyTheAwaitingIndicatorBesideTheRows() {
        val plain = slots(isDual = false, loading = true, typing = true)
        assertFalse(plain.showsLoadEarlier)
        assertFalse(plain.showsTyping)
        assertEquals(0, plain.firstRowIndex)
        assertEquals(5, plain.bottomIndex)
        assertEquals(6, slots(isDual = false, awaiting = true).bottomIndex)
        assertTrue(slots(isDual = true, typing = true).showsTyping)
    }
}
