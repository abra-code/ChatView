package com.abracode.chatview

// On device: the permission card is not answered by accident, and says what is not to be seen. The clock of the test moves
// only when it is told to, so the wait of the options is exact.

import android.os.SystemClock
import android.view.InputDevice
import android.view.MotionEvent
import android.view.View
import androidx.activity.ComponentActivity
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.material3.MaterialTheme
import androidx.compose.ui.ExperimentalComposeUiApi
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.FocusDirection
import androidx.compose.ui.focus.FocusManager
import androidx.compose.ui.input.InputMode
import androidx.compose.ui.input.InputModeManager
import androidx.compose.ui.platform.LocalFocusManager
import androidx.compose.ui.platform.LocalInputModeManager
import androidx.compose.ui.platform.LocalView
import androidx.compose.ui.semantics.SemanticsActions
import androidx.compose.ui.semantics.SemanticsProperties
import androidx.compose.ui.semantics.getOrNull
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.assertIsFocused
import androidx.compose.ui.test.hasSetTextAction
import androidx.compose.ui.test.junit4.createAndroidComposeRule
import androidx.compose.ui.test.onAllNodesWithTag
import androidx.compose.ui.test.onAllNodesWithText
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.requestFocus
import androidx.lifecycle.Lifecycle
import com.abracode.chatview.ui.ChatView
import kotlinx.coroutines.channels.Channel
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.put
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import java.util.UUID

@OptIn(ExperimentalComposeUiApi::class)
class ChatPermissionCardInstrumentedTest {
    @get:Rule
    val rule = createAndroidComposeRule<ComponentActivity>()

    private lateinit var view: View
    private lateinit var focus: FocusManager
    private lateinit var input: InputModeManager

    private class Transport : ChatTransport {
        override val events = Channel<ChatEvent>(Channel.UNLIMITED)
        override val capabilities = ChatTransportCapabilities(reportsConnectionState = true)
        val answers = mutableListOf<ChatCommand.PermissionResponse>()

        override suspend fun start() {
            events.trySend(ChatEvent.SessionReady(sessionID = "s", configOptions = emptyList()))
            events.trySend(ChatEvent.ConnectionStateChanged(ChatConnectionState.CONNECTED))
        }

        override suspend fun send(command: ChatCommand) {
            if (command is ChatCommand.PermissionResponse) synchronized(answers) { answers.add(command) }
        }

        override suspend fun stop() {
            events.close()
        }

        fun answered(): List<String?> = synchronized(answers) { answers.map { "${it.requestID}:${it.optionID}" } }
    }

    private fun mount(): Transport {
        val transport = Transport()
        val name = "permission-" + UUID.randomUUID()
        ChatTransportRegistry.shared.register(name) { _, _ -> transport }
        val source = object : ChatContentSource {
            override fun observeChatContent(handler: (Any?) -> Unit) = Cancellable { }
            override fun observeChatConfig(handler: (Any?) -> Unit): Cancellable {
                handler(buildJsonObject { put("protocol", name) })
                return Cancellable { }
            }
        }
        val configuration = ChatConfiguration.fromJson(JsonObject(emptyMap()), ConsoleChatLogger())
        rule.setContent {
            view = LocalView.current
            focus = LocalFocusManager.current
            input = LocalInputModeManager.current
            MaterialTheme { Box(Modifier.fillMaxSize()) { ChatView(configuration, contentSource = source) } }
        }
        rule.waitForIdle()
        return transport
    }

    private val allow = "chat.permissionCard.option.allow"

    private fun request(id: String = "p1", title: String = "Allow it?", count: Int = 0) = ChatEvent.PermissionRequestEvent(
        PermissionRequest(
            id, "call", title,
            listOf(
                PermissionRequest.Option("allow", "Yes", PermissionRequest.Option.Kind.ALLOW_ONCE),
                PermissionRequest.Option("deny", "No", PermissionRequest.Option.Kind.REJECT_ONCE),
            ) + (0 until count).map { PermissionRequest.Option("o$it", "Option number $it", PermissionRequest.Option.Kind.REJECT_ALWAYS) },
        ),
    )

    private fun call(input: String? = "ls", content: String = "", title: String = "Run") = ChatEvent.ToolCall(
        ToolCallModel("call", title, ToolCallModel.Kind.EXECUTE, ToolCallModel.Status.PENDING, content, rawInput = input),
    )

    private fun isThere(tag: String) = rule.onAllNodesWithTag(tag).fetchSemanticsNodes().isNotEmpty()

    /** Sends [events] and returns when [isShown], in small steps, with the clock of the test stopped after it. */
    private fun send(transport: Transport, vararg events: ChatEvent, isShown: () -> Boolean) {
        rule.mainClock.autoAdvance = false
        events.forEach { transport.events.trySend(it) }
        val end = SystemClock.uptimeMillis() + 5_000
        while (!isShown()) {
            assertTrue("not shown", SystemClock.uptimeMillis() < end)
            Thread.sleep(2)
            rule.mainClock.advanceTimeByFrame()
        }
    }

