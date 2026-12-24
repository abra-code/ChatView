package com.abracode.chatview

// Ports of the two pure text helpers from Sources/ChatView/ChatView.swift: SlashCommandMenu for the composer's menu
// of commands, and ToolDetailText for the detail of a tool card.

/**
 * The slash-command menu's matcher: while the draft starts with "/" and the token after it has no whitespace, list
 * every command whose name has that prefix (case-insensitive). "/" alone lists everything; a trailing space closes
 * the menu (the user is typing arguments).
 */
object SlashCommandMenu {
    fun matches(draft: String, commands: List<SlashCommand>): List<SlashCommand> {
        if (commands.isEmpty() || !draft.startsWith("/")) {
            return emptyList()
        }
        val token = draft.drop(1)
        if (token.any { it.isWhitespace() }) {
            return emptyList()
        }
        val prefix = token.lowercase()
        return commands.filter { it.name.lowercase().startsWith(prefix) }
    }
}

/**
 * Caps bulk tool-detail text so a whole-file read or a long command output does not render in full (which would make
 * the transcript layout crawl). Short text passes through; over the cap, it is truncated with a note.
 */
object ToolDetailText {
    const val cap = 4000

    /**
     * The Markdown body a card shows. Empty when it only repeats the raw output: agents often send a command's output as
     * both, and as Markdown the "#" comments of a script become headings and its lines run together.
     */
    fun body(call: ToolCallModel): String = if (call.contentText == call.rawOutput) "" else call.contentText

    fun capped(text: String, limit: Int = cap): String {
        if (text.length <= limit) {
            return text
        }
        // Back off one unit rather than splitting a surrogate pair, which would render as a replacement glyph. The
        // Swift twin counts grapheme clusters and cannot hit this at all.
        val end = if (text[limit - 1].isHighSurrogate()) limit - 1 else limit
        // U+2026 (horizontal ellipsis), built from its code point to keep this source ASCII-only.
        val ellipsis = String(Character.toChars(0x2026))
        return text.take(end) + "\n$ellipsis (truncated, ${text.length - end} more characters)"
    }
}
