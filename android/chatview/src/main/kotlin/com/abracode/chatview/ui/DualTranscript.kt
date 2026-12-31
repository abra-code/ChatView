@file:OptIn(ExperimentalFoundationApi::class, ExperimentalLayoutApi::class)

package com.abracode.chatview.ui

// A6 Compose transcript view - the row composables. One dispatch entry point (DualTranscriptRow) wraps each item
// in the run-spacing / day-separator column and renders the per-kind body: message / image / file (+ voice)
// bubbles with the dual (leading / trailing) skeleton, centered captions for system / member / call / error, and
// minimal Tier-2 placeholders for thoughts / tool calls. No composer - this stage is transcript-only.

import androidx.compose.foundation.ExperimentalFoundationApi
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.combinedClickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ExperimentalLayoutApi
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.offset
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.Reply
import androidx.compose.material.icons.filled.ArrowDownward
import androidx.compose.material.icons.filled.Call
import androidx.compose.material.icons.filled.Cancel
import androidx.compose.material.icons.filled.ContentCopy
import androidx.compose.material.icons.filled.Delete
import androidx.compose.material.icons.filled.Edit
import androidx.compose.material.icons.filled.Error
import androidx.compose.material.icons.filled.ErrorOutline
import androidx.compose.material.icons.filled.Group
import androidx.compose.material.icons.filled.History
import androidx.compose.material.icons.filled.InsertDriveFile
import androidx.compose.material.icons.filled.Pause
import androidx.compose.material.icons.filled.PlayArrow
import androidx.compose.material.icons.filled.Psychology
import androidx.compose.material.icons.filled.Videocam
import androidx.compose.material.icons.filled.Warning
import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.material.icons.automirrored.filled.KeyboardArrowRight
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.LinearProgressIndicator
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.rotate
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalClipboardManager
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalLayoutDirection
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.role
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.stateDescription
import androidx.compose.ui.text.AnnotatedString
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontStyle
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.LayoutDirection
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.abracode.asyncimagecache.CachedImage
import com.abracode.asyncimagecache.ContentMode
import com.abracode.asyncimagecache.ImageStore
import com.abracode.chatview.ChatConfiguration
import com.abracode.chatview.ChatFile
import com.abracode.chatview.ChatItem
import com.abracode.chatview.ChatMessage
import com.abracode.chatview.ChatRole
import com.abracode.chatview.ChatTimestamp
import com.abracode.chatview.ChatVisibleText
import com.abracode.chatview.FileTransferStatus
import com.abracode.chatview.MessageStatus
import com.abracode.chatview.Reaction
import com.abracode.chatview.ReplyRef
import com.abracode.chatview.ToolCallModel
import com.abracode.chatview.ToolDetailLimits
import com.abracode.chatview.ToolDetailText
import com.abracode.chatview.hasDetail
import com.abracode.diffview.DiffView
import com.abracode.richtext.RichTextRemoteImages
import com.abracode.richtext.rendering.RichText
import java.time.Instant

// --- Dispatch + run/day wrapper. ------------------------------------------------------------------------------

/**
 * Renders one transcript item: the optional day separator, then the per-kind body, inside a run-spacing column
 * (extra top gap at the start of a run). This is the single item composable the LazyColumn keys per id.
 */
@Composable
internal fun DualTranscriptRow(ctx: DualRowContext, actions: DualRowActions, highlighted: Boolean, find: RowFind = RowFind.None) {
    Column(
        modifier = Modifier
            .fillMaxWidth()
            .padding(top = if (ctx.info.isFirstInRun) 8.dp else 4.dp),
        verticalArrangement = Arrangement.spacedBy(4.dp),
    ) {
        val ts = ctx.timestamp
        if (ctx.info.startsNewDay && ts != null) {
            DaySeparatorRow(ts)
        }
        when (val item = ctx.item) {
            is ChatItem.Message -> DualMessageRow(ctx, actions, item.message, highlighted, find)
            is ChatItem.Image -> DualImageRow(ctx, actions, item, find)
            is ChatItem.File -> DualFileRow(ctx, actions, item.file, find)
            is ChatItem.MemberEventItem ->
                CenteredCaption(memberEventText(item.event), Icons.Filled.Group, MaterialTheme.colorScheme.onSurfaceVariant, find.caption)
            is ChatItem.CallEventItem -> {
                val tint = if (item.event.isNegative()) MaterialTheme.colorScheme.error else MaterialTheme.colorScheme.onSurfaceVariant
                val icon = if (item.event.isVideo == true) Icons.Filled.Videocam else Icons.Filled.Call
                CenteredCaption(callEventText(item.event), icon, tint, find.caption)
            }
            // The find ranges are into the headline, which the caption starts with. A digest is not shown here, as in Swift.
            is ChatItem.SessionEventItem -> CenteredCaption(
                displayedSessionEventLines(item.event, LocalChatDates.current).joined,
                Icons.Filled.History,
                MaterialTheme.colorScheme.onSurfaceVariant,
                find.caption,
            )
            is ChatItem.System, is ChatItem.Error, is ChatItem.Thought, is ChatItem.ToolCall ->
                SharedItemRow(item, actions, find)
        }
    }
}

/** The rows that have no sender side and look the same in both alignments: captions, thoughts and tool cards. */
@Composable
internal fun SharedItemRow(item: ChatItem, actions: DualRowActions, find: RowFind) {
    when (item) {
        is ChatItem.System -> CenteredCaption(item.text, null, MaterialTheme.colorScheme.onSurfaceVariant, find.caption)
        is ChatItem.Error -> CenteredCaption(item.text, Icons.Filled.Warning, MaterialTheme.colorScheme.error, find.caption)
        is ChatItem.Thought -> ThoughtRow(
            thought = item.thought,
            initiallyExpanded = actions.config.surfaces.thoughts != ChatConfiguration.SurfaceMode.COLLAPSED,
            remoteImages = actions.config.remoteImages.richText,
            find = find,
            actions = actions,
        )
        is ChatItem.ToolCall -> ToolCallRow(
            call = item.call,
            compact = actions.config.surfaces.toolCalls == ChatConfiguration.SurfaceMode.COLLAPSED,
            showsDiff = actions.config.surfaces.diffs != ChatConfiguration.SurfaceMode.HIDDEN,
            remoteImages = actions.config.remoteImages.richText,
            asked = actions.askedCalls,
            find = find,
            actions = actions,
        )
        is ChatItem.SessionEventItem -> SessionEventRow(item.event, find.caption)
        // These have a layout of their own in each alignment, or none in single.
        is ChatItem.Message, is ChatItem.Image, is ChatItem.File,
        is ChatItem.MemberEventItem, is ChatItem.CallEventItem -> Unit
    }
}

