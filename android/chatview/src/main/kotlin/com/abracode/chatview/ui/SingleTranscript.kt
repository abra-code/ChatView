package com.abracode.chatview.ui

// The single-alignment transcript rows, the default layout: every message is full width, and a role label and a
// tint tell the parties apart. The Kotlin twin of MessageRow, ImageRow and the awaiting indicator in
// Sources/ChatView/ChatView.swift. Captions, thoughts and tool cards are shared with dual alignment (SharedItemRow).

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.ui.Modifier
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.unit.dp
import com.abracode.asyncimagecache.CachedImage
import com.abracode.asyncimagecache.ContentMode
import com.abracode.chatview.ChatConfiguration
import com.abracode.chatview.ChatItem
import com.abracode.chatview.ChatMessage
import com.abracode.chatview.ChatRole
import com.abracode.richtext.rendering.RichText

private val SingleRowShape = RoundedCornerShape(10.dp)
private val SingleImageMaxWidth = 280.dp

/** Renders one item. The transcript passes only items that isDrawnInSingleAlignment accepts. */
@Composable
internal fun SingleTranscriptRow(item: ChatItem, actions: DualRowActions, find: RowFind) {
    when (item) {
        is ChatItem.Message -> SingleMessageRow(item.message, actions, find)
        is ChatItem.Image -> SingleImageRow(item, actions.config)
        else -> SharedItemRow(item, actions, find)
    }
}

@Composable
private fun SingleMessageRow(message: ChatMessage, actions: DualRowActions, find: RowFind) {
    LabeledRow(message.role, actions.config) {
        Box(
            modifier = Modifier
                .fillMaxWidth()
                .background(singleRowColor(message.role, actions.config), SingleRowShape)
                .padding(10.dp),
        ) {
            if (message.text.isEmpty() && message.isStreaming) {
                Text(ELLIPSIS, color = MaterialTheme.colorScheme.onSurfaceVariant)
            } else {
                RichText(
                    markdown = message.text,
                    modifier = Modifier.fillMaxWidth(),
                    highlights = find.body,
                    onCurrentMatchBounds = if (find.isCurrent) actions.onCurrentMatchBounds else null,
                    remoteImages = actions.config.remoteImages.richText,
                    linksEnabled = LocalChatEnabled.current,
                )
            }
        }
    }
}

/** A bare picture under its role label. The caption is not drawn, as in Swift. */
@Composable
private fun SingleImageRow(item: ChatItem.Image, config: ChatConfiguration) {
    val image = item.item.image
    LabeledRow(item.item.role, config) {
        CachedImage(
            url = image.url,
            modifier = Modifier.widthIn(max = SingleImageMaxWidth),
            intrinsicSize = image.pixelSize?.let { Size(it.width.toFloat(), it.height.toFloat()) },
            cornerRadius = 10.dp,
            contentMode = ContentMode.Fill,
            maxPixelWidth = SingleImageMaxWidth.value * 3f,
            contentDescription = image.alt.ifEmpty { "Image" },
        )
    }
}

/** A small spinner in the agent's tint, shown while a prompt has had no answer for a while. */
@Composable
internal fun SingleAwaitingIndicatorRow(config: ChatConfiguration) {
    LabeledRow(ChatRole.AGENT, config) {
        Box(
            modifier = Modifier
                .background(singleRowColor(ChatRole.AGENT, config), SingleRowShape)
                .padding(10.dp)
                .testTag("chat.awaiting.indicator"),
        ) {
            CircularProgressIndicator(modifier = Modifier.size(16.dp), strokeWidth = 2.dp)
        }
    }
}

/** The role label, when the configuration shows one, above [content]. */
@Composable
private fun LabeledRow(role: ChatRole, config: ChatConfiguration, content: @Composable () -> Unit) {
    val label = config.style(role).label
    Column(modifier = Modifier.fillMaxWidth(), verticalArrangement = Arrangement.spacedBy(2.dp)) {
        if (config.showRoleLabels && label.isNotEmpty()) {
            Text(label, style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
        }
        content()
    }
}

@Composable
private fun singleRowColor(role: ChatRole, config: ChatConfiguration) =
    ChatTint.color(config.style(role).tint).copy(alpha = 0.12f)
