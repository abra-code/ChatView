package com.abracode.chatview

// On device: a voice message plays, one at a time, and says when it cannot.

import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.material3.MaterialTheme
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.test.hasText
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.test.onAllNodesWithContentDescription
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import androidx.test.platform.app.InstrumentationRegistry
import com.abracode.chatview.ui.ChatView
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.put
import kotlinx.serialization.json.putJsonObject
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Rule
import org.junit.Test
import java.io.File
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.util.UUID

class ChatVoiceInstrumentedTest {
    @get:Rule
    val rule = createComposeRule()

    private val folder = File(InstrumentationRegistry.getInstrumentation().targetContext.cacheDir, UUID.randomUUID().toString())
    private var isShown by mutableStateOf(true)

    /** Silence, as a WAV file. */
    private fun sound(name: String, seconds: Double): String {
        val rate = 8000
        val size = (rate * seconds).toInt() * 2
        val bytes = ByteBuffer.allocate(44 + size).order(ByteOrder.LITTLE_ENDIAN)
        bytes.put("RIFF".toByteArray()).putInt(36 + size).put("WAVEfmt ".toByteArray()).putInt(16)
            .putShort(1).putShort(1).putInt(rate).putInt(rate * 2).putShort(2).putShort(16)
            .put("data".toByteArray()).putInt(size)
        folder.mkdirs()
        return "file://" + File(folder, name).apply { writeBytes(bytes.array()) }.path
    }

    @After
    fun removeFiles() {
        folder.deleteRecursively()
    }

    private fun mount(vararg urls: String?, allowsLocalAudio: ((String) -> Boolean)? = null) {
        val items = urls.mapIndexed { index, url ->
            ChatItem.File(
                ChatFile(
                    id = "v$index", role = ChatRole.REMOTE, name = "voice.wav", url = url, kind = ChatFile.Kind.VOICE,
                    durationSeconds = 60 + index, transferStatus = FileTransferStatus.COMPLETED,
                ),
            )
        }
        val properties = buildJsonObject {
            putJsonObject("appearance") { put("alignment", "dual") }
            put("readOnly", true)
            put("content", chatJson.encodeToJsonElement(ChatTranscript.serializer(), ChatTranscript(version = 2, items = items)))
        }
        val configuration = ChatConfiguration.fromJson(properties, ConsoleChatLogger())
        rule.setContent {
            MaterialTheme {
                Box(Modifier.fillMaxSize()) {
                    if (isShown) {
                        ChatView(configuration = configuration, allowsLocalAudio = allowsLocalAudio)
                    }
                }
            }
        }
        rule.waitForIdle()
    }

    private fun count(description: String) = rule.onAllNodesWithContentDescription(description).fetchSemanticsNodes().size

    private fun awaitCount(description: String, count: Int) = rule.waitUntil(5_000) { count(description) == count }

    private fun tap(description: String, index: Int = 0) = rule.onAllNodesWithContentDescription(description)[index].performClick()

    @Test
    fun aMessagePlaysToItsEnd() {
        // A scheme in upper case plays too.
        mount(sound("short.wav", 1.0).replaceFirst("file:", "FILE:"))
        tap("Play")
        awaitCount("Pause", 1)
        // The elapsed time stands before the whole.
        rule.waitUntil(5_000) { rule.onAllNodes(hasText(" / 1:00", substring = true)).fetchSemanticsNodes().isNotEmpty() }
        awaitCount("Play", 1)
        rule.onNodeWithText("1:00").assertExists()
    }

    @Test
    fun aSecondMessageStopsTheFirst() {
        mount(sound("one.wav", 20.0), sound("two.wav", 20.0))
        tap("Play", 0)
        awaitCount("Pause", 1)
        tap("Play", 0)   // the only one that is left
        rule.waitUntil(5_000) { rule.onAllNodes(hasText(" / 1:01", substring = true)).fetchSemanticsNodes().isNotEmpty() }
        assertEquals(1, count("Pause"))
        tap("Pause")
        awaitCount("Play", 2)
    }

    @Test
    fun whatCannotBePlayedSaysSo() {
        val broken = "file://" + File(folder.apply { mkdirs() }, "broken.wav").apply { writeText("no sound") }.path
        val asked = mutableListOf<String>()
        val refused = sound("refused.wav", 20.0)
        // "file:no-path" has no path, which MediaPlayer does not survive by itself.
        val urls = listOf(null, "https://example.test/voice.m4a", "file:///missing.wav", broken, refused, "file:no-path")
        mount(*urls.toTypedArray(), allowsLocalAudio = { url -> asked.add(url); url != refused })
        for (index in urls.indices) {
            tap("Play", index)
            rule.waitUntil(5_000) {
                rule.onAllNodes(hasText("1:0$index \u00B7 Cannot be played")).fetchSemanticsNodes().isNotEmpty()
            }
            assertEquals("only the last one says it", 1, rule.onAllNodes(hasText("Cannot be played", substring = true)).fetchSemanticsNodes().size)
        }
        assertEquals("the host is asked about files on this device", urls.drop(2), asked)
    }

    @Test
    fun theSoundEndsWithTheView() {
        val manager = InstrumentationRegistry.getInstrumentation().targetContext.getSystemService(android.media.AudioManager::class.java)
        mount(sound("long.wav", 20.0))
        tap("Play")
        rule.waitUntil(5_000) { manager.isMusicActive }
        isShown = false
        rule.waitUntil(5_000) { !manager.isMusicActive }
    }
}
