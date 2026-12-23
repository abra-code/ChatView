package com.abracode.chatview

// On device: the plan panel above the transcript - its count, its rows, what surfaces.plan does with it, and that a long
// plan in large text leaves room for the conversation and the composer.

import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.material3.MaterialTheme
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.semantics.SemanticsProperties
import androidx.compose.ui.test.SemanticsMatcher
import androidx.compose.ui.test.assert
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.getUnclippedBoundsInRoot
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.test.onNodeWithContentDescription
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.onRoot
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performScrollTo
import androidx.compose.ui.unit.Density
import androidx.compose.ui.unit.dp
import com.abracode.chatview.ui.ChatView
import kotlinx.coroutines.channels.Channel
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.put
import kotlinx.serialization.json.putJsonObject
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import java.util.UUID

class PlanPanelInstrumentedTest {

    @get:Rule
    val rule = createComposeRule()

    private class PlanTransport : ChatTransport {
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

    private fun mount(mode: String? = null, fontScale: Float = 1f): PlanTransport {
        val transport = PlanTransport()
        val name = "plan-panel-" + UUID.randomUUID()
        ChatTransportRegistry.shared.register(name) { _, _ -> transport }
        val props = buildJsonObject { if (mode != null) putJsonObject("surfaces") { put("plan", mode) } }
        val configuration = ChatConfiguration.fromJson(props, ConsoleChatLogger())
        rule.setContent {
            CompositionLocalProvider(LocalDensity provides Density(LocalDensity.current.density, fontScale)) {
                MaterialTheme {
                    Box(Modifier.fillMaxSize()) { ChatView(configuration = configuration, contentSource = FixedConfigSource(name)) }
                }
            }
        }
        return transport
    }

    private fun PlanTransport.plan(vararg statuses: PlanEntry.Status) {
        events.trySend(ChatEvent.Plan(statuses.mapIndexed { index, status -> PlanEntry(index, "Step $index", status = status) }))
        rule.waitForIdle()
    }

    private fun assertState(text: String, state: String) =
        rule.onNodeWithText(text).assert(SemanticsMatcher.expectValue(SemanticsProperties.StateDescription, state))

    private val done = PlanEntry.Status.COMPLETED
    private val running = PlanEntry.Status.IN_PROGRESS
    private val waiting = PlanEntry.Status.PENDING

    @Test
    fun thePanelFollowsThePlanAndFolds() {
        val transport = mount()
        rule.onNodeWithTag("chat.plan").assertDoesNotExist()

        transport.plan(done, running, waiting)
        rule.onNodeWithText("Plan (1/3)").assertIsDisplayed()
        assertState("Step 0", "Completed")
        assertState("Step 1", "In progress")
        assertState("Step 2", "Pending")

        assertState("Plan (1/3)", "Expanded")
        rule.onNodeWithTag("chat.plan.header").performClick()
        rule.onNodeWithTag("chat.plan.entries").assertDoesNotExist()
        assertState("Plan (1/3)", "Collapsed")

        transport.plan(done, done)
        rule.onNodeWithText("Plan (2/2)").assertIsDisplayed()
        rule.onNodeWithTag("chat.plan.entries").assertDoesNotExist()   // a new plan does not open what the user folded

        transport.plan()
        rule.onNodeWithTag("chat.plan").assertDoesNotExist()
    }

    @Test
    fun collapsedStartsFolded() {
        mount("collapsed").plan(waiting)
        rule.onNodeWithText("Plan (0/1)").assertIsDisplayed()
        rule.onNodeWithTag("chat.plan.entries").assertDoesNotExist()
        rule.onNodeWithTag("chat.plan.header").performClick()
        rule.onNodeWithText("Step 0").assertIsDisplayed()
    }

    @Test
    fun hiddenShowsNoPanelForARestoredPlanEither() {
        val transcript = ChatTranscript(version = 1, items = emptyList(), plan = listOf(PlanEntry(0, "Step 0", status = waiting)))
        val props = buildJsonObject {
            putJsonObject("surfaces") { put("plan", "hidden") }
            put("readOnly", true)
            put("content", chatJson.encodeToJsonElement(ChatTranscript.serializer(), transcript))
        }
        val configuration = ChatConfiguration.fromJson(props, ConsoleChatLogger())
        rule.setContent { MaterialTheme { ChatView(configuration = configuration) } }
        rule.waitForIdle()
        rule.onNodeWithTag("chat.plan").assertDoesNotExist()
    }

    /** The newest message lies wholly inside the transcript. */
    private fun assertLatestShown(text: String) {
        rule.waitForIdle()
        val list = rule.onNodeWithTag("chat.transcript").getUnclippedBoundsInRoot()
        val latest = rule.onNodeWithText(text).getUnclippedBoundsInRoot()
        assertTrue("$latest in $list", latest.bottom <= list.bottom)
    }

    @Test
    fun aPanelThatAppearsOrOpensKeepsTheLatestMessageInView() {
        val transport = mount()
        rule.runOnIdle {
            (1..30).forEach { transport.events.trySend(ChatEvent.MessageReceived(ChatMessage(id = "m$it", role = ChatRole.AGENT, text = "Message $it"))) }
        }
        assertLatestShown("Message 30")

        transport.plan(*Array(8) { waiting })
        assertLatestShown("Message 30")

        rule.onNodeWithTag("chat.plan.header").performClick()
        rule.onNodeWithTag("chat.plan.header").performClick()
        assertLatestShown("Message 30")
        rule.onNodeWithContentDescription("Jump to latest").assertDoesNotExist()
    }

    @Test
    fun aLongPlanInLargeTextScrollsAndLeavesRoomForTheChat() {
        mount(fontScale = 2f).plan(*Array(40) { waiting })
        val root = rule.onRoot().getUnclippedBoundsInRoot()
        val panel = rule.onNodeWithTag("chat.plan").getUnclippedBoundsInRoot()
        val height = root.bottom - root.top
        assertTrue("$panel in $root", panel.bottom - panel.top <= height * 0.4f + 1.dp)
        val composer = rule.onNodeWithTag("chat.composer.input").assertIsDisplayed().getUnclippedBoundsInRoot()
        assertTrue("$composer below $panel in $root", composer.top - panel.bottom > height * 0.25f)
        rule.onNodeWithText("Step 39").performScrollTo().assertIsDisplayed()
        rule.onNodeWithText("Plan (0/40)").assertIsDisplayed()   // the header does not scroll away
    }
}
