package com.abracode.chatview

// On device: a transcript whose end is in view follows what is added there - whole messages one at a time, a message that
// grows, and a picture that gets its height later - and one that is scrolled back stays where it is.

import android.graphics.Bitmap
import android.view.KeyEvent
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.material3.MaterialTheme
import androidx.compose.ui.Modifier
import androidx.compose.ui.semantics.SemanticsActions
import androidx.compose.ui.semantics.SemanticsProperties
import androidx.compose.ui.test.ExperimentalTestApi
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.assertIsNotDisplayed
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.test.onNodeWithContentDescription
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performMouseInput
import androidx.compose.ui.test.performSemanticsAction
import androidx.compose.ui.test.performTouchInput
import androidx.compose.ui.test.swipeDown
import androidx.test.platform.app.InstrumentationRegistry
import com.abracode.chatview.ui.ChatView
import kotlinx.coroutines.channels.Channel
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.put
import kotlinx.serialization.json.putJsonObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotEquals
import org.junit.Rule
import org.junit.Test
import java.io.File
import java.util.UUID

class FollowLatestInstrumentedTest {

    @get:Rule
    val rule = createComposeRule()

    private class FedTransport : ChatTransport {
        override val events = Channel<ChatEvent>(Channel.UNLIMITED)
        override suspend fun start() {}
        override suspend fun send(command: ChatCommand) {}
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

    private val transport = FedTransport()

    private fun mount(alignment: String) {
        val name = "follow-" + UUID.randomUUID()
        ChatTransportRegistry.shared.register(name) { _, _ -> transport }
        val configuration = ChatConfiguration.fromJson(buildJsonObject { putJsonObject("appearance") { put("alignment", alignment) } }, ConsoleChatLogger())
        val source = FixedConfigSource(name)
        rule.setContent {
            MaterialTheme { Box(Modifier.fillMaxSize()) { ChatView(configuration = configuration, contentSource = source) } }
        }
        rule.waitForIdle()
    }

    private fun feed(event: ChatEvent) {
        transport.events.trySend(event)
        rule.waitForIdle()
    }

    private fun feedMessage(number: Int) =
        feed(ChatEvent.MessageReceived(ChatMessage(id = "m$number", role = ChatRole.REMOTE, text = "Message $number")))

    /** The two values are equal only when the list cannot scroll down any further. */
    private fun assertAtTheEnd(what: String) {
        rule.waitForIdle()
        val range = rule.onNodeWithTag("chat.transcript").fetchSemanticsNode().config[SemanticsProperties.VerticalScrollAxisRange]
        assertEquals(what, range.maxValue(), range.value())
        rule.onNodeWithContentDescription("Jump to latest").assertDoesNotExist()
    }

    private fun scrollBack() {
        rule.onNodeWithTag("chat.transcript").performTouchInput { swipeDown() }
        rule.waitForIdle()
        rule.onNodeWithContentDescription("Jump to latest").assertIsDisplayed()
    }

    private fun follows(alignment: String) {
        mount(alignment)
        for (number in 1..40) {
            feedMessage(number)
            rule.onNodeWithText("Message $number").assertIsDisplayed()
        }
        assertAtTheEnd("whole messages")
    }

    @Test
    fun messagesAddedOneAtATimeAreFollowedInSingleAlignment() = follows("single")

    @Test
    fun messagesAddedOneAtATimeAreFollowedInDualAlignment() = follows("dual")

    @Test
    fun aMessageThatGrowsIsFollowed() {
        mount("single")
        (1..20).forEach(::feedMessage)
        feed(ChatEvent.MessageStart("s", ChatRole.AGENT))
        for (paragraph in 1..30) {
            feed(ChatEvent.MessageDelta("s", "Paragraph $paragraph\n\n"))
            Thread.sleep(70)   // the text reaches the row 50 ms later
            assertAtTheEnd("paragraph $paragraph")
        }
        feed(ChatEvent.MessageEnd("s", "end_turn"))
        assertAtTheEnd("the end of the message")
    }

    @Test
    fun aPictureThatGetsItsHeightLaterIsFollowed() {
        val folder = InstrumentationRegistry.getInstrumentation().targetContext.cacheDir
        val file = File(folder, "follow-${UUID.randomUUID()}.png")
        file.outputStream().use { Bitmap.createBitmap(300, 600, Bitmap.Config.ARGB_8888).compress(Bitmap.CompressFormat.PNG, 100, it) }
        try {
            mount("single")
            (1..20).forEach(::feedMessage)
            for (number in 1..3) {
                feed(ChatEvent.ImageAdded(ChatImageItem(id = "p$number", role = ChatRole.REMOTE, image = ChatImage("file://${file.path}", "Picture $number"))))
                Thread.sleep(500)
                assertAtTheEnd("picture $number")
            }
        } finally {
            file.delete()
        }
    }

    @Test
    fun aTapOnJumpToLatestFollowsAgain() {
        mount("single")
        (1..60).forEach(::feedMessage)
        scrollBack()
        rule.mainClock.autoAdvance = false
        rule.onNodeWithContentDescription("Jump to latest").performClick()
        rule.mainClock.advanceTimeByFrame()
        (61..63).forEach { transport.events.trySend(ChatEvent.MessageReceived(ChatMessage(id = "m$it", role = ChatRole.REMOTE, text = "Message $it"))) }
        rule.mainClock.autoAdvance = true
        assertAtTheEnd("after the jump")
        feedMessage(64)
        assertAtTheEnd("a message after the jump")
    }