// --- Shared dual skeleton. ------------------------------------------------------------------------------------

/**
 * How far the reaction badge hangs above the bubble's top edge and outside its outer edge, and the room the row
 * reserves above a reacted bubble (the rise plus clearance from the bubble before it). Same values as the Swift
 * ReactionBadge (rise / outset / inset). The rise puts the badge's bottom edge near the bubble's text inset, so it
 * covers the corner and stays off the first line.
 */
private val REACTION_RISE = 18.dp
private val REACTION_OUTSET = 10.dp
private val REACTION_INSET = REACTION_RISE + 2.dp

/**
 * The leading / trailing bubble skeleton. A sender label (first of an incoming run) sits above a bottom-aligned
 * avatar + bubble row - the avatar meets the bubble's BOTTOM edge, never sinking to the reactions / caption below
 * it - and the caption sits underneath, indented to line up with the bubble. A reaction, when
 * present, overlays the bubble's top-OUTER corner (Apple-style), decoupled from the bottom caption stack so it
 * never collides with the time / delivery status (which live on the inner / trailing side of an own message).
 */
@Composable
private fun DualRowScaffold(
    ctx: DualRowContext,
    actions: DualRowActions,
    reactions: (@Composable () -> Unit)? = null,
    caption: (@Composable () -> Unit)? = null,
    bubble: @Composable () -> Unit,
) {
    val isSelf = ctx.isSelf
    val info = ctx.info
    val showAvatars = actions.config.showAvatars
    // The incoming avatar gutter (avatar 28 + 6 gap); the sender label and caption indent by it so they line up
    // with the bubble instead of the avatar. Own rows and no-avatar configs have no gutter.
    val contentIndent = if (showAvatars && !isSelf) 34.dp else 0.dp
    Column(
        modifier = Modifier.fillMaxWidth(),
        horizontalAlignment = if (isSelf) Alignment.End else Alignment.Start,
        verticalArrangement = Arrangement.spacedBy(2.dp),
    ) {
        if (!isSelf && info.isFirstInRun && actions.showsSenderNames && !ctx.senderName.isNullOrEmpty()) {
            Text(
                ctx.senderName,
                style = MaterialTheme.typography.bodySmall,
                color = MaterialTheme.colorScheme.onSurfaceVariant,
                modifier = Modifier.padding(start = contentIndent + 4.dp, end = 4.dp),
            )
        }
        Row(
            modifier = Modifier.fillMaxWidth(),
            horizontalArrangement = if (isSelf) Arrangement.End else Arrangement.spacedBy(6.dp, Alignment.Start),
            verticalAlignment = Alignment.Bottom,
        ) {
            if (isSelf) {
                Spacer(Modifier.weight(1f, fill = false).widthIn(min = 40.dp))
            } else if (showAvatars) {
                if (info.isLastInRun) {
                    AvatarView(ctx.senderName, ctx.avatarURL, 28.dp)
                } else {
                    Spacer(Modifier.width(28.dp).height(1.dp))
                }
            }
            // The badge hangs into the top padding, which is the room the row reserves for it: offset() is
            // placement-only and adds nothing to layout, so without the inset the badge lands on the previous
            // bubble of a run. The padding is outside the Box, so matchParentSize below still matches the bubble.
            Box(
                modifier = Modifier
                    .widthIn(max = actions.maxBubbleWidth)
                    .padding(top = if (reactions != null) REACTION_INSET else 0.dp),
            ) {
                bubble()
                if (reactions != null) {
                    // Overlapping badge on the bubble's top-outer corner (trailing for incoming, leading for own),
                    // on a flat surface pill (no elevation, like the Swift row). It hangs off the corner the way a
                    // Messages tapback does - most of it above the top edge, a third of a chip outside the side
                    // edge - so it covers the rounded corner and stays off the text. matchParentSize sizes this
                    // layer to the bubble WITHOUT driving the Box's own size, so a reaction pill wider than a short
                    // bubble does not grow the Box and shove the badge / bubble off-corner - TopEnd / TopStart pin
                    // to the bubble's real corner, matching SwiftUI's .overlay (which never affects the base
                    // geometry). The avatar still meets the bubble's bottom edge.
                    Box(modifier = Modifier.matchParentSize()) {
                        Surface(
                            shape = RoundedCornerShape(50),
                            color = MaterialTheme.colorScheme.surface,
                            modifier = Modifier
                                .align(if (isSelf) Alignment.TopStart else Alignment.TopEnd)
                                .offset(x = if (isSelf) -REACTION_OUTSET else REACTION_OUTSET, y = -REACTION_RISE),
                        ) {
                            Box(modifier = Modifier.padding(2.dp)) { reactions() }
                        }
                    }
                }
            }
            if (!isSelf) {
                Spacer(Modifier.weight(1f, fill = false).widthIn(min = 40.dp))
            }
        }
        if (caption != null) {
            Box(
                modifier = Modifier.fillMaxWidth().padding(start = contentIndent),
                contentAlignment = if (isSelf) Alignment.CenterEnd else Alignment.CenterStart,
            ) {
                caption()
            }
        }
    }
}

// --- Message. -------------------------------------------------------------------------------------------------

