package com.abracode.chatview

// On device: ChatView's `enabled`. Everything that can be pressed or written into is found by what it offers to a screen
// reader, so a control added later is checked too.

import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.material3.MaterialTheme
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.input.key.Key
import androidx.compose.ui.semantics.SemanticsNode
import androidx.compose.ui.semantics.SemanticsProperties
import androidx.compose.ui.semantics.getOrNull
import androidx.compose.ui.test.ExperimentalTestApi
import androidx.compose.ui.test.SemanticsMatcher
import androidx.compose.ui.test.assertIsNotEnabled
import androidx.compose.ui.test.hasClickAction
import androidx.compose.ui.test.hasScrollToIndexAction
import androidx.compose.ui.test.hasSetTextAction
import androidx.compose.ui.test.hasTestTag
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.test.longClick
import androidx.compose.ui.test.onAllNodesWithTag
import androidx.compose.ui.test.onAllNodesWithText
import androidx.compose.ui.test.onNodeWithContentDescription
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performKeyInput
import androidx.compose.ui.test.performTextInput
import androidx.compose.ui.test.performTouchInput
import androidx.compose.ui.test.pressKey
import androidx.compose.ui.test.withKeyDown
import com.abracode.chatview.ui.ChatView
import kotlinx.coroutines.channels.Channel
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.put
import kotlinx.serialization.json.putJsonObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import java.util.UUID

class ChatEnabledInstrumentedTest {
    @get:Rule
    val rule = createComposeRule()

    private var isEnabled by mutableStateOf(false)

    private class Transport : ChatTransport {
        override val events = Channel<ChatEvent>(Channel.UNLIMITED)
        override val capabilities = ChatTransportCapabilities(
            reportsConnectionState = true, replies = true, editing = true, reactions = true, deletion = true,
        )

        override suspend fun start() {
            val choices = listOf(SessionConfigOption.Choice("a", "a", null), SessionConfigOption.Choice("b", "b", null))
            val option = SessionConfigOption(id = "mode", name = "Mode", category = "mode", currentValue = "a", options = choices)
            events.trySend(ChatEvent.SessionReady(sessionID = "s", configOptions = listOf(option)))
            events.trySend(ChatEvent.ConnectionStateChanged(ChatConnectionState.CONNECTED))
        }

        val sent = java.util.Collections.synchronizedList(mutableListOf<ChatCommand>())

        override suspend fun send(command: ChatCommand) {
            sent.add(command)
        }

        override suspend fun stop() {
            events.close()
        }
    }

    private fun show(properties: JsonObject, content: String, search: String? = null): Transport {
        val transport = Transport()
        val name = "enabled-" + UUID.randomUUID()
        ChatTransportRegistry.shared.register(name) { _, _ -> transport }
        val source = object : ChatContentSource {
            override fun observeChatContent(handler: (Any?) -> Unit): Cancellable {
                handler(content)
                return Cancellable { }
            }
            override fun observeChatConfig(handler: (Any?) -> Unit): Cancellable {
                handler(buildJsonObject { put("protocol", name) })
                return Cancellable { }
            }
            override fun observeChatSearch(handler: (Any?) -> Unit): Cancellable {
                handler(search)
                return Cancellable { }
            }
        }
        val configuration = ChatConfiguration.fromJson(properties, ConsoleChatLogger())
        rule.setContent {
            MaterialTheme {
                Box(Modifier.fillMaxSize()) {
                    ChatView(configuration = configuration, contentSource = source, enabled = isEnabled)
                }
            }
        }
        return transport
    }

    private fun controls(): List<SemanticsNode> =
        rule.onAllNodes(hasClickAction() or hasSetTextAction()).fetchSemanticsNodes()

    private fun awaitTag(tag: String) =
        rule.waitUntil(5_000) { rule.onAllNodesWithTag(tag).fetchSemanticsNodes().isNotEmpty() }

    /** None works while disabled, and with enabled the chat has at least [count] that do. */
    private fun checkControls(count: Int) {
        rule.waitForIdle()
        val working = controls().filter { it.config.getOrNull(SemanticsProperties.Disabled) == null }
        assertEquals("these still work", emptyList<String>(), working.map { it.config.toString() })
        rule.runOnIdle { isEnabled = true }
        rule.waitForIdle()
        val enabled = controls().count { it.config.getOrNull(SemanticsProperties.Disabled) == null }
        assertTrue("only $enabled controls", enabled >= count)
    }

    private val agentContent = """{"version":2,"items":[
        {"type":"message","message":{"id":"m1","role":"agent","text":"See [a link](https://example.test/).","isStreaming":false}},
        {"type":"thought","message":{"id":"t1","role":"agent","text":"Thinking","isStreaming":false}},
        {"type":"toolCall","toolCall":{"id":"call-1","kind":"edit","title":"Edit a.txt","status":"pending","rawInput":"{\"path\":\"a.txt\"}"}}
    ]}"""