    @Test
    fun aScrollThatStopsJustAboveTheEndIsLeftThere() {
        mount("single")
        (1..60).forEach(::feedMessage)
        rule.onNodeWithTag("chat.transcript").performSemanticsAction(SemanticsActions.ScrollBy) { it(0f, -20f) }
        rule.waitForIdle()
        val range = rule.onNodeWithTag("chat.transcript").fetchSemanticsNode().config[SemanticsProperties.VerticalScrollAxisRange]
        assertNotEquals(range.maxValue(), range.value())
        feedMessage(61)
        assertAtTheEnd("the next message")
    }

    // --- Every way to scroll counts, not only a finger. ---

    /** [scroll] moves by about that many pixels, up when it is negative. */
    private fun releasesAndFollowsAgain(feedItem: (Int) -> Unit = ::feedMessage, scroll: (Float) -> Unit) {
        scroll(-900f)
        rule.waitForIdle()
        rule.onNodeWithContentDescription("Jump to latest").assertIsDisplayed()
        feedItem(61)
        rule.onNodeWithContentDescription("Jump to latest").assertIsDisplayed()
        rule.onNodeWithText("Message 61").assertIsNotDisplayed()

        repeat(4) { scroll(900f) }
        rule.waitForIdle()
        rule.onNodeWithContentDescription("Jump to latest").assertDoesNotExist()
        feedItem(62)
        assertAtTheEnd("the next message")
    }

    @Test
    fun aScrollWithTalkBackIsAReadersScroll() {
        mount("single")
        (1..60).forEach(::feedMessage)
        // What a screen reader calls to scroll.
        releasesAndFollowsAgain { by -> rule.onNodeWithTag("chat.transcript").performSemanticsAction(SemanticsActions.ScrollBy) { it(0f, by) } }
    }

    @Test
    fun aJumpToARowIsAReadersScroll() {
        mount("single")
        (1..60).forEach(::feedMessage)
        // At once, with no animation. Screen readers and test tools can ask for it.
        releasesAndFollowsAgain { by ->
            rule.onNodeWithTag("chat.transcript").performSemanticsAction(SemanticsActions.ScrollToIndex) { it(if (by < 0) 5 else 60) }
        }
    }

    @OptIn(ExperimentalTestApi::class)
    @Test
    fun aScrollWithAMouseWheelIsAReadersScroll() {
        mount("single")
        (1..60).forEach(::feedMessage)
        releasesAndFollowsAgain { by ->
            rule.onNodeWithTag("chat.transcript").performMouseInput {
                moveTo(center)
                repeat(8) { scroll(by / 900f) }
            }
            rule.waitForIdle()
        }
    }

    /** The keys move the focus, and a tool call takes it. */
    private fun feedCall(number: Int) = feed(
        ChatEvent.ToolCall(
            ToolCallModel(
                id = "t$number", title = "Message $number", kind = ToolCallModel.Kind.READ,
                status = ToolCallModel.Status.COMPLETED, contentText = "done",
            ),
        ),
    )

    private fun scrollWithKeys(by: Float) = repeat(20) {
        InstrumentationRegistry.getInstrumentation()
            .sendKeyDownUpSync(if (by < 0) KeyEvent.KEYCODE_DPAD_UP else KeyEvent.KEYCODE_DPAD_DOWN)
        rule.waitForIdle()
    }

    @Test
    fun aScrollWithTheKeyboardIsAReadersScroll() {
        mount("single")
        (1..60).forEach(::feedCall)
        releasesAndFollowsAgain(::feedCall, ::scrollWithKeys)
    }

    /** The keyboard gets to the last call, and no further: these rows take no focus. */
    @Test
    fun theKeyboardReachesTheEndAlsoWithARowBelowTheLastCall() {
        mount("dual")
        (1..60).forEach(::feedCall)
        val typing = ChatEvent.TypingChanged(isTyping = true, senderID = "ann", senderName = "Ann")
        releasesAndFollowsAgain(
            feedItem = { number ->
                feedCall(number)
                feed(typing)
            },
        ) { by ->
            feed(typing)   // it is forgotten after some seconds
            scrollWithKeys(by)
        }
        rule.onNodeWithText("Ann is typing", substring = true).assertIsDisplayed()
    }

    @Test
    fun aReaderWhoScrolledBackStaysWhereTheyAre() {
        mount("single")
        (1..60).forEach(::feedMessage)
        scrollBack()
        val first = (1..60).first { runCatching { rule.onNodeWithText("Message $it").assertIsDisplayed() }.isSuccess }
        val top = rule.onNodeWithText("Message $first").fetchSemanticsNode().positionInRoot
        (61..65).forEach(::feedMessage)
        feed(ChatEvent.MessageStart("s", ChatRole.AGENT))
        feed(ChatEvent.MessageDelta("s", "Paragraph\n\n".repeat(20)))
        Thread.sleep(100)
        rule.waitForIdle()
        assertEquals(top, rule.onNodeWithText("Message $first").fetchSemanticsNode().positionInRoot)
        rule.onNodeWithContentDescription("Jump to latest").assertIsDisplayed()
    }
}
