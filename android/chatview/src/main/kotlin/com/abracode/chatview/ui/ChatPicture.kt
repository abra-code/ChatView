package com.abracode.chatview.ui

import androidx.compose.foundation.background
import androidx.compose.foundation.combinedClickable
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.compositionLocalOf
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import com.abracode.asyncimagecache.CachedImage
import com.abracode.asyncimagecache.ContentMode
import com.abracode.asyncimagecache.ImageStore
import com.abracode.chatview.ChatConfiguration.RemoteAvatars
import com.abracode.chatview.ChatConfiguration.RemoteImages
import com.abracode.chatview.ChatImage
import com.abracode.richtext.RichTextImageHold
import com.abracode.richtext.RichTextImagePlaceholder
import com.abracode.richtext.RichTextRemoteImages
import com.abracode.richtext.RichTextURLPolicy

/**
 * When the pictures of a chat load: those in Markdown and those that are messages of their own, and avatars by a rule of
 * their own ([showsAvatar], the configuration's `remoteAvatars`). Every picture of a message follows
 * the configuration's `remoteImages`, also one on this device (`file:`, `content:`): the other side of the conversation wrote its address. The
 * host can refuse single files besides. Without [allowsLocalImage] it refuses none. A port of Swift's `ChatPicturePolicy`.
 */
internal data class ChatPicturePolicy(
    val remoteImages: RemoteImages = RemoteImages.AUTOMATIC,
    val remoteAvatars: RemoteAvatars = RemoteAvatars.AUTOMATIC,
    /** The host's answer for single pictures from the web, in the place of [remoteImages]; null from it leaves one to it. */
    val remoteImageRule: ((url: String) -> RemoteImages?)? = null,
    val allowsLocalImage: ((url: String) -> Boolean)? = null,
) {
    /** The host's answer for one picture from the web, as RichText's rule for single remote images wants it. */
    fun remoteMode(url: String): RichTextRemoteImages? = remoteImageRule?.invoke(url)?.richText

    fun mode(url: String): RichTextRemoteImages = when {
        RichTextURLPolicy.isLocalImage(url) || url.startsWith("content:", ignoreCase = true) ->
            if (allowsLocalImage?.invoke(url) == false) RichTextRemoteImages.NEVER else remoteImages.richText
        RichTextURLPolicy.isRemoteImage(url) -> remoteMode(url) ?: remoteImages.richText
        else -> RichTextRemoteImages.AUTOMATIC
    }

    /**
     * Whether the picture shows without a tap: it may load, or it is in the cache, which sends nothing. One on this device
     * under NEVER does not show from the cache either, as in RichText.
     */
    fun showsAtOnce(url: String, store: ImageStore): Boolean = when (mode(url)) {
        RichTextRemoteImages.AUTOMATIC -> true
        RichTextRemoteImages.NEVER -> RichTextURLPolicy.isRemoteImage(url) && store.cachedOriginalBytes(url) != null
        RichTextRemoteImages.ON_CLICK -> store.cachedOriginalBytes(url) != null
    }

    /**
     * Whether an avatar's picture shows. `remoteImages` is not asked: an avatar has no placeholder to tap. One on this
     * device shows where avatars load and the host does not refuse it. Under NEVER a picture from the web still shows
     * from the cache, which sends nothing.
     */
    fun showsAvatar(url: String, store: ImageStore): Boolean = when {
        RichTextURLPolicy.isLocalImage(url) || url.startsWith("content:", ignoreCase = true) ->
            remoteAvatars == RemoteAvatars.AUTOMATIC && allowsLocalImage?.invoke(url) != false
        !RichTextURLPolicy.isRemoteImage(url) -> true
        else -> remoteAvatars == RemoteAvatars.AUTOMATIC || store.cachedOriginalBytes(url) != null
    }
}

/** The policy of the chat around, as nearly every row has pictures. */
internal val LocalChatPictures = compositionLocalOf { ChatPicturePolicy() }

/**
 * A picture that is a message of its own, drawn with CachedImage once it may load. Before that a placeholder says what
 * RichText's says for a picture in Markdown. [onLongClick] is the long press of the row around: a tappable placeholder takes
 * the press, so the row would not see it.
 */
@Composable
internal fun ChatPicture(
    image: ChatImage,
    cornerRadius: Dp,
    maxPixelWidth: Float,
    modifier: Modifier = Modifier,
    onLongClick: (() -> Unit)? = null,
) {
    val pictures = LocalChatPictures.current
    // A tap does not hold for another picture or another setting.
    var approved by remember(image.url) { mutableStateOf(false) }
    val isTappable = pictures.mode(image.url) == RichTextRemoteImages.ON_CLICK
    if ((isTappable && approved) || pictures.showsAtOnce(image.url, ImageStore.shared(LocalContext.current))) {
        CachedImage(
            url = image.url,
            modifier = modifier,
            intrinsicSize = image.pixelSize?.let { Size(it.width.toFloat(), it.height.toFloat()) },
            cornerRadius = cornerRadius,
            contentMode = ContentMode.Fill,
            maxPixelWidth = maxPixelWidth,
            contentDescription = image.alt.ifEmpty { "Image" },
        )
        return
    }
    val hold = if (isTappable) RichTextImageHold.AWAITING_CLICK else RichTextImageHold.OFF
    Box(
        modifier = modifier
            .fillMaxWidth()
            .heightIn(min = 100.dp)
            .clip(RoundedCornerShape(cornerRadius))
            .background(MaterialTheme.colorScheme.onSurface.copy(alpha = 0.12f))
            .then(
                if (isTappable) {
                    Modifier.combinedClickable(
                        enabled = LocalChatEnabled.current,
                        onClickLabel = "Load image",
                        role = Role.Button,
                        onLongClick = onLongClick,
                    ) { approved = true }
                } else {
                    Modifier
                },
            )
            .padding(12.dp),
        contentAlignment = Alignment.Center,
    ) {
        Text(
            RichTextImagePlaceholder.label(image.alt, image.url, failed = false, hold = hold, action = "Tap"),
            style = MaterialTheme.typography.labelMedium,
            color = MaterialTheme.colorScheme.onSurfaceVariant,
            textAlign = TextAlign.Center,
        )
    }
}