    @Test
    fun nothingWorksInAnAgentChat() {
        val transport = show(JsonObject(emptyMap()), agentContent)
        awaitTag("chat.thought.header")
        transport.events.trySend(ChatEvent.Plan(listOf(PlanEntry(id = 0, content = "Step", status = PlanEntry.Status.PENDING))))
        val options = listOf(
            PermissionRequest.Option("allow", "Allow", PermissionRequest.Option.Kind.ALLOW_ONCE),
            PermissionRequest.Option("deny", "Deny", PermissionRequest.Option.Kind.REJECT_ONCE),
        )
        transport.events.trySend(ChatEvent.PermissionRequestEvent(PermissionRequest("p1", "call-1", "Allow it?", options)))
        awaitTag("chat.permissionCard")
        awaitTag("chat.plan")
        checkControls(count = 6)
    }

    @Test
    fun nothingWorksInAChatBetweenPeopleWithTheFindBar() {
        val properties = buildJsonObject {
            putJsonObject("appearance") { put("alignment", "dual") }
            putJsonObject("features") { for (key in listOf("reactions", "replies", "editing", "deletion")) put(key, true) }
        }
        val content = """{"version":2,"items":[
            {"type":"message","message":{"id":"m1","role":"remote","text":"Hello there","isStreaming":false,"reactions":[{"emoji":"+","count":2,"mine":false}]}},
            {"type":"message","message":{"id":"m2","role":"local","text":"Hello to you","isStreaming":false,"status":"failed","replyTo":{"itemID":"m1","excerpt":"quoted"}}}
        ]}"""
        show(properties, content, search = "Hello")
        awaitTag("chat.findBar")
        rule.waitUntil(5_000) { rule.onAllNodesWithText("quoted").fetchSemanticsNodes().isNotEmpty() }
        rule.onNodeWithText("Hello there", substring = true).performTouchInput { longClick() }
        rule.waitForIdle()
        rule.onNodeWithText("Reply").assertDoesNotExist()
        checkControls(count = 9)
        rule.onNodeWithText("Hello there", substring = true).performTouchInput { longClick() }
        rule.onNodeWithText("Reply").assertExists()
    }

    @Test
    fun whatIsOpenClosesWhenTheChatBecomesDisabled() {
        isEnabled = true
        val properties = buildJsonObject {
            putJsonObject("appearance") { put("alignment", "dual") }
            putJsonObject("features") { put("replies", true) }
        }
        val content = """{"version":2,"items":[
            {"type":"message","message":{"id":"m1","role":"remote","text":"Hello there","isStreaming":false}}
        ]}"""
        show(properties, content, search = "Hello")
        awaitTag("chat.findBar")
        rule.waitUntil(5_000) { rule.onAllNodesWithText("Hello there", substring = true).fetchSemanticsNodes().isNotEmpty() }
        // The menu of the find bar, which keeps its own state.
        rule.onNodeWithContentDescription("Find options").performClick()
        rule.onNodeWithText("Match case").assertExists()
        rule.runOnIdle { isEnabled = false }
        rule.onNodeWithText("Match case").assertDoesNotExist()
        rule.runOnIdle { isEnabled = true }
        rule.onNodeWithText("Match case").assertDoesNotExist()
        // The menu of a message, whose state the whole chat keeps.
        rule.onNodeWithText("Hello there", substring = true).performTouchInput { longClick() }
        rule.onNodeWithText("Reply").assertExists()
        rule.runOnIdle { isEnabled = false }
        rule.onNodeWithText("Reply").assertDoesNotExist()
        rule.runOnIdle { isEnabled = true }
        rule.onNodeWithText("Reply").assertDoesNotExist()
    }

    @Test
    @OptIn(ExperimentalTestApi::class)
    fun theKeysSendNothingFromAComposerThatBecameDisabled() {
        isEnabled = true
        val transport = show(JsonObject(emptyMap()), agentContent)
        awaitTag("chat.thought.header")
        rule.waitUntil(5_000) { rule.onAllNodes(hasTestTag("chat.composer.input") and SemanticsMatcher.keyNotDefined(SemanticsProperties.Disabled)).fetchSemanticsNodes().isNotEmpty() }
        val input = rule.onNodeWithTag("chat.composer.input")
        input.performClick()
        input.performTextInput("hi")
        val sentBefore = rule.runOnIdle { transport.sent.size }
        rule.runOnIdle { isEnabled = false }
        // Ctrl+Enter sends with either submit policy.
        input.performKeyInput { withKeyDown(Key.CtrlLeft) { pressKey(Key.Enter) } }
        rule.waitForIdle()
        assertEquals(emptyList<ChatCommand>(), transport.sent.drop(sentBefore))
        // The same keys send once the chat is enabled again.
        rule.runOnIdle { isEnabled = true }
        input.performClick()
        input.performKeyInput { withKeyDown(Key.CtrlLeft) { pressKey(Key.Enter) } }
        rule.waitUntil(5_000) { transport.sent.size > sentBefore }
    }

    @Test
    fun aDisabledChatStillScrolls() {
        show(JsonObject(emptyMap()), agentContent)
        awaitTag("chat.thought.header")
        rule.onNodeWithTag("chat.composer.input").assertIsNotEnabled()
        rule.onNode(hasScrollToIndexAction()).assertExists()
    }
}
