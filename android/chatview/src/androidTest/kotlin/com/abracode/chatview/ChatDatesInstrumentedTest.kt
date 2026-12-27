package com.abracode.chatview

// On device: the 12-hour or 24-hour clock that the user chose in the settings.

import android.os.ParcelFileDescriptor
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.material3.MaterialTheme
import androidx.compose.ui.Modifier
import androidx.compose.ui.test.hasText
import androidx.compose.ui.test.junit4.createAndroidComposeRule
import androidx.compose.ui.test.onNodeWithText
import androidx.lifecycle.Lifecycle
import androidx.activity.ComponentActivity
import androidx.test.platform.app.InstrumentationRegistry
import com.abracode.chatview.ui.ChatDates
import com.abracode.chatview.ui.ChatView
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.put
import kotlinx.serialization.json.putJsonObject
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Rule
import org.junit.Test
import java.time.Instant
import java.time.LocalDateTime
import java.time.ZoneId
import java.util.Locale

class ChatDatesInstrumentedTest {
    @get:Rule
    val rule = createAndroidComposeRule<ComponentActivity>()

    private val before = shell("settings get system time_12_24").trim()

    private fun shell(command: String): String {
        val output = InstrumentationRegistry.getInstrumentation().uiAutomation.executeShellCommand(command)
        return ParcelFileDescriptor.AutoCloseInputStream(output).use { it.readBytes().decodeToString() }
    }

    @After
    fun restoreTheClock() {
        shell(if (before == "null") "settings delete system time_12_24" else "settings put system time_12_24 $before")
    }

    @Test
    fun theChoiceWinsOverTheLanguage() {
        val moment = Instant.parse("2026-08-17T15:42:00Z")
        val dates = ChatDates(Locale.US, ZoneId.of("UTC"), uses24Hours = true)
        assertEquals("15:42", dates.time(moment))
        assertEquals("Aug 17, 2026, 15:42", dates.dateAndTime(moment))
        assertEquals("3:42", ChatDates(Locale.GERMANY, ZoneId.of("UTC"), uses24Hours = false).time(moment).take(4))
    }

    @Test
    fun aChangeShowsWhenTheAppComesBack() {
        shell("settings put system time_12_24 24")
        val moment = LocalDateTime.of(2026, 8, 17, 15, 42).atZone(ZoneId.systemDefault()).toInstant()
        val message = ChatItem.Message(ChatMessage(id = "m", role = ChatRole.REMOTE, text = "Hello", timestamp = moment.toString()))
        val properties = buildJsonObject {
            putJsonObject("appearance") { put("alignment", "dual") }
            put("readOnly", true)
            put("content", chatJson.encodeToJsonElement(ChatTranscript.serializer(), ChatTranscript(version = 2, items = listOf(message))))
        }
        val configuration = ChatConfiguration.fromJson(properties, ConsoleChatLogger())
        rule.setContent { MaterialTheme { Box(Modifier.fillMaxSize()) { ChatView(configuration = configuration) } } }
        rule.onNodeWithText("15:42").assertExists()
        rule.activityRule.scenario.moveToState(Lifecycle.State.CREATED)
        shell("settings put system time_12_24 12")
        rule.activityRule.scenario.moveToState(Lifecycle.State.RESUMED)
        rule.waitUntil(5_000) { rule.onAllNodes(hasText("3:42", substring = true)).fetchSemanticsNodes().isNotEmpty() }
    }
}
