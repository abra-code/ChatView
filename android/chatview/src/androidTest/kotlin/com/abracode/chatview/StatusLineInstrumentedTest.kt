package com.abracode.chatview

// On device: the line under the composer - when it is there, its option menus, the context state, and that it breaks into
// lines where there is no room.

import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.width
import androidx.compose.material3.MaterialTheme
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.semantics.SemanticsProperties
import androidx.compose.ui.test.SemanticsMatcher
import androidx.compose.ui.test.assert
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.assertIsNotSelected
import androidx.compose.ui.test.assertIsSelected
import androidx.compose.ui.test.getUnclippedBoundsInRoot
import androidx.compose.ui.test.hasClickAction
import androidx.compose.ui.test.hasText
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import androidx.compose.ui.unit.Density
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import com.abracode.chatview.ui.ChatView
import kotlinx.coroutines.channels.Channel
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.put
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import java.util.UUID
import java.util.concurrent.CopyOnWriteArrayList

class StatusLineInstrumentedTest {

    @get:Rule
    val rule = createComposeRule()

    private class QuietTransport : ChatTransport {
        override val events = Channel<ChatEvent>(Channel.UNLIMITED)
        val sent = CopyOnWriteArrayList<ChatCommand>()
        override suspend fun start() {}
        override suspend fun send(command: ChatCommand) {
            sent.add(command)
        }

        override suspend fun stop() {
            events.close()
        }
    }

    private class FixedConfigSource(private val config: JsonObject, private val content: JsonObject?) : ChatContentSource {
        override fun observeChatContent(handler: (Any?) -> Unit): Cancellable {
            if (content != null) handler(content)
            return Cancellable { }
        }

        override fun observeChatConfig(handler: (Any?) -> Unit): Cancellable {
            handler(config)
            return Cancellable { }
        }
    }

    private val history = ChatTranscript(
        version = 1,
        items = listOf(ChatItem.Message(ChatMessage(id = "m", role = ChatRole.LOCAL, text = "hi"))),
        usage = UsageInfo(used = 1200),
    )

    private fun json(transcript: ChatTranscript) = chatJson.encodeToJsonElement(ChatTranscript.serializer(), transcript).jsonObject

    private fun mount(
        width: Dp = 700.dp, fontScale: Float = 1f, document: ChatTranscript? = null, injected: JsonObject? = null, readOnly: Boolean = false,
    ): QuietTransport {
        val transport = QuietTransport()
        val name = "status-line-" + UUID.randomUUID()
        ChatTransportRegistry.shared.register(name) { _, _ -> transport }
        val props = buildJsonObject {
            put("readOnly", readOnly)
            if (document != null) put("content", json(document))
        }
        val source = FixedConfigSource(buildJsonObject { put("protocol", name) }, injected)
        rule.setContent {
            // The density makes room for the widths, whatever the screen is.
            CompositionLocalProvider(LocalDensity provides Density(1f, fontScale)) {
                MaterialTheme {
                    Box(Modifier.width(width).fillMaxHeight()) {
                        ChatView(ChatConfiguration.fromJson(props, ConsoleChatLogger()), contentSource = source.takeIf { !readOnly })
                    }
                }
            }
        }
        return transport
    }

    private fun QuietTransport.emit(event: ChatEvent) {
        events.trySend(event)
        rule.waitForIdle()
    }

    private fun options(mode: String) = listOf(
        SessionConfigOption("model", "Model", "model", "m1", listOf(SessionConfigOption.Choice("m1", "Model One", null))),
        SessionConfigOption(
            "mode", "Mode", "mode", mode,
            listOf(SessionConfigOption.Choice("build", "Build", null), SessionConfigOption.Choice("plan", "Plan only", null)),
        ),
    )

    @Test
    fun aChoiceIsSentAndShownWhenItIsConfirmed() {
        val transport = mount()
        rule.onNodeWithTag("chat.statusLine").assertDoesNotExist()

        transport.emit(ChatEvent.SessionReady("s", options("build")))
        rule.onNodeWithText("Model: Model One").assertIsDisplayed().assert(hasClickAction().not())
        rule.onNodeWithText("Context loaded").assertIsDisplayed()
        rule.onNodeWithText("Mode: Build").performClick()
        rule.onNode(hasText("Build") and hasClickAction()).assertIsSelected()
        rule.onNodeWithText("Plan only").assertIsNotSelected().performClick()
        rule.waitUntil(5_000) { transport.sent.isNotEmpty() }
        assertEquals(listOf(ChatCommand.SetConfigOption("mode", "plan")), transport.sent.toList())
        rule.onNodeWithText("Plan only").assertDoesNotExist()   // the menu is closed
        rule.onNodeWithText("Mode: Build").assertIsDisplayed()

        transport.emit(ChatEvent.ConfigOptionsChanged(options("plan")))
        rule.onNodeWithText("Mode: Plan only").assertIsDisplayed()
    }

    @Test
    fun aContextThatWaitsIsShownWithoutAnythingElse() {
        mount(injected = JsonObject(json(history.copy(usage = null)) + ("prime" to JsonPrimitive("defer"))))
        rule.waitForIdle()
        rule.onNodeWithText("Context on next message").assertIsDisplayed().assert(
            SemanticsMatcher.expectValue(
                SemanticsProperties.StateDescription,
                "The conversation shown will load into the model with your next message.",
            ),
        )
    }

    @Test
    fun readOnlyShowsARestoredUsageOnly() {
        mount(document = history, readOnly = true)
        rule.waitForIdle()
        rule.onNodeWithText("1.2k tokens").assertIsDisplayed()
        rule.onNodeWithText("Context loaded").assertDoesNotExist()
    }

    private fun bounds(text: String) = rule.onNodeWithText(text).assertIsDisplayed().getUnclippedBoundsInRoot()

    @Test
    fun withRoomItIsOneLineWithTheContextAtTheEnd() {
        val transport = mount(fontScale = 0.6f)   // so that there is room on a small screen too
        transport.emit(ChatEvent.SessionReady("s", options("build")))
        transport.emit(ChatEvent.Usage(UsageInfo(used = 2350, size = 200_000)))
        val line = rule.onNodeWithTag("chat.statusLine").getUnclippedBoundsInRoot()
        val context = bounds("Context loaded")
        assertTrue("$context in $line", line.right - context.right < 16.dp)
        assertTrue(bounds("Model: Model One").left < 16.dp)
        assertTrue(bounds("2.4k / 200.0k tokens").top < bounds("Model: Model One").bottom)
    }

    @Test
    fun inLargeTextOnANarrowScreenEverythingIsStillShown() {
        val transport = mount(width = 320.dp, fontScale = 2f)
        transport.emit(ChatEvent.SessionReady("s", options("build")))
        transport.emit(ChatEvent.Usage(UsageInfo(used = 2350, size = 200_000)))
        for (text in listOf("Model: Model One", "Mode: Build", "2.4k / 200.0k tokens", "Context loaded")) {
            val part = bounds(text)
            assertTrue("$text: $part", part.left >= 0.dp && part.right <= 320.dp)
        }
        assertTrue(bounds("Context loaded").top > bounds("Model: Model One").bottom)
    }
}
