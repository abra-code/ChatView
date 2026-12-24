@file:OptIn(ExperimentalLayoutApi::class, ExperimentalComposeUiApi::class)

package com.abracode.chatview.ui

// Port of Sources/ChatView/ChatPermissionCard.swift. The question of an agent that waits for a permission, pinned
// between the transcript and the composer: the oldest request, with one button per option the agent offers. While it is
// up the composer's input is paused (Composer.kt) and Stop stays live, so a hung turn can still be stopped. A request
// that is settled elsewhere (another device answered, or it timed out) goes through ChatEvent.PermissionResolved.
//
// The card is made not to be answered by accident, or without knowing what it is about:
//   - It says so when what would be allowed is not all to be seen: cut, folded, scrolled away, or not there at all.
//   - The options do nothing in the first moment, nor when the call has just changed or the user has just come back to the
//     app or its window, nor while another window has the focus. A double tap would allow the next request too, and a tap
//     meant for something else would land on a card that has just come in under the finger.
//   - The options take no focus in that time, so that a keyboard or a D-pad does not come to one by itself, and the card of
//     the next request is another node.
//   - The options do nothing under the window of another app.

import android.view.MotionEvent
import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.LocalIndication
import androidx.compose.foundation.ScrollState
import androidx.compose.foundation.background
import androidx.compose.foundation.focusable
import androidx.compose.foundation.indication
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ExperimentalLayoutApi
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Lock
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.runtime.withFrameNanos
import androidx.compose.ui.Alignment
import androidx.compose.ui.ExperimentalComposeUiApi
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.focusProperties
import androidx.compose.ui.input.pointer.pointerInteropFilter
import androidx.compose.ui.platform.LocalWindowInfo
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.semantics.onClick
import androidx.compose.ui.semantics.paneTitle
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import androidx.lifecycle.compose.LocalLifecycleOwner
import com.abracode.chatview.AskedPermission
import com.abracode.chatview.ChatPermissionText
import com.abracode.chatview.ChatVisibleText
import com.abracode.chatview.PermissionRequest
import com.abracode.chatview.action
import kotlinx.coroutines.delay

/** How long the options do nothing. */
internal const val PERMISSION_SETTLING_MILLIS = 600L

/**
 * The card for [asked]. [shownCall] is what there is to see of the call, and [show] brings it into view. [respond] gets
 * the id of the chosen option, or null when the agent offered none. The question and the options may each be
 * [maxPartHeight] high.
 */