    private fun press(tag: String = allow) {
        rule.onNodeWithTag(tag).performClick()
        rule.mainClock.advanceTimeByFrame()
        Thread.sleep(50)   // the answer goes out on a thread of its own
    }

    private fun settle() = rule.mainClock.advanceTimeBy(700)

    private fun notice(): String =
        rule.onAllNodesWithTag("chat.permissionCard.notice", useUnmergedTree = true).fetchSemanticsNodes().firstOrNull()
            ?.config?.getOrNull(SemanticsProperties.Text)?.joinToString("") ?: ""

    @Test
    fun anOptionDoesNothingAtFirst() {
        val transport = mount()
        send(transport, call(), request()) { isThere(allow) }
        press()
        rule.mainClock.advanceTimeBy(400)
        press()
        assertEquals(emptyList<String>(), transport.answered())
        settle()
        press()
        assertEquals(listOf("p1:allow"), transport.answered())
    }

    @Test
    fun theSecondTapOfADoubleTapDoesNotAnswerTheNextRequest() {
        val transport = mount()
        send(transport, call(), request("p1"), request("p2", "And this?")) { isThere(allow) }
        settle()
        press()
        press()
        rule.onNodeWithText("And this?").assertIsDisplayed()
        assertEquals(listOf("p1:allow"), transport.answered())
        settle()
        press()
        assertEquals(listOf("p1:allow", "p2:allow"), transport.answered())
    }

    @Test
    fun aChangeOfWhatIsAskedStartsTheWaitAgainAndOutputDoesNot() {
        val transport = mount()
        send(transport, call(), request()) { isThere(allow) }
        settle()
        send(transport, ChatEvent.ToolCallUpdateEvent(ToolCallUpdate("call", rawInput = "rm -rf /"))) {
            rule.onAllNodesWithText("rm -rf /").fetchSemanticsNodes().isNotEmpty()
        }
        press()
        assertEquals(emptyList<String>(), transport.answered())
        settle()
        send(transport, ChatEvent.ToolCallUpdateEvent(ToolCallUpdate("call", rawOutput = "output"))) {
            rule.onAllNodesWithText("output").fetchSemanticsNodes().isNotEmpty()
        }
        press()
        assertEquals(listOf("p1:allow"), transport.answered())
    }

    @Test
    fun comingBackToTheAppStartsTheWaitAgain() {
        val transport = mount()
        send(transport, call(), request()) { isThere(allow) }
        settle()
        rule.activityRule.scenario.moveToState(Lifecycle.State.STARTED)
        rule.activityRule.scenario.moveToState(Lifecycle.State.RESUMED)
        press()
        assertEquals(emptyList<String>(), transport.answered())
        settle()
        press()
        assertEquals(listOf("p1:allow"), transport.answered())
    }

    /** A tap on the allow option as the system sends it, with [flags], and [betweenDownAndUp] in the same frame. */
    private fun tap(flags: Int, betweenDownAndUp: () -> Unit = {}) {
        val at = rule.onNodeWithTag(allow).fetchSemanticsNode().boundsInRoot.center
        rule.runOnUiThread {
            val start = SystemClock.uptimeMillis()
            for ((action, time) in listOf(MotionEvent.ACTION_DOWN to start, MotionEvent.ACTION_UP to start + 40)) {
                val pointer = arrayOf(MotionEvent.PointerProperties().apply { toolType = MotionEvent.TOOL_TYPE_FINGER })
                val place = arrayOf(
                    MotionEvent.PointerCoords().apply { x = at.x; y = at.y; pressure = 1f; size = 1f },
                )
                val event = MotionEvent.obtain(
                    start, time, action, 1, pointer, place, 0, 0, 1f, 1f, 0, 0, InputDevice.SOURCE_TOUCHSCREEN, flags,
                )
                if (action == MotionEvent.ACTION_UP) betweenDownAndUp()
                view.dispatchTouchEvent(event)
                event.recycle()
            }
        }
        rule.mainClock.advanceTimeBy(100)
        Thread.sleep(50)
    }

    @Test
    fun theTapThatBringsTheFocusBackDoesNotAnswer() {
        val transport = mount()
        send(transport, call(), request()) { isThere(allow) }
        settle()
        // The other half of a split screen has had the focus for a while. The tap on the option goes down there, gives the
        // focus back, and is up before the next frame.
        rule.runOnUiThread { view.dispatchWindowFocusChanged(false) }
        settle()
        tap(0) { view.dispatchWindowFocusChanged(true) }
        assertEquals(emptyList<String>(), transport.answered())
        settle()
        tap(0)
        assertEquals(listOf("p1:allow"), transport.answered())
    }

