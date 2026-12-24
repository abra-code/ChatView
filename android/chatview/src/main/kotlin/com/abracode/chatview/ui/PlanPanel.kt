package com.abracode.chatview.ui

// Port of PlanPanel in Sources/ChatView/ChatView.swift: the agent's task list, fixed above the transcript.

import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.CheckCircle
import androidx.compose.material.icons.filled.Checklist
import androidx.compose.material.icons.outlined.Circle
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.layout.layout
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.role
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.stateDescription
import androidx.compose.ui.text.style.TextDecoration
import androidx.compose.ui.unit.Constraints
import androidx.compose.ui.unit.dp
import com.abracode.chatview.PlanEntry

/** The most of the chat's height the panel takes. A longer plan scrolls inside it. */
private const val MAX_HEIGHT_FRACTION = 0.4f

/**
 * The agent sends its whole plan again as it works, so the rows change in place. The header counts the completed
 * steps, which is what a folded panel shows.
 */
@Composable
internal fun PlanPanel(entries: List<PlanEntry>, initiallyExpanded: Boolean) {
    var expanded by rememberSaveable { mutableStateOf(initiallyExpanded) }
    val color = MaterialTheme.colorScheme.onSurfaceVariant
    Column(modifier = Modifier.fillMaxWidth().limitHeight(MAX_HEIGHT_FRACTION).testTag("chat.plan")) {
        Row(
            modifier = Modifier
                .fillMaxWidth()
                .clickable(enabled = LocalChatEnabled.current) { expanded = !expanded }
                .semantics {
                    role = Role.Button
                    stateDescription = if (expanded) "Expanded" else "Collapsed"
                }
                .testTag("chat.plan.header")
                .padding(horizontal = 12.dp, vertical = 6.dp),
            horizontalArrangement = Arrangement.spacedBy(6.dp),
            verticalAlignment = Alignment.CenterVertically,
        ) {
            Icon(Icons.Filled.Checklist, contentDescription = null, tint = color, modifier = Modifier.size(18.dp))
            Text(
                "Plan (${entries.count { it.status == PlanEntry.Status.COMPLETED }}/${entries.size})",
                style = MaterialTheme.typography.bodySmall,
                color = color,
            )
            DisclosureChevron(expanded)
        }
        if (expanded) {
            Column(
                modifier = Modifier
                    .fillMaxWidth()
                    .weight(1f, fill = false)
                    .verticalScroll(rememberScrollState())
                    .testTag("chat.plan.entries")
                    .padding(start = 12.dp, end = 12.dp, bottom = 6.dp),
                verticalArrangement = Arrangement.spacedBy(4.dp),
            ) {
                entries.forEach { PlanEntryRow(it) }
            }
        }
    }
}

@Composable
private fun PlanEntryRow(entry: PlanEntry) {
    val isCompleted = entry.status == PlanEntry.Status.COMPLETED
    Row(
        // A screen reader hears the step and its status together; the icon alone would say nothing.
        modifier = Modifier.fillMaxWidth().semantics(mergeDescendants = true) {
            stateDescription = when (entry.status) {
                PlanEntry.Status.PENDING -> "Pending"
                PlanEntry.Status.IN_PROGRESS -> "In progress"
                PlanEntry.Status.COMPLETED -> "Completed"
            }
        },
        horizontalArrangement = Arrangement.spacedBy(6.dp),
    ) {
        PlanStatusIcon(entry.status)
        Text(
            entry.content,
            style = MaterialTheme.typography.bodySmall,
            color = if (isCompleted) MaterialTheme.colorScheme.onSurfaceVariant else MaterialTheme.colorScheme.onSurface,
            textDecoration = if (isCompleted) TextDecoration.LineThrough else null,
        )
    }
}

/** As large as the text and centered on its first line, at any font scale. */
@Composable
private fun PlanStatusIcon(status: PlanEntry.Status) {
    val style = MaterialTheme.typography.bodySmall
    val size = with(LocalDensity.current) { style.fontSize.toDp() }
    val lineHeight = with(LocalDensity.current) { style.lineHeight.toDp() }
    Box(modifier = Modifier.width(size).height(lineHeight).clearAndSetSemantics { }, contentAlignment = Alignment.Center) {
        when (status) {
            PlanEntry.Status.PENDING -> Icon(
                Icons.Outlined.Circle,
                contentDescription = null,
                tint = MaterialTheme.colorScheme.onSurfaceVariant,
                modifier = Modifier.size(size),
            )
            PlanEntry.Status.IN_PROGRESS -> CircularProgressIndicator(modifier = Modifier.size(size), strokeWidth = 2.dp)
            PlanEntry.Status.COMPLETED -> Icon(
                Icons.Filled.CheckCircle,
                contentDescription = null,
                tint = Color(0xFF16A34A),   // the green of a completed tool call
                modifier = Modifier.size(size),
            )
        }
    }
}

/** Limits the height to [fraction] of what the parent offers. */
private fun Modifier.limitHeight(fraction: Float) = layout { measurable, constraints ->
    val maxHeight = if (constraints.hasBoundedHeight) (constraints.maxHeight * fraction).toInt() else Constraints.Infinity
    val placeable = measurable.measure(constraints.copy(minHeight = 0, maxHeight = maxHeight))
    layout(placeable.width, placeable.height) { placeable.place(0, 0) }
}
