package com.abracode.chatview

// Port of Tests/ChatViewTests/ChatRemoteImagesConfigTests.swift.
//
// The remoteImages setting: when images in message Markdown are fetched from the network. The default is automatic;
// "on-click" and "never" are what a host sets for a model or an agent, whose Markdown can use an image URL to send
// data out, and an unrecognized value fails closed to on-click. What each policy does to a rendered image is
// RichText's to test; here, that the setting parses, defaults and maps onto it.

import com.abracode.chatview.ChatConfiguration.RemoteAvatars
import com.abracode.chatview.ChatConfiguration.RemoteImages
import com.abracode.chatview.ui.ChatPicturePolicy
import com.abracode.richtext.RichTextRemoteImages
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class ChatRemoteImagesConfigTest {

    private class RecordingLogger : ChatLogger {
        val messages = mutableListOf<Pair<String, ChatLogLevel>>()

        override fun log(message: String, level: ChatLogLevel) {
            messages.add(message to level)
        }
    }

    private val logger = RecordingLogger()

    private fun parsed(value: JsonElement): RemoteImages =
        ChatConfiguration.fromJson(JsonObject(mapOf("remoteImages" to value)), logger).remoteImages

    private fun parsed(value: String): RemoteImages = parsed(JsonPrimitive(value))

    @Test
    fun theDefaultIsAutomatic() {
        val absent = ChatConfiguration.fromJson(JsonObject(emptyMap()), logger)
        assertEquals("an existing document keeps fetching as before", RemoteImages.AUTOMATIC, absent.remoteImages)
        assertEquals("and so does a programmatic host", RemoteImages.AUTOMATIC, ChatConfiguration().remoteImages)
        assertTrue(logger.messages.isEmpty())
    }

    @Test
    fun eachValueParses() {
        assertEquals(RemoteImages.AUTOMATIC, parsed("automatic"))
        assertEquals(RemoteImages.ON_CLICK, parsed("on-click"))
        assertEquals(RemoteImages.NEVER, parsed("never"))
        assertTrue(logger.messages.isEmpty())
    }

    @Test
    fun anUnknownValueFailsClosedAndSaysSo() {
        // Whoever set the key meant to restrict fetching; a typo must not turn the protection off.
        assertEquals(RemoteImages.ON_CLICK, parsed("onClick"))
        assertEquals(1, logger.messages.size)
        val (message, level) = logger.messages.first()
        assertEquals(ChatLogLevel.WARNING, level)
        assertTrue("the warning names the rejected value", message.contains("'onClick'"))
        assertTrue("and the accepted spelling", message.contains("on-click"))
        assertEquals(RemoteImages.ON_CLICK, parsed("off"))
        assertEquals("values are case sensitive, as on Apple", RemoteImages.ON_CLICK, parsed("Automatic"))
    }

    @Test
    fun aWrongTypeFailsClosed() {
        val wrong = listOf(
            JsonPrimitive(true), JsonPrimitive(false), JsonPrimitive(0), JsonNull,
            JsonObject(emptyMap()), JsonArray(listOf(JsonPrimitive("automatic"))),
        )
        for (value in wrong) {
            assertEquals("$value", RemoteImages.ON_CLICK, parsed(value))
        }
        assertEquals("each is reported", wrong.size, logger.messages.size)
    }

    @Test
    fun eachSettingMapsToTheRichTextPolicy() {
        assertEquals(RichTextRemoteImages.AUTOMATIC, RemoteImages.AUTOMATIC.richText)
        assertEquals(RichTextRemoteImages.ON_CLICK, RemoteImages.ON_CLICK.richText)
        assertEquals(RichTextRemoteImages.NEVER, RemoteImages.NEVER.richText)
    }

    @Test
    fun theConstructorTakesIt() {
        assertEquals(RemoteImages.ON_CLICK, ChatConfiguration(remoteImages = RemoteImages.ON_CLICK).remoteImages)
    }

    // Local pictures follow the setting too, and a host can refuse single files.

    private val local = "file:///sdcard/a.png"
    private val remote = "https://example.test/a.png"

    @Test
    fun localPicturesFollowTheSettingWithoutARuleOfTheHost() {
        for (setting in RemoteImages.entries) {
            val policy = ChatPicturePolicy(setting)
            assertEquals(setting.richText, policy.mode(local))
            assertEquals(setting.richText, policy.mode("Content://media/picker/1"))
            assertEquals(setting.richText, policy.mode(remote))
            assertEquals("a data: picture always shows", RichTextRemoteImages.AUTOMATIC, policy.mode("data:image/png;base64,AAAA"))
        }
    }

    @Test
    fun theHostCanRefuseAFileButNotAllowMoreThanTheSetting() {
        val asked = mutableListOf<String>()
        val refusing = ChatPicturePolicy(RemoteImages.AUTOMATIC) { asked.add(it); false }
        assertEquals(RichTextRemoteImages.NEVER, refusing.mode(local))
        assertEquals(RichTextRemoteImages.NEVER, ChatPicturePolicy(RemoteImages.AUTOMATIC) { false }.mode("content://media/1"))
        assertEquals(RichTextRemoteImages.AUTOMATIC, refusing.mode(remote))
        assertEquals("asked about local files only", listOf(local), asked)
        assertEquals(RichTextRemoteImages.ON_CLICK, ChatPicturePolicy(RemoteImages.ON_CLICK) { true }.mode(local))
        assertEquals(RichTextRemoteImages.NEVER, ChatPicturePolicy(RemoteImages.NEVER) { true }.mode(local))
    }

    @Test
    fun theHostAnswersForSinglePicturesFromTheWeb() {
        val policy = ChatPicturePolicy(
            RemoteImages.ON_CLICK,
            remoteImageRule = { url -> if (url.startsWith("https://img.example.test/")) RemoteImages.AUTOMATIC else null },
        )
        assertEquals(RichTextRemoteImages.AUTOMATIC, policy.mode("https://img.example.test/a.png"))
        assertEquals("no answer leaves the picture to the setting", RichTextRemoteImages.ON_CLICK, policy.mode(remote))
        assertEquals("a file is not its business", RichTextRemoteImages.ON_CLICK, policy.mode(local))
        assertEquals(null, ChatPicturePolicy(RemoteImages.NEVER).remoteMode(remote))
    }

    // Avatars have a setting of their own.

    private fun avatars(value: JsonElement): RemoteAvatars =
        ChatConfiguration.fromJson(JsonObject(mapOf("remoteAvatars" to value)), logger).remoteAvatars

    @Test
    fun avatarsLoadByDefaultAndAnUnknownValueMeansNever() {
        assertEquals(RemoteAvatars.AUTOMATIC, ChatConfiguration.fromJson(JsonObject(emptyMap()), logger).remoteAvatars)
        assertEquals(RemoteAvatars.AUTOMATIC, ChatConfiguration().remoteAvatars)
        assertEquals(RemoteAvatars.AUTOMATIC, avatars(JsonPrimitive("automatic")))
        assertEquals(RemoteAvatars.NEVER, avatars(JsonPrimitive("never")))
        assertEquals(
            "the two settings do not follow each other", RemoteAvatars.AUTOMATIC,
            ChatConfiguration.fromJson(JsonObject(mapOf("remoteImages" to JsonPrimitive("never"))), logger).remoteAvatars,
        )
        assertTrue(logger.messages.isEmpty())
        assertEquals("there is nothing to tap", RemoteAvatars.NEVER, avatars(JsonPrimitive("on-click")))
        assertEquals(RemoteAvatars.NEVER, avatars(JsonPrimitive(false)))
        assertEquals(2, logger.messages.size)
        assertTrue(logger.messages.all { it.first.contains("remoteAvatars") && it.second == ChatLogLevel.WARNING })
    }
}