@Composable
private fun DualMessageRow(ctx: DualRowContext, actions: DualRowActions, msg: ChatMessage, highlighted: Boolean, find: RowFind) {
    DualRowScaffold(
        ctx = ctx,
        actions = actions,
        reactions = if (actions.canReact && !msg.reactions.isNullOrEmpty()) {
            { ReactionChips(msg.reactions!!, msg.id, actions) }
        } else {
            null
        },
        caption = when {
            ctx.info.isLastInRun -> { { MessageCaption(actions, msg, ctx.isSelf) } }
            // The status of the last message says nothing about this one, and only here can it be sent again.
            ctx.isSelf && msg.status == MessageStatus.FAILED && actions.config.showDeliveryStatus -> {
                { Box(Modifier.padding(horizontal = 4.dp)) { DeliveryStatusCaption(MessageStatus.FAILED, msg.id, actions) } }
            }
            else -> null
        },
    ) {
        MessageBubble(ctx, actions, msg, highlighted, find)
    }
}

@Composable
private fun MessageBubble(ctx: DualRowContext, actions: DualRowActions, msg: ChatMessage, highlighted: Boolean, find: RowFind) {
    if (msg.deleted == true) {
        Text(
            "Message deleted",
            style = MaterialTheme.typography.bodyMedium,
            fontStyle = FontStyle.Italic,
            color = MaterialTheme.colorScheme.onSurfaceVariant,
            modifier = Modifier.padding(horizontal = 10.dp, vertical = 7.dp),
        )
        return
    }
    val bubbleBg = if (ctx.isSelf) {
        ChatTint.color(actions.config.style(msg.role).tint).copy(alpha = 0.22f)
    } else {
        MaterialTheme.colorScheme.onSurfaceVariant.copy(alpha = 0.14f)
    }
    Column(
        modifier = Modifier
            .clip(BubbleShape)
            .background(bubbleBg)
            .then(
                if (highlighted) {
                    Modifier.border(2.dp, MaterialTheme.colorScheme.primary, BubbleShape)
                } else {
                    Modifier
                },
            )
            .combinedClickable(enabled = LocalChatEnabled.current, onClick = {}, onLongClick = { actions.openMenu(msg.id) })
            .padding(horizontal = 10.dp, vertical = 7.dp),
        verticalArrangement = Arrangement.spacedBy(4.dp),
    ) {
        msg.replyTo?.let { ref ->
            ReplyQuote(ref, onClick = { actions.jumpTo(ref.itemID) })
        }
        if (msg.text.isEmpty() && msg.isStreaming) {
            Text("...", color = MaterialTheme.colorScheme.onSurfaceVariant)
        } else {
            RichText(
                markdown = msg.text,
                highlights = find.body,
                onCurrentMatchBounds = if (find.isCurrent) actions.onCurrentMatchBounds else null,
                remoteImages = actions.config.remoteImages.richText,
                linksEnabled = LocalChatEnabled.current,
                remoteImageRule = LocalChatPictures.current::remoteMode,
                localImages = LocalChatPictures.current::mode,
            )
        }
        MessageContextMenu(actions.isMenuOpen(msg.id), onDismiss = { actions.openMenu(null) }, msg, ctx.isSelf, actions)
        // The menu closes when its bubble goes, as when the message is deleted, so that it does not open by itself when the
        // message is shown again. A bubble that goes because its message has another id leaves the menu open on the new one.
        val latestActions by rememberUpdatedState(actions)
        DisposableEffect(msg.id) {
            onDispose { if (latestActions.isMenuOpen(msg.id)) latestActions.openMenu(null) }
        }
    }
}

@Composable
private fun MessageCaption(actions: DualRowActions, msg: ChatMessage, isSelf: Boolean) {
    val onVariant = MaterialTheme.colorScheme.onSurfaceVariant
    val formatted = ChatTimestamp.parse(msg.timestamp)?.let(LocalChatDates.current::time)
    val showTs = actions.config.showTimestamps
    val timeText: String? = if (!showTs || formatted == null) {
        if (msg.editedAt != null) "(edited)" else null
    } else {
        formatted + (if (msg.editedAt != null) " $MIDDLE_DOT (edited)" else "")
    }
    if (isSelf) {
        Row(
            modifier = Modifier.padding(horizontal = 4.dp),
            horizontalArrangement = Arrangement.spacedBy(4.dp),
            verticalAlignment = Alignment.CenterVertically,
        ) {
            if (timeText != null) {
                Text(timeText, style = MaterialTheme.typography.bodySmall, color = onVariant)
            }
            if (actions.config.showDeliveryStatus && msg.status != null) {
                DeliveryStatusCaption(msg.status, msg.id, actions)
            }
        }
    } else if (timeText != null) {
        Text(
            timeText,
            style = MaterialTheme.typography.bodySmall,
            color = onVariant,
            modifier = Modifier.padding(horizontal = 4.dp),
        )
    }
}

@Composable
private fun DeliveryStatusCaption(status: MessageStatus, id: String, actions: DualRowActions) {
    val caption = MaterialTheme.typography.bodySmall
    val onVariant = MaterialTheme.colorScheme.onSurfaceVariant
    when (status) {
        MessageStatus.SENDING -> Text("Sending...", style = caption, color = onVariant)
        MessageStatus.SENT -> Text("Sent", style = caption, color = onVariant)
        MessageStatus.DELIVERED -> Text("Delivered", style = caption, color = onVariant)
        MessageStatus.READ -> Text("Read", style = caption, color = MaterialTheme.colorScheme.primary)
        MessageStatus.FAILED -> Row(
            modifier = Modifier.clickable(enabled = LocalChatEnabled.current) { actions.resend(id) },
            horizontalArrangement = Arrangement.spacedBy(2.dp),
            verticalAlignment = Alignment.CenterVertically,
        ) {
            Icon(Icons.Filled.Error, contentDescription = null, tint = MaterialTheme.colorScheme.error, modifier = Modifier.size(14.dp))
            Text("Failed - tap to retry", style = caption, color = MaterialTheme.colorScheme.error)
        }
    }
}

