package com.abracode.chatview.ui

// Port of SessionStatusBar in Sources/ChatView/ChatView.swift: the line under the composer, with the session's options
// (model, mode), its usage, and whether the agent remembers the conversation shown.

import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.ArrowDropDown
import androidx.compose.material.icons.filled.Check
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.selected
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.stateDescription
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import com.abracode.chatview.ChatContextState
import com.abracode.chatview.SessionConfigOption
import com.abracode.chatview.UsageInfo
import java.math.BigDecimal
import java.math.RoundingMode

/**
 * The options at the start, the usage and the context at the end. What does not fit goes on a line below, as a phone is
 * often too narrow for all of it.
 */
@Composable
internal fun StatusLine(
    usage: UsageInfo?,
    options: List<SessionConfigOption>,
    contextState: ChatContextState?,
    select: (optionID: String, value: String) -> Unit,
) {
    FlowRow(
        modifier = Modifier.fillMaxWidth().testTag("chat.statusLine").padding(horizontal = 12.dp, vertical = 6.dp),
        horizontalArrangement = Arrangement.SpaceBetween,
        verticalArrangement = Arrangement.spacedBy(4.dp),
    ) {
        StatusGroup {
            options.forEach { option -> key(option.id) { OptionEntry(option) { select(option.id, it) } } }
        }
        StatusGroup {
            // Digits of one width, so that the line does not move as they change.
            if (usage != null) StatusText(usageText(usage), style = statusStyle().copy(fontFeatureSettings = "tnum"))
            if (contextState != null) ContextIndicator(contextState)
        }
    }
}

@Composable
private fun StatusGroup(content: @Composable () -> Unit) {
    FlowRow(
        horizontalArrangement = Arrangement.spacedBy(12.dp),
        verticalArrangement = Arrangement.spacedBy(4.dp),
        itemVerticalAlignment = Alignment.CenterVertically,
    ) { content() }
}

@Composable
private fun statusStyle() = MaterialTheme.typography.labelSmall

@Composable
private fun StatusText(text: String, modifier: Modifier = Modifier, style: TextStyle = statusStyle()) {
    Text(
        text,
        modifier = modifier,
        style = style,
        color = MaterialTheme.colorScheme.onSurfaceVariant,
        maxLines = 1,
        overflow = TextOverflow.MiddleEllipsis,
    )
}

/**
 * A menu when there is a choice. The line changes only when the transport confirms the new value, so a change that fails
 * has nothing to take back.
 */
@Composable
private fun OptionEntry(option: SessionConfigOption, select: (String) -> Unit) {
    val text = "${option.name}: ${option.currentChoiceName ?: option.currentValue}"
    if (option.options.size < 2) {
        StatusText(text)
        return
    }
    var isOpen by remember { mutableStateOf(false) }
    CloseWhenDisabled { isOpen = false }
    Box {
        Row(
            modifier = Modifier
                .clickable(enabled = LocalChatEnabled.current, role = Role.DropdownList) { isOpen = true }
                .testTag("chat.statusLine.option.${option.id}"),
            verticalAlignment = Alignment.CenterVertically,
        ) {
            StatusText(text, Modifier.weight(1f, fill = false))
            Icon(
                Icons.Filled.ArrowDropDown,
                contentDescription = null,
                tint = MaterialTheme.colorScheme.onSurfaceVariant,
                modifier = Modifier.size(16.dp),
            )
        }
        DropdownMenu(expanded = isOpen, onDismissRequest = { isOpen = false }) {
            option.options.forEach { choice ->
                val isCurrent = choice.value == option.currentValue
                DropdownMenuItem(
                    text = { Text(choice.name) },
                    onClick = {
                        isOpen = false
                        select(choice.value)
                    },
                    modifier = Modifier.semantics { selected = isCurrent },
                    enabled = LocalChatEnabled.current,
                    leadingIcon = { if (isCurrent) Icon(Icons.Filled.Check, contentDescription = null) },
                )
            }
        }
    }
}

@Composable
private fun ContextIndicator(state: ChatContextState) {
    val (label, meaning, color) = when (state) {
        ChatContextState.SYNCED ->
            Triple("Context loaded", "The model remembers the conversation shown.", Color(0xFF16A34A))
        ChatContextState.PENDING -> Triple(
            "Context on next message",
            "The conversation shown will load into the model with your next message.",
            Color(0xFFF97316),
        )
        ChatContextState.FRESH -> Triple(
            "Fresh context",
            "The transcript is shown for reference; the model starts with a fresh context.",
            MaterialTheme.colorScheme.onSurfaceVariant,
        )
    }
    Row(
        modifier = Modifier.semantics(mergeDescendants = true) { stateDescription = meaning },
        horizontalArrangement = Arrangement.spacedBy(4.dp),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        Box(Modifier.size(7.dp).background(color, CircleShape))
        StatusText(label)
    }
}

/** As in "2.4k / 200.0k tokens", with the cost when there is one. The numbers look the same in every language. */
internal fun usageText(usage: UsageInfo): String {
    val size = usage.size
    val tokens = if (size != null && size > 0) "${compact(usage.used)} / ${compact(size)} tokens" else "${compact(usage.used)} tokens"
    val amount = usage.costAmount
    if (amount == null || !amount.isFinite() || amount <= 0) {
        return tokens
    }
    val rounded = decimal(amount, 4)
    val cost = if (usage.costCurrency == "USD") "$$rounded" else "$rounded ${usage.costCurrency ?: ""}".trim()
    return "$tokens $MIDDLE_DOT $cost"
}

private fun compact(value: Int): String = if (value >= 1000) "${decimal(value / 1000.0, 1)}k" else "$value"

/** Rounds the exact value, as Swift does. String.format rounds the shortest text of it, which can differ. */
private fun decimal(value: Double, digits: Int): String =
    BigDecimal(value).setScale(digits, RoundingMode.HALF_EVEN).toPlainString()
