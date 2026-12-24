package com.abracode.chatview

// On device: where the reader is after older items have arrived. Port of Tests/ChatViewTests/ChatPagingPlaceTests.swift.

import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.material3.MaterialTheme
import androidx.compose.ui.Modifier
import androidx.compose.ui.semantics.SemanticsActions
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.test.onNodeWithContentDescription
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performSemanticsAction
import com.abracode.chatview.ui.ChatView
import kotlinx.coroutines.channels.Channel
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.put
import kotlinx.serialization.json.putJsonObject
import org.junit.Assert.assertEquals
import org.junit.Rule
import org.junit.Test
import java.util.UUID

class PagingPlaceInstrumentedTest {

    @get:Rule
    val rule = createComposeRule()

    private class PagingTransport : ChatTransport {
        override val capabilities = ChatTransportCapabilities(paging = true, reportsConnectionState = true)
        override val events = Channel<ChatEvent>(Channel.UNLIMITED)
        val requests = mutableListOf<String>()
        override suspend fun start() {}
        override suspend fun send(command: ChatCommand) {
            if (command is ChatCommand.LoadEarlier) requests.add(command.beforeItemID)
        }
        override suspend fun stop() {
            events.close()
        }
    }

    private class FixedConfigSource(private val protocol: String) : ChatContentSource {
        override fun observeChatContent(handler: (Any?) -> Unit): Cancellable = Cancellable { }
        override fun observeChatConfig(handler: (Any?) -> Unit): Cancellable {
            handler(mapOf("protocol" to protocol))
            return Cancellable { }
        }
    }

    private val transport = PagingTransport()

    /** From two people, so that the first row keeps its distance from the one above it. */
    private fun message(name: String, number: Int) =
        ChatMessage(id = "$name-$number", role = ChatRole.REMOTE, text = "$name $number", senderID = name)

    private val olderPage = ChatEvent.HistoryPage((0..29).map { ChatItem.Message(message("older", it)) }, hasMore = false)
    private val connected = ChatEvent.ConnectionStateChanged(ChatConnectionState.CONNECTED)

    private fun feed(vararg events: ChatEvent) {
        rule.runOnIdle { events.forEach { transport.events.trySend(it) } }
        rule.waitForIdle()
    }

    private fun mount() {
        val name = "paging-" + UUID.randomUUID()
        ChatTransportRegistry.shared.register(name) { _, _ -> transport }
        val configuration = ChatConfiguration.fromJson(buildJsonObject { putJsonObject("appearance") { put("alignment", "dual") } }, ConsoleChatLogger())
        val source = FixedConfigSource(name)
        rule.setContent {
            MaterialTheme { Box(Modifier.fillMaxSize()) { ChatView(configuration = configuration, contentSource = source) } }
        }
        rule.waitForIdle()
        (0..29).forEach { feed(ChatEvent.MessageReceived(message("new", it))) }
    }

    private fun scroll(by: Float) {
        rule.onNodeWithTag("chat.transcript").performSemanticsAction(SemanticsActions.ScrollBy) { it(0f, by) }
        rule.waitForIdle()
    }

    private fun top(text: String) = rule.onNodeWithText(text).assertIsDisplayed().fetchSemanticsNode().positionInRoot.y

    @Test
    fun theRowsStayWhereTheyAreWhenOlderOnesArrive() {
        mount()
        feed(connected)
        scroll(-100_000f)
        assertEquals(listOf("new-0"), transport.requests)
        rule.onNodeWithText("Loading earlier", substring = true).assertIsDisplayed()
        val before = top("new 3")
        feed(olderPage)
        assertEquals(before, top("new 3"), 1f)
        rule.onNodeWithText("older 29").assertExists()
    }

    /** Also when the answer is there before the view has heard of the request, which goes out with the connection. */
    @Test
    fun theRowsStayWhereTheyAreWhenOlderOnesArriveAtOnce() {
        mount()
        scroll(-100_000f)
        assertEquals(emptyList<String>(), transport.requests)
        val before = top("new 3")
        feed(connected, olderPage)
        assertEquals(listOf("new-0"), transport.requests)
        assertEquals(before, top("new 3"), 1f)
    }

    @Test
    fun theRowsStayWhereTheyAreWhenTheReaderIsALittleBelowTheTop() {
        mount()
        feed(connected)
        scroll(-100_000f)
        scroll(150f)
        val before = top("new 5")
        feed(olderPage)
        assertEquals(before, top("new 5"), 1f)
    }

    @Test
    fun aReaderWhoHasGoneToTheEndStaysThere() {
        mount()
        feed(connected)
        scroll(-100_000f)
        rule.onNodeWithContentDescription("Jump to latest").performClick()
        rule.waitForIdle()
        val before = top("new 29")
        feed(olderPage)
        assertEquals(before, top("new 29"), 1f)
        rule.onNodeWithContentDescription("Jump to latest").assertDoesNotExist()
    }
}