@Composable
private fun MessageContextMenu(
    expanded: Boolean,
    onDismiss: () -> Unit,
    msg: ChatMessage,
    isSelf: Boolean,
    actions: DualRowActions,
) {
    val clipboard = LocalClipboardManager.current
    DropdownMenu(expanded = expanded, onDismissRequest = onDismiss) {
        if (actions.canReact) {
            QuickReactionRow(msg.id, actions, onDismiss)
        }
        if (actions.canReply) {
            DropdownMenuItem(
                text = { Text("Reply") },
                leadingIcon = { Icon(Icons.AutoMirrored.Filled.Reply, contentDescription = null) },
                onClick = { actions.reply(msg.id); onDismiss() },
                enabled = LocalChatEnabled.current,
            )
        }
        if (actions.canEdit && isSelf) {
            DropdownMenuItem(
                text = { Text("Edit") },
                leadingIcon = { Icon(Icons.Filled.Edit, contentDescription = null) },
                onClick = { actions.edit(msg.id); onDismiss() },
                enabled = LocalChatEnabled.current,
            )
        }
        DropdownMenuItem(
            text = { Text("Copy") },
            leadingIcon = { Icon(Icons.Filled.ContentCopy, contentDescription = null) },
            onClick = { clipboard.setText(AnnotatedString(msg.text)); onDismiss() },
            enabled = LocalChatEnabled.current,
        )
        if (actions.canDelete && isSelf) {
            DropdownMenuItem(
                text = { Text("Delete", color = MaterialTheme.colorScheme.error) },
                leadingIcon = { Icon(Icons.Filled.Delete, contentDescription = null, tint = MaterialTheme.colorScheme.error) },
                onClick = { actions.delete(msg.id); onDismiss() },
                enabled = LocalChatEnabled.current,
            )
        }
    }
}

// --- Reactions + reply quote. ---------------------------------------------------------------------------------

/** The quick-reaction row at the top of a bubble's long-press menu (the Android twin of Swift's QuickReactionMenu). */
@Composable
private fun QuickReactionRow(itemID: String, actions: DualRowActions, onDismiss: () -> Unit) {
    Row(
        modifier = Modifier.padding(horizontal = 12.dp, vertical = 4.dp),
        horizontalArrangement = Arrangement.spacedBy(8.dp),
    ) {
        quickReactions.forEach { emoji ->
            Text(
                emoji,
                fontSize = 20.sp,
                modifier = Modifier.clickable(enabled = LocalChatEnabled.current) { actions.toggleReaction(itemID, emoji); onDismiss() },
            )
        }
    }
}

@Composable
private fun ReactionChips(reactions: List<Reaction>, id: String, actions: DualRowActions) {
    FlowRow(
        horizontalArrangement = Arrangement.spacedBy(4.dp),
        verticalArrangement = Arrangement.spacedBy(4.dp),
    ) {
        reactions.forEach { reaction ->
            val bg = if (reaction.mine) {
                MaterialTheme.colorScheme.primary.copy(alpha = 0.3f)
            } else {
                MaterialTheme.colorScheme.onSurfaceVariant.copy(alpha = 0.2f)
            }
            Row(
                modifier = Modifier
                    .clip(RoundedCornerShape(50))
                    .background(bg)
                    .clickable(enabled = LocalChatEnabled.current) { actions.toggleReaction(id, reaction.emoji) }
                    .padding(horizontal = 7.dp, vertical = 3.dp),
                horizontalArrangement = Arrangement.spacedBy(3.dp),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                Text(reaction.emoji, style = MaterialTheme.typography.bodySmall)
                if (reaction.count > 1) {
                    Text(
                        reaction.count.toString(),
                        style = MaterialTheme.typography.bodySmall,
                        color = MaterialTheme.colorScheme.onSurfaceVariant,
                    )
                }
            }
        }
    }
}

@Composable
private fun ReplyQuote(ref: ReplyRef, onClick: () -> Unit) {
    Row(
        modifier = Modifier
            .clip(RoundedCornerShape(4.dp))
            .clickable(enabled = LocalChatEnabled.current) { onClick() },
        horizontalArrangement = Arrangement.spacedBy(6.dp),
    ) {
        Box(
            modifier = Modifier
                .width(3.dp)
                .height(32.dp)
                .clip(RoundedCornerShape(1.5.dp))
                .background(MaterialTheme.colorScheme.primary.copy(alpha = 0.6f)),
        )
        Column {
            ref.senderName?.takeIf { it.isNotEmpty() }?.let {
                Text(
                    it,
                    style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.primary,
                    fontWeight = FontWeight.Medium,
                )
            }
            Text(
                ref.excerpt,
                style = MaterialTheme.typography.bodySmall,
                color = MaterialTheme.colorScheme.onSurfaceVariant,
                maxLines = 2,
                overflow = TextOverflow.Ellipsis,
            )
        }
    }
}

// --- Image. ---------------------------------------------------------------------------------------------------

@Composable
private fun DualImageRow(ctx: DualRowContext, actions: DualRowActions, item: ChatItem.Image, find: RowFind = RowFind.None) {
    // A photo takes reactions and replies like a message bubble: the same badge on its corner and the same
    // quick-reaction row / Reply entry on long press, attached only when they would have an entry (as on the file
    // row). A bare picture stays a bare picture; with a caption it becomes a bubble like a message's: the picture
    // edge to edge at the top, the caption under it, one tinted background behind both. No time / delivery row
    // yet, like the file row.
    val photo = item.item
    val caption = photo.caption?.takeIf { it.isNotEmpty() }
    DualRowScaffold(
        ctx = ctx,
        actions = actions,
        reactions = if (actions.canReact && !photo.reactions.isNullOrEmpty()) {
            { ReactionChips(photo.reactions!!, photo.id, actions) }
        } else {
            null
        },
    ) {
        val frameMax = minOf(actions.maxBubbleWidth, 280.dp)
        val hasMenu = actions.canReact || actions.canReply
        var menuOpen by remember { mutableStateOf(false) }
        CloseWhenDisabled { menuOpen = false }
        Column(
            modifier = Modifier
                .widthIn(max = frameMax)
                .clip(if (caption != null) BubbleShape else RoundedCornerShape(12.dp))
                .then(if (caption != null) Modifier.background(dualBubbleColor(ctx.isSelf, actions.config)) else Modifier)
                .then(
                    if (hasMenu) {
                        Modifier.combinedClickable(enabled = LocalChatEnabled.current, onClick = {}, onLongClick = { menuOpen = true })
                    } else {
                        Modifier
                    },
                ),
        ) {
            // The alt text stays the picture's own label: the caption is its own accessible element under it.
            ChatPicture(
                photo.image, 12.dp, actions.maxBubbleWidth.value * 3f, Modifier.widthIn(max = frameMax),
                onLongClick = if (hasMenu) ({ menuOpen = true }) else null,
            )
            if (caption != null) {
                Box(modifier = Modifier.padding(horizontal = 10.dp, vertical = 7.dp)) {
                    RichText(
                        markdown = caption,
                        highlights = find.body,
                        onCurrentMatchBounds = if (find.isCurrent) actions.onCurrentMatchBounds else null,
                        remoteImages = actions.config.remoteImages.richText,
                        linksEnabled = LocalChatEnabled.current,
                        remoteImageRule = LocalChatPictures.current::remoteMode,
                        localImages = LocalChatPictures.current::mode,
                    )
                }
            }
            if (hasMenu) {
                ItemContextMenu(menuOpen, onDismiss = { menuOpen = false }, photo.id, actions)
            }
        }
    }
}