@Composable
internal fun PermissionCard(
    asked: AskedPermission,
    shownCall: ChatPermissionText.Call?,
    maxPartHeight: Dp,
    show: () -> Unit,
    modifier: Modifier = Modifier,
    respond: (String?) -> Unit,
) {
    var settled by remember { mutableStateOf<AskedPermission?>(null) }
    var returns by remember { mutableIntStateOf(0) }
    val lifecycle = LocalLifecycleOwner.current.lifecycle
    DisposableEffect(lifecycle) {
        val observer = LifecycleEventObserver { _, event ->
            if (event == Lifecycle.Event.ON_RESUME || event == Lifecycle.Event.ON_PAUSE) {
                settled = null
                returns += 1
            }
        }
        lifecycle.addObserver(observer)
        onDispose { lifecycle.removeObserver(observer) }
    }
    // Another window can have been over the card without a pause: a dialog, or the notifications.
    val isWindowFocused = LocalWindowInfo.current.isWindowFocused
    LaunchedEffect(asked, returns, isWindowFocused) {
        settled = null
        // Nor while the focus is in another window, such as the other half of a split screen: the tap that brings it back
        // goes down before the window has the focus, and can be up before the card is drawn anew.
        if (!isWindowFocused) return@LaunchedEffect
        withFrameNanos { }   // the frame after the one that shows the card
        delay(PERMISSION_SETTLING_MILLIS)   // on a clock that no change of the date moves
        settled = asked
    }
    val isSettled = settled == asked
    val answer: (String?) -> Unit = { if (settled == asked) respond(it) }

    val request = asked.request
    val title = ChatVisibleText.visible(request.title)
    val question = rememberScrollState()
    val options = rememberScrollState()
    var isCovered by remember { mutableStateOf(false) }
    val notice = listOf(
        if (isCovered) "Another app is drawn over the options, which do nothing until it is gone." else "",
        ChatPermissionText.notice(isQuestionCut = question.isCut, areOptionsCut = options.isCut, call = shownCall),
    ).filter { it.isNotEmpty() }.joinToString(" ")

    Column(
        modifier = modifier
            .fillMaxWidth()
            .testTag("chat.permissionCard")
            // A screen reader says the title of a pane that appears. The composer has just gone inert.
            .semantics { paneTitle = "Permission: $title" },
    ) {
        HorizontalDivider()
        Column(
            modifier = Modifier
                .fillMaxWidth()
                .background(MaterialTheme.colorScheme.onSurfaceVariant.copy(alpha = 0.08f))
                .padding(12.dp),
            verticalArrangement = Arrangement.spacedBy(8.dp),
        ) {
            BoundedHeight(question, maxPartHeight, Modifier.testTag("chat.permissionCard.question"), takesFocus = true) {
                Row(
                    horizontalArrangement = Arrangement.spacedBy(6.dp),
                    verticalAlignment = if (question.isCut) Alignment.Top else Alignment.CenterVertically,
                ) {
                    Icon(
                        Icons.Filled.Lock,
                        contentDescription = null,
                        tint = MaterialTheme.colorScheme.onSurface,
                        modifier = Modifier.size(18.dp),
                    )
                    Text(
                        title,
                        style = MaterialTheme.typography.bodyMedium,
                        color = MaterialTheme.colorScheme.onSurface,
                        modifier = Modifier.testTag("chat.permissionCard.title"),
                    )
                }
            }
            if (notice.isNotEmpty()) {
                Row(horizontalArrangement = Arrangement.spacedBy(8.dp), verticalAlignment = Alignment.CenterVertically) {
                    Text(
                        notice,
                        style = MaterialTheme.typography.bodySmall,
                        color = MaterialTheme.colorScheme.onSurfaceVariant,
                        modifier = Modifier.weight(1f, fill = false).testTag("chat.permissionCard.notice"),
                    )
                    if (shownCall?.canBeShown == true) {
                        TextButton(onClick = show, enabled = LocalChatEnabled.current, modifier = Modifier.testTag("chat.permissionCard.show")) { Text("Show") }
                    }
                }
            }
            BoundedHeight(
                options,
                maxPartHeight,
                // What View.filterTouchesWhenObscured does, for the options only.
                Modifier.testTag("chat.permissionCard.options").pointerInteropFilter { event ->
                    isCovered = event.flags and MotionEvent.FLAG_WINDOW_IS_OBSCURED != 0
                    isCovered
                },
            ) {
                FlowRow(
                    modifier = Modifier.fillMaxWidth(),
                    horizontalArrangement = Arrangement.spacedBy(8.dp),
                    verticalArrangement = Arrangement.spacedBy(4.dp),
                ) {
                    request.options.zip(ChatPermissionText.labels(request.options)) { option, label ->
                        OptionButton(option, label, isSettled) { answer(option.id) }
                    }
                    if (request.options.isEmpty()) {
                        // Without a button nothing could be pressed, and the composer would stay paused. No option is
                        // the "cancelled" outcome of the protocol.
                        OutlinedButton(
                            onClick = { answer(null) },
                            enabled = LocalChatEnabled.current,
                            modifier = Modifier
                                .focusProperties { canFocus = isSettled }
                                .testTag("chat.permissionCard.option.dismiss"),
                        ) {
                            Text("Dismiss")
                        }
                    }
                }
            }
        }
    }
}

@Composable
private fun OptionButton(option: PermissionRequest.Option, label: String, takesFocus: Boolean, onClick: () -> Unit) {
    val modifier = Modifier
        .focusProperties { canFocus = takesFocus }
        .testTag("chat.permissionCard.option.${option.id}")
        // "Double-tap to ...". The action itself is that of the button.
        .semantics { onClick(label = option.kind.action, action = null) }
    // Looks like Material's own shape with one line, and does not turn into an oval with more.
    val shape = RoundedCornerShape(20.dp)
    val isEnabled = LocalChatEnabled.current
    if (option.kind.allows) {
        Button(onClick = onClick, enabled = isEnabled, shape = shape, modifier = modifier) { Text(label) }
    } else {
        OutlinedButton(
            onClick = onClick,
            enabled = isEnabled,
            shape = shape,
            colors = ButtonDefaults.outlinedButtonColors(contentColor = MaterialTheme.colorScheme.error),
            border = BorderStroke(1.dp, MaterialTheme.colorScheme.error.copy(alpha = if (isEnabled) 1f else 0.12f)),
            modifier = modifier,
        ) {
            Text(label)
        }
    }
}

/** As high as its content, and no higher than [limit]: then the content scrolls, and [ScrollState.isCut] says so. */
@Composable
private fun BoundedHeight(
    state: ScrollState,
    limit: Dp,
    modifier: Modifier = Modifier,
    takesFocus: Boolean = false,
    content: @Composable () -> Unit,
) {
    val interactions = remember { MutableInteractionSource() }
    Box(
        modifier
            .heightIn(max = limit)
            .indication(interactions, LocalIndication.current)
            .verticalScroll(state)
            // For Page Down, which goes to what has the focus.
            .then(if (takesFocus) Modifier.focusable(state.isCut, interactions) else Modifier),
    ) {
        content()
    }
}

/** Whether there is more than is in view. The value is Int.MAX_VALUE before the content has been measured. */
private val ScrollState.isCut: Boolean get() = maxValue in 1 until Int.MAX_VALUE
