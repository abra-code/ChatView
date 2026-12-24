package com.abracode.chatview

// On device: when pictures load - one that is a message of its own and one in Markdown - from a local file.

import android.graphics.Bitmap
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.material3.MaterialTheme
import androidx.compose.ui.Modifier
import androidx.compose.ui.test.hasClickAction
import androidx.compose.ui.test.hasText
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.test.longClick
import androidx.compose.ui.test.onAllNodesWithContentDescription
import androidx.compose.ui.test.onNodeWithContentDescription
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performTouchInput
import androidx.test.platform.app.InstrumentationRegistry
import com.abracode.asyncimagecache.ImageRequest
import com.abracode.asyncimagecache.ImageStore
import com.abracode.chatview.ui.ChatView
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.runBlocking
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.put
import kotlinx.serialization.json.putJsonObject
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import java.io.File
import java.util.UUID

class ChatPicturesInstrumentedTest {
    @get:Rule
    val rule = createComposeRule()

    // New files for each test: a picture that is in the cache shows in every mode.
    private val folder = File(InstrumentationRegistry.getInstrumentation().targetContext.cacheDir, UUID.randomUUID().toString())

    private fun picture(name: String): String {
        folder.mkdirs()
        val file = File(folder, "$name.png")
        file.outputStream().use { Bitmap.createBitmap(8, 8, Bitmap.Config.ARGB_8888).compress(Bitmap.CompressFormat.PNG, 100, it) }
        return "file://${file.path}"
    }

    @After
    fun removeFiles() {
        folder.deleteRecursively()
    }

    private fun mount(remoteImages: String?, alignment: String = "single", allowsLocalImage: ((String) -> Boolean)? = null) {
        val items = listOf(
            ChatItem.Image(ChatImageItem(id = "p", role = ChatRole.REMOTE, image = ChatImage(picture("own"), "Own"))),
            ChatItem.Message(ChatMessage(id = "m", role = ChatRole.REMOTE, text = "![Inner](${picture("inner")})")),
        )
        val properties = buildJsonObject {
            putJsonObject("appearance") { put("alignment", alignment) }
            if (remoteImages != null) put("remoteImages", remoteImages)
            put("readOnly", true)
            put("content", chatJson.encodeToJsonElement(ChatTranscript.serializer(), ChatTranscript(version = 2, items = items)))
        }
        val configuration = ChatConfiguration.fromJson(properties, ConsoleChatLogger())
        rule.setContent {
            MaterialTheme { Box(Modifier.fillMaxSize()) { ChatView(configuration = configuration, allowsLocalImage = allowsLocalImage) } }
        }
        rule.waitForIdle()
    }

    @Test
    fun withoutASettingBothShow() {
        mount(remoteImages = null)
        rule.onNodeWithContentDescription("Own").assertExists()
        rule.onNodeWithContentDescription("Inner").assertExists()
    }

    @Test
    fun onClickEachWaitsForItsTap() {
        mount(remoteImages = "on-click", alignment = "dual")
        rule.onNodeWithContentDescription("Own").assertDoesNotExist()
        rule.onNodeWithText("Inner\nTap to load the local file").assertExists()
        rule.onNodeWithText("Own\nTap to load the local file").performClick()
        rule.onNodeWithContentDescription("Own").assertExists()
        rule.onNodeWithText("Inner\nTap to load the local file").assertExists()
    }

    @Test
    fun aHostRefusesOneFile() {
        mount(remoteImages = null, allowsLocalImage = { !it.endsWith("own.png") })
        rule.onNodeWithText("Own\nNot loaded: a local file").assertExists()
        assertEquals(0, rule.onAllNodes(hasText("Not loaded", substring = true) and hasClickAction()).fetchSemanticsNodes().size)
        assertEquals(1, rule.onAllNodesWithContentDescription("Inner").fetchSemanticsNodes().size)
    }

    @Test
    fun aRefusedFileDoesNotShowFromTheCache() {
        val urls = listOf(picture("own"), picture("inner"))
        val store = ImageStore.shared(InstrumentationRegistry.getInstrumentation().targetContext)
        runBlocking { urls.forEach { store.loadAsync(ImageRequest(it)) } }
        assertTrue(urls.all { store.cachedOriginalBytes(it) != null })
        mount(remoteImages = null, allowsLocalImage = { false })
        rule.onNodeWithText("Own\nNot loaded: a local file").assertExists()
        rule.onNodeWithText("Inner\nNot loaded: a local file").assertExists()
    }

    @Test
    fun aLongPressOnAPictureThatWaitsOpensTheMenu() {
        val name = "pictures-" + UUID.randomUUID()
        ChatTransportRegistry.shared.register(name) { _, _ ->
            object : ChatTransport {
                override val events = Channel<ChatEvent>(Channel.UNLIMITED)
                override val capabilities = ChatTransportCapabilities(replies = true)
                override suspend fun start() { events.trySend(ChatEvent.SessionReady(sessionID = "s", configOptions = emptyList())) }
                override suspend fun send(command: ChatCommand) = Unit
                override suspend fun stop() { events.close() }
            }
        }
        val source = object : ChatContentSource {
            override fun observeChatContent(handler: (Any?) -> Unit): Cancellable = Cancellable { }
            override fun observeChatConfig(handler: (Any?) -> Unit): Cancellable {
                handler(buildJsonObject { put("protocol", name) })
                return Cancellable { }
            }
            override fun observeChatSearch(handler: (Any?) -> Unit): Cancellable = Cancellable { }
        }
        val item = ChatItem.Image(ChatImageItem(id = "p", role = ChatRole.REMOTE, image = ChatImage(picture("own"), "Own")))
        val properties = buildJsonObject {
            putJsonObject("appearance") { put("alignment", "dual") }
            putJsonObject("features") { put("replies", true) }
            put("remoteImages", "on-click")
            put("content", chatJson.encodeToJsonElement(ChatTranscript.serializer(), ChatTranscript(version = 2, items = listOf(item))))
        }
        val configuration = ChatConfiguration.fromJson(properties, ConsoleChatLogger())
        rule.setContent { MaterialTheme { Box(Modifier.fillMaxSize()) { ChatView(configuration = configuration, contentSource = source) } } }
        rule.waitUntil(5_000) { rule.onAllNodes(hasText("Tap to load", substring = true)).fetchSemanticsNodes().isNotEmpty() }
        rule.onNodeWithText("Own\nTap to load the local file").performTouchInput { longClick() }
        rule.onNodeWithText("Reply").assertExists()
        rule.onNodeWithContentDescription("Own").assertDoesNotExist()
    }
}
