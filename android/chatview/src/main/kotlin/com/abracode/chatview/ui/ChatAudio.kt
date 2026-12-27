package com.abracode.chatview.ui

import android.content.Context
import android.media.AudioAttributes
import android.media.AudioFocusRequest
import android.media.AudioManager
import android.media.MediaPlayer
import android.net.Uri
import androidx.compose.runtime.Composable
import androidx.compose.runtime.SideEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableFloatStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.runtime.staticCompositionLocalOf
import androidx.compose.ui.platform.LocalContext
import androidx.lifecycle.compose.LifecycleStartEffect
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull
import java.io.IOException

/**
 * Plays the voice messages of one chat, one at a time: a second one stops the first. Only a file on this device plays
 * (`file:`, `content:`). One that is still elsewhere does not start, nor does one that the host refuses, and the row then says
 * so. A port of Swift's `ChatAudioController`. For the main thread.
 *
 * @param allows Is asked before a file is opened. Without it none is refused.
 */
internal class ChatAudio(
    private val context: Context,
    private val scope: CoroutineScope,
    var allows: ((url: String) -> Boolean)? = null,
) {
    var playingID by mutableStateOf<String?>(null)
        private set

    /** From 0 to 1. */
    var progress by mutableFloatStateOf(0f)
        private set

    /** The message whose sound did not start, or broke off, after the last tap. */
    var failedID by mutableStateOf<String?>(null)
        private set

    private var job: Job? = null

    fun toggle(id: String, url: String?) {
        val wasPlaying = playingID == id
        stop()
        if (wasPlaying) {
            return
        }
        // MediaPlayer knows the schemes only in lower case.
        val uri = url?.let(Uri::parse)?.normalizeScheme()
        if (uri?.scheme !in listOf("file", "content") || allows?.invoke(url!!) == false) {
            failedID = id
            return
        }
        playingID = id
        job = scope.launch {
            val isComplete = play(uri!!)
            // Not after stop(), which cancels this.
            job = null
            stop()
            if (!isComplete) {
                failedID = id
            }
        }
    }

    fun stop() {
        job?.cancel()
        job = null
        playingID = null
        failedID = null
        progress = 0f
    }

    /** Returns at the end. Says whether the file could be played. */
    private suspend fun play(uri: Uri): Boolean {
        val attributes = AudioAttributes.Builder()
            .setUsage(AudioAttributes.USAGE_MEDIA)
            .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH)
            .build()
        val end = CompletableDeferred<Boolean>()
        // Music of another app pauses meanwhile. A call or another player that takes the sound ends the message.
        val focus = AudioFocusRequest.Builder(AudioManager.AUDIOFOCUS_GAIN_TRANSIENT)
            .setAudioAttributes(attributes)
            .setOnAudioFocusChangeListener { change ->
                if (change == AudioManager.AUDIOFOCUS_LOSS || change == AudioManager.AUDIOFOCUS_LOSS_TRANSIENT) {
                    end.complete(true)
                }
            }
            .build()
        val sound = context.getSystemService(AudioManager::class.java)
        val player = MediaPlayer()
        try {
            player.setAudioAttributes(attributes)
            player.setOnCompletionListener { end.complete(true) }
            player.setOnErrorListener { _, _, _ -> end.complete(false) }
            withContext(Dispatchers.IO) {
                // Both read the file.
                player.setDataSource(context, uri)
                player.prepare()
            }
            if (sound.requestAudioFocus(focus) != AudioManager.AUDIOFOCUS_REQUEST_GRANTED) {
                return false
            }
            player.start()
            val duration = player.duration
            while (withTimeoutOrNull(100) { end.await() } == null) {
                if (duration > 0) {
                    progress = (player.currentPosition.toFloat() / duration).coerceIn(0f, 1f)
                }
            }
            return end.await()
        } catch (_: IOException) {
            return false
        } catch (e: CancellationException) {
            throw e
        } catch (_: RuntimeException) {
            // A provider can throw anything, and a "file:" address without a path throws a NullPointerException.
            return false
        } finally {
            player.release()
            sound.abandonAudioFocusRequest(focus)
        }
    }
}

/** A player that goes silent with the view, and when the app leaves the screen, where nothing could stop it. */
@Composable
internal fun rememberChatAudio(allows: ((url: String) -> Boolean)?): ChatAudio {
    val context = LocalContext.current.applicationContext
    val scope = rememberCoroutineScope()
    val audio = remember { ChatAudio(context, scope) }
    SideEffect { audio.allows = allows }
    LifecycleStartEffect(audio) { onStopOrDispose { audio.stop() } }
    return audio
}

/** The player of the chat around. */
internal val LocalChatAudio = staticCompositionLocalOf<ChatAudio> { error("no chat around") }
