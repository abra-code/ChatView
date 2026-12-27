package com.abracode.chatview.ui

// Port of SessionEventRow and DigestBody in Sources/ChatView/ChatView.swift: the line across a single-alignment
// transcript where the session changed. Dual alignment draws the same words as a centered caption.

import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.layout.layout
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.role
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.stateDescription
import androidx.compose.ui.semantics.text
import androidx.compose.ui.text.AnnotatedString
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import com.abracode.chatview.SessionDigest
import com.abracode.chatview.SessionEvent

private val RuleSpacing = 10.dp
private val MinRuleWidth = 24.dp

/**
 * What happened to the session, over when, between two lines. With a digest the row opens to show what the model was
 * given in place of the earlier messages, so the reader can notice what the summary missed. It starts closed.
 */
@Composable
internal fun SessionEventRow(event: SessionEvent, find: PlainFind?) {
    val lines = displayedSessionEventLines(event, LocalChatDates.current)
    val digest = event.digest?.takeUnless { it.isEmpty }
    if (digest == null) {
        CaptionBetweenRules(lines, find, Modifier.fillMaxWidth().padding(vertical = 6.dp))
        return
    }
    // Saveable and keyed by id for the reason ThoughtRow gives: the list disposes rows that scroll away.
    var expanded by rememberSaveable(event.id) { mutableStateOf(false) }
    Column(modifier = Modifier.fillMaxWidth()) {
        Row(
            modifier = Modifier
                .fillMaxWidth()
                .clickable(enabled = LocalChatEnabled.current) { expanded = !expanded }
                .semantics {
                    role = Role.Button
                    stateDescription = if (expanded) "Expanded" else "Collapsed"
                }
                .testTag("chat.sessionEvent.header")
                .padding(vertical = 6.dp),
            verticalAlignment = Alignment.CenterVertically,
        ) {
            CaptionBetweenRules(lines, find, Modifier.weight(1f))
            DisclosureChevron(expanded)
        }
        if (expanded) {
            DigestBody(digest)
        }
    }
}

/**
 * The caption takes the width it needs and the rules share the rest. A long model name wraps before it leaves a rule
 * shorter than [MinRuleWidth]; without a rule the row would not look like a boundary.
 */
@Composable
private fun CaptionBetweenRules(lines: SessionEventLines, find: PlainFind?, modifier: Modifier) {
    val color = MaterialTheme.colorScheme.onSurfaceVariant
    Row(modifier = modifier, verticalAlignment = Alignment.CenterVertically) {
        HorizontalDivider(modifier = Modifier.weight(1f))
        Column(
            modifier = Modifier
                .layout { measurable, constraints ->
                    val reserved = (MinRuleWidth * 2).roundToPx()
                    val placeable = measurable.measure(
                        constraints.copy(minWidth = 0, maxWidth = (constraints.maxWidth - reserved).coerceAtLeast(0)),
                    )
                    layout(placeable.width, placeable.height) { placeable.place(0, 0) }
                }
                .padding(horizontal = RuleSpacing)
                // One sentence for a screen reader, not two texts.
                .clearAndSetSemantics { text = AnnotatedString(lines.joined) },
            horizontalAlignment = Alignment.CenterHorizontally,
        ) {
            ChatHighlightedText(lines.headline, find, style = MaterialTheme.typography.bodySmall, color = color, textAlign = TextAlign.Center)
            if (lines.timestamp != null) {
                Text(
                    lines.timestamp,
                    style = MaterialTheme.typography.labelSmall,
                    fontWeight = FontWeight.Normal,
                    color = color,
                    textAlign = TextAlign.Center,
                )
            }
        }
        HorizontalDivider(modifier = Modifier.weight(1f))
    }
}

/** The digest in sections, so that a reader who looks for what is missing can tell a decision from an open question. */
@Composable
private fun DigestBody(digest: SessionDigest) {
    Column(
        modifier = Modifier.fillMaxWidth().padding(start = 4.dp, top = 4.dp, bottom = 6.dp).testTag("chat.sessionEvent.digest"),
        verticalArrangement = Arrangement.spacedBy(8.dp),
    ) {
        DigestSection("Working on", listOfNotNull(digest.unresolvedIntent?.takeIf { it.isNotEmpty() }))
        DigestSection("Established", digest.establishedFacts)
        DigestSection("Decisions", digest.decisions)
        DigestSection("Open threads", digest.openThreads)
        DigestSection("Preferences", digest.userPreferences)
    }
}

@Composable
private fun DigestSection(title: String, entries: List<String>) {
    if (entries.isEmpty()) {
        return
    }
    val color = MaterialTheme.colorScheme.onSurfaceVariant
    Column(verticalArrangement = Arrangement.spacedBy(2.dp)) {
        Text(title, style = MaterialTheme.typography.labelSmall, fontWeight = FontWeight.SemiBold, color = color)
        entries.forEach { Text("- $it", style = MaterialTheme.typography.bodySmall, color = color) }
    }
}