// --- File + voice. --------------------------------------------------------------------------------------------

@Composable
private fun DualFileRow(ctx: DualRowContext, actions: DualRowActions, file: ChatFile, find: RowFind = RowFind.None) {
    // Swift's DualFileRow carries no timestamp / delivery caption - only the sender label + bubble - so the
    // scaffold gets no caption slot here. A file or voice bubble takes reactions and replies like a message bubble:
    // the same badge on its corner and the same quick-reaction row / Reply entry on long press (no Edit / Delete:
    // deletion is message-only in the store), attached only when they would have an entry. The caption sent with
    // the file sits under the card in the same bubble.
    val caption = file.caption?.takeIf { it.isNotEmpty() }
    val hasMenu = actions.canReact || actions.canReply
    DualRowScaffold(
        ctx = ctx,
        actions = actions,
        reactions = if (actions.canReact && !file.reactions.isNullOrEmpty()) {
            { ReactionChips(file.reactions!!, file.id, actions) }
        } else {
            null
        },
    ) {
        var menuOpen by remember { mutableStateOf(false) }
        CloseWhenDisabled { menuOpen = false }
        Column(
            modifier = Modifier
                .widthIn(min = 180.dp)
                .clip(BubbleShape)
                .background(dualBubbleColor(ctx.isSelf, actions.config))
                .then(
                    if (hasMenu) {
                        Modifier.combinedClickable(enabled = LocalChatEnabled.current, onClick = {}, onLongClick = { menuOpen = true })
                    } else {
                        Modifier
                    },
                )
                .padding(horizontal = 10.dp, vertical = 8.dp),
            verticalArrangement = Arrangement.spacedBy(6.dp),
        ) {
            if (file.kind == ChatFile.Kind.VOICE) {
                VoiceContent(file)
            } else {
                FileContent(file, actions, find.fileName)
            }
            if (caption != null) {
                RichText(
                    markdown = caption,
                    highlights = find.body,
                    onCurrentMatchBounds = if (find.isCurrent) actions.onCurrentMatchBounds else null,
                    remoteImages = actions.config.remoteImages.richText,
                    linksEnabled = LocalChatEnabled.current,
                    remoteImageRule = LocalChatPictures.current::remoteMode,
                    localImages = LocalChatPictures.current::mode,
                )
            }
            if (hasMenu) {
                ItemContextMenu(menuOpen, onDismiss = { menuOpen = false }, file.id, actions)
            }
        }
    }
}

/** The tinted background every dual bubble shares: the local style's tint for an own bubble, gray otherwise. */
@Composable
private fun dualBubbleColor(isSelf: Boolean, config: ChatConfiguration): Color =
    if (isSelf) {
        ChatTint.color(config.style(ChatRole.LOCAL).tint).copy(alpha = 0.22f)
    } else {
        MaterialTheme.colorScheme.onSurfaceVariant.copy(alpha = 0.14f)
    }

/** The long-press menu of a photo or a file bubble: the quick reactions (when reactions are on) and Reply (when replies are). */
@Composable
private fun ItemContextMenu(expanded: Boolean, onDismiss: () -> Unit, itemID: String, actions: DualRowActions) {
    DropdownMenu(expanded = expanded, onDismissRequest = onDismiss) {
        if (actions.canReact) {
            QuickReactionRow(itemID, actions, onDismiss)
        }
        if (actions.canReply) {
            DropdownMenuItem(
                text = { Text("Reply") },
                leadingIcon = { Icon(Icons.AutoMirrored.Filled.Reply, contentDescription = null) },
                onClick = { actions.reply(itemID); onDismiss() },
                enabled = LocalChatEnabled.current,
            )
        }
    }
}

@Composable
private fun FileContent(file: ChatFile, actions: DualRowActions, nameFind: PlainFind? = null) {
    val context = LocalContext.current
    Column(verticalArrangement = Arrangement.spacedBy(4.dp)) {
        Row(horizontalArrangement = Arrangement.spacedBy(8.dp), verticalAlignment = Alignment.CenterVertically) {
            Icon(Icons.Filled.InsertDriveFile, contentDescription = null, tint = MaterialTheme.colorScheme.onSurfaceVariant)
            Column(verticalArrangement = Arrangement.spacedBy(1.dp)) {
                ChatHighlightedText(file.name, nameFind, style = MaterialTheme.typography.bodyMedium, fontWeight = FontWeight.Medium, maxLines = 1, overflow = TextOverflow.Ellipsis)
                Text(
                    transferSubtitle(context, file),
                    style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                )
            }
        }
        when (file.transferStatus) {
            FileTransferStatus.TRANSFERRING -> Row(
                horizontalArrangement = Arrangement.spacedBy(8.dp),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                LinearProgressIndicator(
                    progress = { (file.progress ?: 0.0).toFloat() },
                    modifier = Modifier.weight(1f),
                )
                IconButton(onClick = { actions.cancelTransfer(file.id) }, enabled = LocalChatEnabled.current) {
                    Icon(Icons.Filled.Cancel, contentDescription = "Cancel")
                }
            }
            FileTransferStatus.FAILED -> Row(
                modifier = Modifier.clickable(enabled = LocalChatEnabled.current) { actions.resend(file.id) },
                horizontalArrangement = Arrangement.spacedBy(4.dp),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                Icon(Icons.Filled.ErrorOutline, contentDescription = null, tint = MaterialTheme.colorScheme.error, modifier = Modifier.size(16.dp))
                Text("Transfer failed - tap to retry", style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.error)
            }
            else -> {}
        }
    }
}

