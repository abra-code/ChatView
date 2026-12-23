package com.abracode.chatview

// On device: a document that names no alignment draws the single layout - full-width rows under role labels, with
// the person-to-person items left out - opens at the newest message, and finds a row that has left-out items above it.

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

class SingleAlignmentInstrumentedTest {

    @get:Rule
    val rule = createComposeRule()

    private fun mount(items: List<ChatItem>) {
        val content = chatJson.encodeToJsonElement(ChatTranscript.serializer(), ChatTranscript(version = 2, items = items))
        val props = buildJsonObject {
            putJsonObject("roles") {
                putJsonObject("local") { put("label", "Asker") }
                putJsonObject("agent") { put("label", "Helper") }
            }
            put("readOnly", true)
            put("content", content)
        }
        val configuration = ChatConfiguration.fromJson(props, ConsoleChatLogger())
        rule.setContent { MaterialTheme { Box(Modifier.fillMaxSize()) { ChatView(configuration = configuration) } } }
        rule.waitForIdle()
    }

    @Test
    fun messagesCarryTheirRoleLabelsAndFilesAreLeftOut() {
        mount(
            listOf(
                ChatItem.Message(ChatMessage(id = "m1", role = ChatRole.LOCAL, text = "A question")),
                ChatItem.File(ChatFile(id = "f1", role = ChatRole.AGENT, name = "report.pdf")),
                ChatItem.Message(ChatMessage(id = "m2", role = ChatRole.AGENT, text = "An answer")),
            ),
        )
        // The own message has a label too, which dual alignment never gives it.
        rule.onNodeWithText("Asker").assertIsDisplayed()
        rule.onNodeWithText("Helper").assertIsDisplayed()
        rule.onNodeWithText("An answer", substring = true).assertIsDisplayed()
        rule.onNodeWithText("report.pdf", substring = true).assertDoesNotExist()
    }

    // Every other item has no row.
    private fun interleavedConversation(): List<ChatItem> = (1..40).flatMap {
        val text = if (it == 10) "Message 10 needle" else "Message $it"
        listOf(
            ChatItem.Message(ChatMessage(id = "m$it", role = ChatRole.AGENT, text = text)),
            ChatItem.File(ChatFile(id = "f$it", role = ChatRole.AGENT, name = "file$it")),
        )
    }

    @Test
    fun aLongConversationOpensAtTheNewestMessage() {
        mount(interleavedConversation())
        rule.onNodeWithText("Message 40", substring = true).assertIsDisplayed()
        rule.onNodeWithContentDescription("Jump to latest").assertDoesNotExist()
    }

    @Test
    fun findScrollsToTheRowPastTheLeftOutItems() {
        // Nine files come before the hit. A row index counted over all items would land nine rows too far down,
        // with the hit out of view; the bottom index needs no such test, as the list clamps one that is too large.
        mount(interleavedConversation())
        rule.onNodeWithTag("chat.findButton").performClick()
        rule.onNodeWithTag("chat.findField").performTextInput("needle")
        rule.waitUntil(5_000) {
            runCatching { rule.onNodeWithText("Message 10 needle", substring = true).assertIsDisplayed() }.isSuccess
        }
        rule.waitForIdle()
        rule.onNodeWithContentDescription("Jump to latest").assertIsDisplayed()
    }
}
