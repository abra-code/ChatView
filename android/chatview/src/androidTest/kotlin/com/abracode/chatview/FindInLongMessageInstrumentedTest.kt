package com.abracode.chatview

// On device: a find brings the match itself into view, also far down in a message that is longer than the screen.

import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.material3.MaterialTheme
import androidx.compose.ui.Modifier
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.test.onNodeWithContentDescription
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performTextInput
import com.abracode.chatview.ui.ChatView
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.put
import kotlinx.serialization.json.putJsonObject
import org.junit.Rule
import org.junit.Test

class FindInLongMessageInstrumentedTest {

    @get:Rule
    val rule = createComposeRule()

    /** A message of 100 paragraphs, some of them with the word, after twenty short messages and before some more. */
    private fun mount(alignment: String, needles: List<Int>, messagesAfter: Int = 20) {
        val long = (1..100).joinToString("\n\n") { if (it in needles) "Paragraph $it needle" else "Paragraph $it" }
        fun short(range: IntRange) = range.map { ChatItem.Message(ChatMessage(id = "m$it", role = ChatRole.AGENT, text = "Message $it")) }
        val items = short(1..20) + ChatItem.Message(ChatMessage(id = "long", role = ChatRole.AGENT, text = long)) + short(21..20 + messagesAfter)
        val configuration = ChatConfiguration.fromJson(
            buildJsonObject {
                put("readOnly", true)
                putJsonObject("appearance") { put("alignment", alignment) }
                put("content", chatJson.encodeToJsonElement(ChatTranscript.serializer(), ChatTranscript(version = 2, items = items)))
            },
            ConsoleChatLogger(),
        )
        rule.setContent { MaterialTheme { Box(Modifier.fillMaxSize()) { ChatView(configuration = configuration) } } }
        rule.waitForIdle()
    }

    private fun find(count: Int) {
        rule.onNodeWithTag("chat.findButton").performClick()
        rule.onNodeWithTag("chat.findField").performTextInput("needle")
        rule.waitUntil(5_000) { runCatching { rule.onNodeWithText("1 of $count").assertIsDisplayed() }.isSuccess }
        rule.waitForIdle()
    }

    private fun assertEachMatchComesIntoView(alignment: String) {
        val needles = listOf(5, 60, 97)
        mount(alignment, needles)
        find(count = 3)
        for (paragraph in needles + needles.first()) {
            rule.waitForIdle()
            rule.onNodeWithText("Paragraph $paragraph needle").assertIsDisplayed()
            rule.onNodeWithContentDescription("Jump to latest").assertIsDisplayed()
            rule.onNodeWithContentDescription("Next match").performClick()
        }
        // Back over the start: from the second to the first and to the last.
        rule.onNodeWithContentDescription("Previous match").performClick()
        rule.onNodeWithContentDescription("Previous match").performClick()
        rule.waitForIdle()
        rule.onNodeWithText("Paragraph ${needles.last()} needle").assertIsDisplayed()
    }

    /** The match is on screen when the scroll to the top of its message begins, and leaves it. */
    private fun assertAMatchNearTheEndComesIntoView(alignment: String) {
        mount(alignment, listOf(97), messagesAfter = 3)
        find(count = 1)
        rule.onNodeWithText("Paragraph 97 needle").assertIsDisplayed()
    }

    @Test
    fun aMatchNearTheEndComesIntoViewInSingleAlignment() = assertAMatchNearTheEndComesIntoView("single")

    @Test
    fun aMatchNearTheEndComesIntoViewInDualAlignment() = assertAMatchNearTheEndComesIntoView("dual")

    @Test
    fun eachMatchComesIntoViewInSingleAlignment() = assertEachMatchComesIntoView("single")

    @Test
    fun eachMatchComesIntoViewInDualAlignment() = assertEachMatchComesIntoView("dual")
}