    @Test
    fun anOptionDoesNothingUnderAnotherWindow() {
        val transport = mount()
        send(transport, call(), request()) { isThere(allow) }
        settle()
        tap(MotionEvent.FLAG_WINDOW_IS_OBSCURED)
        assertEquals(emptyList<String>(), transport.answered())
        assertEquals("Another app is drawn over the options, which do nothing until it is gone.", notice())
        tap(0)
        assertEquals(listOf("p1:allow"), transport.answered())
    }

    @Test
    fun theFocusOfAKeyboardDoesNotComeToAnOptionByItself() {
        val transport = mount()
        rule.runOnUiThread { input.requestInputMode(InputMode.Keyboard) }
        // Where the user writes, and which goes inert with the card.
        rule.onNode(hasSetTextAction()).requestFocus().assertIsFocused()
        send(transport, call(), request("p1"), request("p2", "And this?")) { isThere(allow) }
        fun move(direction: FocusDirection) {
            rule.runOnUiThread { focus.moveFocus(direction) }
            rule.mainClock.advanceTimeByFrame()
        }
        fun isOnAnOption() = listOf(allow, "chat.permissionCard.option.deny").any {
            rule.onNodeWithTag(it).fetchSemanticsNode().config.getOrNull(SemanticsProperties.Focused) == true
        }
        assertEquals(false, isOnAnOption())
        repeat(12) {
            move(FocusDirection.Next)
            assertEquals(false, isOnAnOption())
        }
        settle()
        assertEquals(false, isOnAnOption())
        var steps = 0
        while (!isOnAnOption()) {
            assertTrue("a keyboard must reach the options", steps++ < 30)
            move(FocusDirection.Next)
        }
        press()
        rule.onNodeWithText("And this?").assertIsDisplayed()
        assertEquals(false, isOnAnOption())
        settle()
        assertEquals(false, isOnAnOption())
    }

    @Test
    fun aScreenReaderIsToldOfTheCardAndOfWhatAnOptionDoes() {
        val transport = mount()
        send(transport, call(), request(title = "Run \u202Eit?")) { isThere(allow) }
        val card = rule.onNodeWithTag("chat.permissionCard").fetchSemanticsNode()
        assertEquals("Permission: Run <U+202E>it?", card.config[SemanticsProperties.PaneTitle])
        val click = rule.onNodeWithTag(allow).fetchSemanticsNode().config[SemanticsActions.OnClick]
        assertEquals("allow it this time", click.label)
        settle()
        rule.runOnUiThread { click.action?.invoke() }
        Thread.sleep(50)
        assertEquals(listOf("p1:allow"), transport.answered())
    }

    @Test
    fun theCallUnfoldsAndTheCardSaysWhatIsNotInView() {
        val transport = mount()
        send(transport, call(input = "ls", title = "a very long title ".repeat(20) + "end"), request()) { isThere("chat.toolCall.detail") }
        settle()
        assertEquals("", notice())
        rule.onNodeWithText("ls").assertIsDisplayed()

        send(transport, ChatEvent.ToolCallUpdateEvent(ToolCallUpdate("call", rawInput = (0 until 80).joinToString("\n") { "echo $it" }))) {
            notice().isNotEmpty()
        }
        settle()
        assertEquals("Not all of what this would allow is in view.", notice())
        press("chat.permissionCard.show")
        settle()
        rule.onNodeWithTag("chat.toolCall.header").assertIsDisplayed()

        // Folded by the user, and shown again.
        press("chat.toolCall.header")
        settle()
        assertTrue(!isThere("chat.toolCall.detail"))
        assertEquals("Not all of what this would allow is in view.", notice())
        press("chat.permissionCard.show")
        settle()
        assertTrue(isThere("chat.toolCall.detail"))
    }

    @Test
    fun theCardSaysWhatIsLeftOutOrMissing() {
        val transport = mount()
        send(transport, call(content = "[the docs](https://b.example)"), request()) { isThere("chat.toolCall.detail") }
        settle()
        assertEquals("What this would allow is not shown in full.", notice())
        send(transport, ChatEvent.PermissionResolved("p1"), request("p2", "line\n".repeat(80), count = 30)) {
            notice().startsWith("The question")
        }
        settle()
        assertTrue(notice(), notice().startsWith("The question is longer than what is in view. Not all of the options are in view."))
    }

    @Test
    fun aRequestWithoutOptionsOrDetailsCanBeDismissed() {
        val transport = mount()
        send(transport, ChatEvent.PermissionRequestEvent(PermissionRequest("p1", null, "Hm?", emptyList()))) { isThere("chat.permissionCard") }
        settle()
        assertEquals("This chat has no details of what this would allow.", notice())
        press("chat.permissionCard.option.dismiss")
        assertEquals(listOf("p1:null"), transport.answered())
    }
}