/** Voice message: play / pause, a progress bar and the time. */
@Composable
private fun VoiceContent(file: ChatFile) {
    val audio = LocalChatAudio.current
    val isPlaying = audio.playingID == file.id
    Row(horizontalArrangement = Arrangement.spacedBy(10.dp), verticalAlignment = Alignment.CenterVertically) {
        IconButton(onClick = { audio.toggle(file.id, file.url) }, enabled = LocalChatEnabled.current) {
            Icon(
                if (isPlaying) Icons.Filled.Pause else Icons.Filled.PlayArrow,
                contentDescription = if (isPlaying) "Pause" else "Play",
            )
        }
        Column(verticalArrangement = Arrangement.spacedBy(3.dp)) {
            LinearProgressIndicator(
                progress = { if (isPlaying) audio.progress else 0f },
                modifier = Modifier.width(120.dp),
            )
            val label = voiceLabel(file.durationSeconds, if (isPlaying) audio.progress else 0f)
            Text(
                if (audio.failedID == file.id) "$label $MIDDLE_DOT Cannot be played" else label,
                style = MaterialTheme.typography.bodySmall,
                color = MaterialTheme.colorScheme.onSurfaceVariant,
            )
        }
    }
}

private fun voiceLabel(seconds: Int?, progress: Float): String = when {
    seconds == null -> "Voice message"
    progress > 0 -> "${durationText((progress * seconds).toInt())} / ${durationText(seconds)}"
    else -> durationText(seconds)
}

private fun transferSubtitle(context: android.content.Context, file: ChatFile): String {
    val parts = listOfNotNull(
        file.sizeBytes?.let { android.text.format.Formatter.formatShortFileSize(context, it.toLong()) },
        when (file.transferStatus) {
            FileTransferStatus.PENDING -> "Waiting..."
            FileTransferStatus.TRANSFERRING -> "${((file.progress ?: 0.0) * 100).toInt()}%"
            FileTransferStatus.CANCELLED -> "Canceled"
            else -> null
        },
    )
    return parts.joinToString(" $MIDDLE_DOT ")
}

// --- Centered captions + day separator. -----------------------------------------------------------------------

@Composable
private fun CenteredCaption(caption: String, icon: androidx.compose.ui.graphics.vector.ImageVector?, tint: Color, find: PlainFind? = null) {
    Row(
        modifier = Modifier
            .fillMaxWidth()
            .padding(vertical = 2.dp),
        horizontalArrangement = Arrangement.spacedBy(4.dp, Alignment.CenterHorizontally),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        if (icon != null) {
            Icon(icon, contentDescription = null, tint = tint, modifier = Modifier.size(20.dp))
        }
        ChatHighlightedText(caption, find, style = MaterialTheme.typography.bodySmall, color = tint, textAlign = TextAlign.Center)
    }
}

@Composable
private fun DaySeparatorRow(timestamp: Instant) {
    Row(
        modifier = Modifier
            .fillMaxWidth()
            .padding(vertical = 6.dp),
        horizontalArrangement = Arrangement.Center,
    ) {
        Text(
            LocalChatDates.current.day(timestamp),
            style = MaterialTheme.typography.bodySmall,
            color = MaterialTheme.colorScheme.onSurfaceVariant,
            modifier = Modifier
                .clip(RoundedCornerShape(50))
                .background(MaterialTheme.colorScheme.onSurfaceVariant.copy(alpha = 0.12f))
                .padding(horizontal = 10.dp, vertical = 3.dp),
        )
    }
}

// --- Agentic rows (thought fold / tool call card). -------------------------------------------------------------
//
// Ports of ThoughtRow (ChatView.swift:1046) and ToolCallRow (ChatView.swift:1354), replacing the Tier-2
// placeholders the porting plan left here. These are what make an agent session readable on a phone: without the
// fold a reasoning stream is a wall of text, and without the card a tool call is a title with no way to see what
// it actually did.

