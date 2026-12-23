package com.abracode.chatview

// On device: a find that does not move the transcript off its end leaves it following the newest message.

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
import org.junit.Rule
import org.junit.Test

class JumpToLatestInstrumentedTest {

    @get:Rule
    val rule = createComposeRule()

    private class AppendSource : ChatContentSource {
        var append: (Any?) -> Unit = {}
        override fun observeChatContent(handler: (Any?) -> Unit): Cancellable = Cancellable { }
        override fun observeChatConfig(handler: (Any?) -> Unit): Cancellable = Cancellable { }
        override fun observeChatAppend(handler: (Any?) -> Unit): Cancellable {
            append = handler
            return Cancellable { }
        }
    }

    private fun message(id: Int, text: String) =
        ChatItem.Message(ChatMessage(id = "m$id", role = ChatRole.AGENT, text = text))

    @Test
    fun aFindInAConversationThatFitsLeavesItAtTheLatest() {
        val source = AppendSource()
        val configuration = ChatConfiguration.fromJson(buildJsonObject { put("readOnly", true) }, ConsoleChatLogger())
        rule.setContent {
            MaterialTheme { Box(Modifier.fillMaxSize()) { ChatView(configuration = configuration, contentSource = source) } }
        }
        rule.runOnIdle { (1..3).forEach { source.append(message(it, if (it == 1) "A needle" else "Message $it")) } }

        rule.onNodeWithTag("chat.findButton").performClick()
        rule.onNodeWithTag("chat.findField").performTextInput("needle")
        rule.waitUntil(5_000) { runCatching { rule.onNodeWithText("1 of 1").assertIsDisplayed() }.isSuccess }
        rule.waitForIdle()
        rule.onNodeWithContentDescription("Jump to latest").assertDoesNotExist()

        // And it is really at the latest: more messages than fit are followed. The last but one, because the list can
        // stay one row behind.
        (4..30).forEach { id -> rule.runOnIdle { source.append(message(id, "Message $id")) } }
        rule.waitForIdle()
        rule.onNodeWithText("Message 29", substring = true).assertIsDisplayed()
    }
}
