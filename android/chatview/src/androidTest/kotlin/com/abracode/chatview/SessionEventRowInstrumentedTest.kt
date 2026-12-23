package com.abracode.chatview

// On device: the session marker is drawn in both alignments, its digest opens and closes, and a long model name leaves
// room for the lines beside it.

import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.material3.MaterialTheme
import androidx.compose.ui.Modifier
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.getUnclippedBoundsInRoot
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.test.onAllNodesWithText
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.onRoot
import androidx.compose.ui.test.performClick
import androidx.compose.ui.unit.dp
import com.abracode.chatview.ui.ChatView
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.put
import kotlinx.serialization.json.putJsonObject
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test

class SessionEventRowInstrumentedTest {

    @get:Rule
    val rule = createComposeRule()

    private fun mount(event: SessionEvent, alignment: String) {
        val transcript = ChatTranscript(version = 1, items = listOf(ChatItem.SessionEventItem(event)))
        val props = buildJsonObject {
            putJsonObject("appearance") { put("alignment", alignment) }
            put("readOnly", true)
            put("content", chatJson.encodeToJsonElement(ChatTranscript.serializer(), transcript))
        }
        val configuration = ChatConfiguration.fromJson(props, ConsoleChatLogger())
        rule.setContent { MaterialTheme { Box(Modifier.fillMaxSize()) { ChatView(configuration = configuration) } } }
        rule.waitForIdle()
    }

    private val digest = SessionDigest(
        summarizer = "Qwen3 4B",
        droppedTurns = 64,
        unresolvedIntent = "finish the decoder",
        decisions = listOf("mirror the Swift decoder"),
    )

    @Test
    fun theDigestOpensAndCloses() {
        mount(SessionEvent(id = "s", kind = SessionEvent.Kind.RESUMED, digest = digest), "single")
        rule.onNodeWithText("Resumed - 64 earlier messages summarized by Qwen3 4B").assertIsDisplayed()
        rule.onNodeWithTag("chat.sessionEvent.digest").assertDoesNotExist()

        rule.onNodeWithTag("chat.sessionEvent.header").performClick()
        rule.onNodeWithText("Working on").assertIsDisplayed()
        rule.onNodeWithText("- mirror the Swift decoder").assertIsDisplayed()
        rule.onNodeWithText("Established").assertDoesNotExist()

        rule.onNodeWithTag("chat.sessionEvent.header").performClick()
        rule.onNodeWithTag("chat.sessionEvent.digest").assertDoesNotExist()
    }

    private val longModel = "a-model-with-a-name-that-does-not-fit-".repeat(5)

    private fun assertRoomForTheLines(caption: String) {
        // Unmerged, because the digest row merges the caption into the button. The text inside the caption matches too.
        val bounds = rule.onAllNodesWithText(caption, useUnmergedTree = true)[0].getUnclippedBoundsInRoot()
        val root = rule.onRoot().getUnclippedBoundsInRoot()
        // The transcript's inset, the shortest line and the space beside the caption, less a pixel of rounding.
        val room = 12.dp + 24.dp + 10.dp - 1.dp
        assertTrue("$bounds in $root", bounds.left - root.left >= room && root.right - bounds.right >= room)
        assertTrue("$bounds wraps", bounds.bottom - bounds.top > 30.dp)
    }

    @Test
    fun aLongModelNameLeavesRoomForTheLines() {
        mount(SessionEvent(id = "s", kind = SessionEvent.Kind.STARTED, model = longModel), "single")
        assertRoomForTheLines("Started with $longModel")
    }

    @Test
    fun aLongNameInADigestRowLeavesRoomForTheLinesToo() {
        mount(SessionEvent(id = "s", kind = SessionEvent.Kind.RESUMED, digest = digest.copy(summarizer = longModel)), "single")
        assertRoomForTheLines("Resumed - 64 earlier messages summarized by $longModel")
    }

    @Test
    fun dualAlignmentDrawsOneCaption() {
        mount(SessionEvent(id = "s", kind = SessionEvent.Kind.MODEL_CHANGED, model = "Gemma 4"), "dual")
        rule.onNodeWithText("Switched to Gemma 4").assertIsDisplayed()
        rule.onNodeWithTag("chat.sessionEvent.header").assertDoesNotExist()
    }
}