/** The reasoning fold. Collapsed by default unless the document asks for inline thoughts. */
@Composable
private fun ThoughtRow(thought: ChatMessage, initiallyExpanded: Boolean, remoteImages: RichTextRemoteImages, find: RowFind = RowFind.None, actions: DualRowActions? = null) {
    // rememberSaveable, not remember: a LazyColumn disposes rows outside its window, so a plain remember loses the
    // fold as soon as the reader scrolls past it - and loses every open fold on rotation. Keyed on the item id so a
    // recycled row never inherits another item's state.
    var expanded by rememberSaveable(thought.id) { mutableStateOf(initiallyExpanded) }
    // The current find hit is inside this fold: open it, or the reader is scrolled to a closed disclosure. Runs on
    // first composition too, for a lazy row materialized by the scroll to its hit.
    LaunchedEffect(find.isCurrent) { if (find.isCurrent) expanded = true }
    Column(
        modifier = Modifier.fillMaxWidth().padding(horizontal = 4.dp),
        verticalArrangement = Arrangement.spacedBy(4.dp),
    ) {
        Row(
            modifier = Modifier
                .fillMaxWidth()
                .clip(RoundedCornerShape(6.dp))
                .clickable(enabled = LocalChatEnabled.current) { expanded = !expanded }
                .padding(vertical = 2.dp)
                .semantics {
                    role = Role.Button
                    stateDescription = if (expanded) "Expanded" else "Collapsed"
                }
                .testTag("chat.thought.header"),
            horizontalArrangement = Arrangement.spacedBy(6.dp),
            verticalAlignment = Alignment.CenterVertically,
        ) {
            Icon(
                Icons.Filled.Psychology,
                contentDescription = null,
                tint = MaterialTheme.colorScheme.onSurfaceVariant,
                modifier = Modifier.size(18.dp),
            )
            Text(
                if (thought.isStreaming) "Thinking..." else "Thoughts",
                style = MaterialTheme.typography.bodySmall,
                color = MaterialTheme.colorScheme.onSurfaceVariant,
            )
            DisclosureChevron(expanded)
        }
        if (expanded) {
            Box(modifier = Modifier.alpha(0.75f).padding(start = 24.dp).testTag("chat.thought.body")) {
                if (thought.text.isEmpty() && thought.isStreaming) {
                    Text("...", style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
                } else {
                    RichText(
                        markdown = thought.text,
                        highlights = find.body,
                        onCurrentMatchBounds = if (find.isCurrent) actions?.onCurrentMatchBounds else null,
                        remoteImages = remoteImages,
                        linksEnabled = LocalChatEnabled.current,
                        remoteImageRule = LocalChatPictures.current::remoteMode,
                        localImages = LocalChatPictures.current::mode,
                    )
                }
            }
        }
    }
}

/**
 * One tool invocation: kind icon, title, status, and - when the call carries content, a diff, or raw input /
 * output - a fold with the detail. The card mutates in place as tool_call_update events arrive (same item id).
 *
 * The detail ALWAYS starts folded, whatever surfaces.toolCalls says: tool content is bulk material (a whole file
 * read, a long command output) and auto-expanding it floods the transcript. `compact` (surfaces.toolCalls =
 * "collapsed") additionally shrinks the card to a caption row.
 *
 * A call that a permission request is about is the exception: it unfolds, and shows its title in full and its detail at
 * length. Characters without a look of their own are shown by their number (ChatVisibleText).
 */
@Composable
private fun ToolCallRow(
    call: ToolCallModel,
    compact: Boolean,
    showsDiff: Boolean,
    remoteImages: RichTextRemoteImages,
    asked: AskedCalls,
    find: RowFind = RowFind.None,
    actions: DualRowActions? = null,
) {
    // rememberSaveable for the same reason as the thought fold: scrolling past an expanded card and back must not
    // re-collapse the output the reader was in the middle of.
    var expanded by rememberSaveable(call.id) { mutableStateOf(false) }
    val hasDetail = call.hasDetail(showsDiff)
    val limits = asked.limits(call.id)
    // Also when the detail comes after the request, and with "Show". It stays open after the answer.
    val awaitsPermission = asked.isAwaiting(call.id)
    LaunchedEffect(awaitsPermission, hasDetail, asked.showCount) { if (awaitsPermission && hasDetail) expanded = true }
    val isOpen = expanded && hasDetail
    if (awaitsPermission && isOpen) {
        DisposableEffect(asked, call.id) {
            asked.openCards.add(call.id)
            onDispose { asked.openCards.remove(call.id) }
        }
    }
    // The current find hit is in the folded detail: open the card so the reader lands on it (see ThoughtRow).
    LaunchedEffect(find.isCurrent) { if (find.isCurrent && hasDetail && find.body?.currentRange != null) expanded = true }

    val body: @Composable () -> Unit = {
        Column(
            modifier = Modifier.fillMaxWidth(),
            verticalArrangement = Arrangement.spacedBy(6.dp),
        ) {
            Row(
                modifier = Modifier
                    .fillMaxWidth()
                    .then(
                        if (hasDetail) {
                            Modifier
                                .clickable(enabled = LocalChatEnabled.current) { expanded = !expanded }
                                .semantics {
                                    role = Role.Button
                                    stateDescription = if (expanded) "Expanded" else "Collapsed"
                                }
                        } else {
                            Modifier
                        },
                    )
                    .testTag("chat.toolCall.header"),
                horizontalArrangement = Arrangement.spacedBy(6.dp),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                Icon(
                    ChatIcons.forToolKind(call.kind),
                    contentDescription = null,
                    tint = MaterialTheme.colorScheme.onSurfaceVariant,
                    modifier = Modifier.size(18.dp),
                )
                ChatHighlightedText(
                    ChatVisibleText.visible(call.title),
                    find.title,
                    style = if (compact) MaterialTheme.typography.bodySmall else MaterialTheme.typography.bodyMedium,
                    color = if (compact) MaterialTheme.colorScheme.onSurfaceVariant else MaterialTheme.colorScheme.onSurface,
                    maxLines = if (limits == ToolDetailLimits.ASKED) Int.MAX_VALUE else if (compact) 1 else 2,
                    overflow = TextOverflow.Ellipsis,
                    // The one weighted child, so a long title ellipsizes instead of squeezing the status out of
                    // the row, and the status pins to the trailing edge (Swift's Spacer(minLength: 8)).
                    modifier = Modifier.weight(1f),
                )
                if (hasDetail) {
                    DisclosureChevron(expanded)
                }
                ToolStatusIndicator(call.status)
            }
            if (isOpen) {
                ToolCallDetail(call, showsDiff, limits, remoteImages, find, actions)
            }
        }
    }

    if (compact) {
        Box(modifier = Modifier.fillMaxWidth().padding(horizontal = 4.dp)) { body() }
    } else {
        Box(
            modifier = Modifier
                .fillMaxWidth()
                .clip(RoundedCornerShape(10.dp))
                .background(MaterialTheme.colorScheme.onSurfaceVariant.copy(alpha = 0.08f))
                .border(1.dp, MaterialTheme.colorScheme.onSurfaceVariant.copy(alpha = 0.15f), RoundedCornerShape(10.dp))
                .padding(10.dp),
        ) {
            body()
        }
    }
}

@Composable
private fun ToolCallDetail(
    call: ToolCallModel,
    showsDiff: Boolean,
    limits: ToolDetailLimits,
    remoteImages: RichTextRemoteImages,
    find: RowFind = RowFind.None,
    actions: DualRowActions? = null,
) {
    fun shown(text: String) = ChatVisibleText.visible(ToolDetailText.capped(text, limits.text))

    Column(
        modifier = Modifier.fillMaxWidth().testTag("chat.toolCall.detail"),
        verticalArrangement = Arrangement.spacedBy(6.dp),
    ) {
        val content = ToolDetailText.body(call)
        if (content.isNotEmpty()) {
            RichText(
                document = remember(content, limits) { ChatVisibleText.document(ToolDetailText.capped(content, limits.text)) },
                highlights = find.body,
                onCurrentMatchBounds = if (find.isCurrent) actions?.onCurrentMatchBounds else null,
                remoteImages = remoteImages,
                linksEnabled = LocalChatEnabled.current,
                remoteImageRule = LocalChatPictures.current::remoteMode,
                localImages = LocalChatPictures.current::mode,
            )
        }
        val diff = call.diff
        if (showsDiff && diff != null) {
            Text(
                ChatVisibleText.visible(diff.path),
                style = MaterialTheme.typography.bodySmall.copy(fontFamily = FontFamily.Monospace),
                color = MaterialTheme.colorScheme.onSurfaceVariant,
            )
            DiffView(
                oldText = remember(diff) { ChatVisibleText.visible(diff.oldText ?: "") },
                newText = remember(diff) { ChatVisibleText.visible(diff.newText) },
                maxRenderedLines = limits.diffLines,
            )
        }
        call.rawInput?.let { LabeledCode("Input", shown(it)) }
        call.rawOutput?.let { LabeledCode("Output", shown(it)) }
    }
}

@Composable
private fun LabeledCode(title: String, text: String) {
    Text(
        title,
        style = MaterialTheme.typography.labelSmall,
        color = MaterialTheme.colorScheme.onSurfaceVariant,
    )
    CodeBlock(text)
}

@Composable
private fun CodeBlock(text: String) {
    // Selectable: tool output the reader cannot copy off a phone is materially less useful, and the Swift twin
    // enables text selection on the same block.
    SelectionContainer {
        Text(
            text,
            style = MaterialTheme.typography.bodySmall.copy(fontFamily = FontFamily.Monospace),
            color = MaterialTheme.colorScheme.onSurface,
            modifier = Modifier
                .fillMaxWidth()
                .clip(RoundedCornerShape(6.dp))
                .background(MaterialTheme.colorScheme.onSurfaceVariant.copy(alpha = 0.08f))
                .padding(6.dp),
        )
    }
}

@Composable
internal fun DisclosureChevron(expanded: Boolean) {
    // The mirrored arrow points left in right-to-left text, so it reaches "down" by turning the other way.
    val quarterTurn = if (LocalLayoutDirection.current == LayoutDirection.Rtl) -90f else 90f
    val rotation by animateFloatAsState(if (expanded) quarterTurn else 0f, label = "disclosure")
    Icon(
        Icons.AutoMirrored.Filled.KeyboardArrowRight,
        contentDescription = null,
        tint = MaterialTheme.colorScheme.onSurfaceVariant,
        modifier = Modifier.size(16.dp).rotate(rotation),
    )
}

@Composable
private fun ToolStatusIndicator(status: ToolCallModel.Status) {
    when (status) {
        ToolCallModel.Status.IN_PROGRESS ->
            CircularProgressIndicator(modifier = Modifier.size(14.dp), strokeWidth = 2.dp)
        ToolCallModel.Status.COMPLETED -> Icon(
            ChatIcons.forToolStatus(status),
            contentDescription = "Completed",
            tint = Color(0xFF16A34A),
            modifier = Modifier.size(16.dp),
        )
        ToolCallModel.Status.FAILED -> Icon(
            ChatIcons.forToolStatus(status),
            contentDescription = "Failed",
            tint = MaterialTheme.colorScheme.error,
            modifier = Modifier.size(16.dp),
        )
        ToolCallModel.Status.PENDING -> Icon(
            ChatIcons.forToolStatus(status),
            contentDescription = "Pending",
            tint = MaterialTheme.colorScheme.onSurfaceVariant,
            modifier = Modifier.size(16.dp),
        )
    }
}

// --- Avatar. --------------------------------------------------------------------------------------------------

@Composable
internal fun AvatarView(name: String?, url: String?, size: androidx.compose.ui.unit.Dp) {
    // The picture follows `remoteAvatars`, not the rule for the pictures of a message: nobody would tap so small a thing.
    if (!url.isNullOrEmpty() && LocalChatPictures.current.showsAvatar(url, ImageStore.shared(LocalContext.current))) {
        CachedImage(
            url = url,
            modifier = Modifier.size(size).clip(CircleShape),
            cornerRadius = size / 2,
            contentMode = ContentMode.Fill,
            contentDescription = name,
        )
        return
    }
    Box(
        modifier = Modifier
            .size(size)
            .clip(CircleShape)
            .background(discColor(name ?: "")),
        contentAlignment = Alignment.Center,
    ) {
        Text(
            initials(name),
            color = Color.White,
            style = MaterialTheme.typography.labelSmall,
        )
    }
}

private fun initials(name: String?): String {
    val parts = name?.trim()?.split(Regex("\\s+"))?.filter { it.isNotEmpty() }.orEmpty()
    if (parts.isEmpty()) return "?"
    return parts.take(2).joinToString("") { it.first().uppercaseChar().toString() }
}

private val avatarPalette = listOf(
    Color(0xFF3B82F6), Color(0xFF22C55E), Color(0xFFF97316), Color(0xFF8B5CF6),
    Color(0xFFEC4899), Color(0xFF14B8A6), Color(0xFF6366F1), Color(0xFFEF4444),
)

private fun discColor(seed: String): Color {
    var hash = 5381L
    for (c in seed) {
        hash = ((hash shl 5) + hash) + c.code
    }
    val index = (Math.floorMod(hash, avatarPalette.size.toLong())).toInt()
    return avatarPalette[index]
}
