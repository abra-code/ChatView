package com.abracode.chatview

import com.abracode.diffview.DiffComputer
import com.abracode.diffview.DiffPresentation
import com.abracode.richtext.markdown.RichTextMarkdownParser
import com.abracode.richtext.model.RichTextBlock
import com.abracode.richtext.model.RichTextDocument
import com.abracode.richtext.model.RichTextInline

// Port of Sources/ChatView/ChatPermissionText.swift.
//
// What a permission request says, and whether all of it is said. The question, the names of the options and the call
// are the agent's words, so nothing in them may hide: a character without a look of its own is shown by its number, two
// options that read the same are told apart, and the card tells what is not to be seen. Pure functions, no views.

// MARK: - Characters without a look of their own

internal object ChatVisibleText {
    /**
     * A text in which the reader sees every character, with "<U+202E>" for one that has no look of its own. A command or a
     * path could look like another one with them, and the user is asked whether it may run.
     */
    fun visible(text: String): String {
        var index = 0
        while (index < text.length) {
            val codePoint = text.codePointAt(index)
            if (isUnseen(codePoint)) break
            index += Character.charCount(codePoint)
        }
        if (index == text.length) return text

        val out = StringBuilder()
        index = 0
        while (index < text.length) {
            val codePoint = text.codePointAt(index)
            val flagEnd = flagEnd(text, index)
            if (codePoint == '\r'.code && text.getOrNull(index + 1) == '\n') {
                out.append("\r\n")
                index += 2
            } else if (flagEnd != null) {
                out.append(text, index, flagEnd)
                index = flagEnd
            } else {
                if (isUnseen(codePoint)) {
                    out.append("<U+").append(codePoint.toString(16).uppercase().padStart(4, '0')).append('>')
                } else {
                    out.appendCodePoint(codePoint)
                }
                index += Character.charCount(codePoint)
            }
        }
        return out.toString()
    }

    /** The document of a call's Markdown, where "&#x202E;" has become a character by now. */
    fun document(markdown: String): RichTextDocument =
        RichTextDocument(RichTextMarkdownParser.parse(visible(markdown)).map(::visible))

    /**
     * Control characters, those that change the direction of the text after them, those that take no room, and those drawn
     * as empty space that is no space (the Hangul fillers, the blank Braille pattern). Also the tags and the variation
     * selectors that a text can hide words in, and half of a surrogate pair. Without the line feed and the tab. A joiner
     * stays, as emoji and some scripts need it, and so do the selectors of emoji (U+FE0E, U+FE0F).
     */
    private fun isUnseen(codePoint: Int): Boolean = when (codePoint) {
        in 0x00..0x08, in 0x0B..0x1F, in 0x7F..0x9F, 0xAD, 0x034F, 0x061C, 0x115F, 0x1160, 0x17B4, 0x17B5, 0x180E,
        0x200B, 0x200E, 0x200F, in 0x2028..0x202E, in 0x2060..0x206F, 0x2800, 0x3164, in 0xD800..0xDFFF,
        in 0xFE00..0xFE0D, 0xFEFF, 0xFFA0, in 0xFFF9..0xFFFB, in 0x1D173..0x1D17A, in 0xE0000..0xE007F,
        in 0xE0100..0xE01EF -> true
        else -> false
    }

    /** Where a flag such as that of Scotland ends, which is a black flag, two to six tags, and an end tag. */
    private fun flagEnd(text: String, start: Int): Int? {
        if (text.codePointAt(start) != 0x1F3F4) return null
        var index = start + 2
        var tags = 0
        while (index < text.length) {
            val tag = text.codePointAt(index)
            if (tag == 0xE007F) return if (tags in 2..6) index + 2 else null
            if (tag !in 0xE0030..0xE0039 && tag !in 0xE0061..0xE007A) return null
            tags += 1
            index += 2
        }
        return null
    }

    private fun visible(block: RichTextBlock): RichTextBlock = when (block) {
        is RichTextBlock.Heading -> block.copy(inlines = visible(block.inlines))
        is RichTextBlock.Paragraph -> block.copy(inlines = visible(block.inlines))
        is RichTextBlock.CodeBlock -> block.copy(code = visible(block.code))
        is RichTextBlock.BlockQuote -> block.copy(blocks = block.blocks.map(::visible))
        is RichTextBlock.ListBlock -> block.copy(items = block.items.map { it.map(::visible) })
        is RichTextBlock.ThematicBreak -> block
        is RichTextBlock.Table -> block.copy(
            headers = block.headers.map(::visible),
            rows = block.rows.map { row -> row.map(::visible) },
        )
    }

    private fun visible(inlines: List<RichTextInline>): List<RichTextInline> = inlines.map { inline ->
        when (inline) {
            is RichTextInline.Text -> RichTextInline.Text(visible(inline.value))
            is RichTextInline.Code -> RichTextInline.Code(visible(inline.value))
            is RichTextInline.Emphasis -> RichTextInline.Emphasis(visible(inline.children))
            is RichTextInline.Strong -> RichTextInline.Strong(visible(inline.children))
            is RichTextInline.Strikethrough -> RichTextInline.Strikethrough(visible(inline.children))
            is RichTextInline.Link -> inline.copy(text = visible(inline.text))
            is RichTextInline.Image -> inline.copy(alt = visible(inline.alt))
            is RichTextInline.LineBreak -> inline
        }
    }
}

// MARK: - Markdown that leaves something out

/** Markdown does not draw everything: where a link leads, the title of one, the definition of a reference. */
internal object ChatMarkdownCoverage {
    /**
     * Whether [blocks], which the parser has made of [source], show all of its words, and the address of every link. The
     * words of both are compared, and not the rules of the parser repeated here, so that nothing it leaves out is missed.
     * It can say no to a text that is all there, such as one with an unusual entity.
     */
    fun isAllDrawn(source: String, blocks: List<RichTextBlock>): Boolean {
        val drawn = Drawn()
        blocks.forEach(drawn::add)
        if (!drawn.isAll) return false
        // "[https://a.example](https://a.example)" has the address twice, and it is drawn once. The longer ones first, as
        // one can be the beginning of another.
        val addresses = drawn.addresses.sortedWith(compareByDescending<String> { it.length }.thenBy { it })
        return words(source, addresses) == words(drawn.texts.joinToString("\n"), addresses)
    }

    private class Drawn {
        var isAll = true
        val addresses = mutableSetOf<String>()
        val texts = mutableListOf<String>()

        fun add(block: RichTextBlock) {
            when (block) {
                is RichTextBlock.Heading -> texts.add(textOf(block.inlines))
                is RichTextBlock.Paragraph -> texts.add(textOf(block.inlines))
                is RichTextBlock.CodeBlock -> texts.add(block.code)
                is RichTextBlock.BlockQuote -> block.blocks.forEach(::add)
                is RichTextBlock.ListBlock -> block.items.forEach { it.forEach(::add) }
                is RichTextBlock.ThematicBreak -> {}
                is RichTextBlock.Table ->
                    for (row in listOf(block.headers) + block.rows) row.mapTo(texts, ::textOf)
            }
        }

        private fun textOf(inlines: List<RichTextInline>): String = buildString {
            for (inline in inlines) {
                when (inline) {
                    is RichTextInline.Text -> append(inline.value)
                    is RichTextInline.Code -> append(inline.value)
                    is RichTextInline.LineBreak -> append('\n')
                    is RichTextInline.Emphasis -> append(textOf(inline.children))
                    is RichTextInline.Strong -> append(textOf(inline.children))
                    is RichTextInline.Strikethrough -> append(textOf(inline.children))
                    is RichTextInline.Image -> {
                        isAll = false   // its address is not to be seen
                        append(inline.alt)
                    }
                    is RichTextInline.Link -> {
                        val name = textOf(inline.text)
                        if (inline.url in listOf(name, "http://$name", "https://$name", "mailto:$name")) {
                            addresses.add(inline.url)
                            addresses.add(name)
                        } else {
                            isAll = false
                        }
                        append(name)
                    }
                }
            }
        }
    }

    /**
     * Without what Markdown takes for itself: the punctuation, the number of a list item, the language of a code block, and
     * the entities of punctuation.
     */
    private fun words(text: String, addresses: List<String>): String {
        var rest = text
        for (address in addresses) {
            if (address.isNotEmpty()) rest = rest.replace(address, " ")
        }
        for ((pattern, replacement) in PATTERNS) rest = pattern.replace(rest, replacement)
        return rest
    }

    // \p{Z} as well as \s, which has the no-break space on a device and not in the tests that run on the JVM.
    //
    // Before the number of a list item and the fence of a code block, the space is that of one line, [[\s>]&&[^\r\n]] and
    // not [\s>], and nothing is given back (*+). Spanning lines, each line would begin a search to the end of the text,
    // which takes more than a minute for 100,000 empty lines; and a loop that can give back overflows the stack on the
    // JVM with "- " repeated. What is removed is the same: a match that spans lines also matches from the start of its
    // last line, as the text has no other line ends here (visible), and what is given back cannot begin a number or a
    // fence.
    private val PATTERNS = listOf(
        Regex("""^[[\s>]&&[^\r\n]]*+(?:[-*+][\s&&[^\r\n]]+)*+\d{1,9}[.)](?=\s)""", RegexOption.MULTILINE) to "",
        Regex("""^([[\s>]&&[^\r\n]]*+(?:`{3,}|~{3,}))[ \t]*[\w+#.-]+[ \t]*$""", RegexOption.MULTILINE) to "$1",
        Regex("""&(?:amp|lt|gt|quot|apos|nbsp|#39);""") to "",
        Regex("""[\s\p{Z}!-/:-@\[-`\{-~]+""") to "",
    )
}

// MARK: - The call that is asked about

/** How much of a call its card shows. One that is asked about is shown at length; more would only make the view slow. */
internal enum class ToolDetailLimits(val text: Int, val diffLines: Int) {
    PREVIEW(text = ToolDetailText.cap, diffLines = 300),
    ASKED(text = 100_000, diffLines = 2_000),
}

/** Whether the card has more than a title to show. */
internal fun ToolCallModel.hasDetail(showsDiff: Boolean): Boolean =
    contentText.isNotEmpty() || (showsDiff && diff != null) || rawInput != null || rawOutput != null

/** Whether the open card of a call that is asked about leaves out nothing of what the call is going to do. */
internal fun ToolCallModel.isShownWhole(showsDiff: Boolean): Boolean {
    val limits = ToolDetailLimits.ASKED
    val body = ToolDetailText.body(this)
    if (body.length > limits.text || (rawInput ?: "").length > limits.text) return false
    if (diff != null) {
        if (!showsDiff) return false
        // The same texts as in the card. A diff that finds no change where there is one (line endings) says nothing.
        val result = DiffComputer.compute(ChatVisibleText.visible(diff.oldText ?: ""), ChatVisibleText.visible(diff.newText))
        if (result.isIdentical || result.exceedsSizeLimit ||
            DiffPresentation.visibleLines(result, limits.diffLines).truncatedLineCount > 0
        ) {
            return false
        }
    }
    return body.isEmpty() ||
        ChatMarkdownCoverage.isAllDrawn(ChatVisibleText.visible(body), ChatVisibleText.document(body).blocks)
}

/** The call without its output, which is no part of what is asked and can stream. */
internal fun ToolCallModel.withoutOutput(): ToolCallModel =
    if (rawOutput == contentText) this else copy(rawOutput = null)   // see ToolDetailText.body

// MARK: - The permission card

/** What the option does. Its name may say something else. */
internal val PermissionRequest.Option.Kind.effect: String
    get() = when (this) {
        PermissionRequest.Option.Kind.ALLOW_ONCE -> "Allows it this time"
        PermissionRequest.Option.Kind.ALLOW_ALWAYS -> "Allows it always"
        PermissionRequest.Option.Kind.REJECT_ONCE -> "Rejects it this time"
        PermissionRequest.Option.Kind.REJECT_ALWAYS -> "Rejects it always"
    }

/** The same after "Double-tap to", which a screen reader says. */
internal val PermissionRequest.Option.Kind.action: String
    get() = when (this) {
        PermissionRequest.Option.Kind.ALLOW_ONCE -> "allow it this time"
        PermissionRequest.Option.Kind.ALLOW_ALWAYS -> "allow it always"
        PermissionRequest.Option.Kind.REJECT_ONCE -> "reject it this time"
        PermissionRequest.Option.Kind.REJECT_ALWAYS -> "reject it always"
    }

/** What the user is asked about: the request and what the call is going to do. Output that streams is no part of it. */
internal data class AskedPermission(
    val request: PermissionRequest,
    val title: String?,
    val contentText: String?,
    val rawInput: String?,
    val kind: ToolCallModel.Kind?,
    val diff: ToolCallDiff?,
) {
    constructor(request: PermissionRequest, call: ToolCallModel?) :
        this(request, call?.title, call?.contentText, call?.rawInput, call?.kind, call?.diff)
}

internal object ChatPermissionText {
    /**
     * The names of the options as they are shown: with what an option does where the name is nothing one can see, and also
     * where two read the same.
     */
    fun labels(options: List<PermissionRequest.Option>): List<String> {
        val names = options.map { option ->
            ChatVisibleText.visible(option.name).takeIf { look(it).isNotEmpty() } ?: option.kind.effect
        }
        val counts = names.groupingBy(::look).eachCount()
        return options.zip(names) { option, name ->
            if (counts.getValue(look(name)) > 1) "$name - ${option.kind.effect}" else name
        }
    }

    private fun look(text: String): String =
        text.map { if (it.isWhitespace()) ' ' else it }.joinToString("").split(' ').filter { it.isNotEmpty() }
            .joinToString(" ").lowercase()

    /** What there is to see of the call. There is none without a call, or when it has nothing but a title. */
    data class Call(val isOpen: Boolean, val isWhole: Boolean, val isInView: Boolean) {
        val canBeShown: Boolean get() = !isOpen || !isInView
    }

    /** What the card says about what is not to be seen. Empty when all is. */
    fun notice(isQuestionCut: Boolean, areOptionsCut: Boolean, call: Call?): String {
        val says = mutableListOf<String>()
        if (isQuestionCut) says.add("The question is longer than what is in view.")
        if (areOptionsCut) says.add("Not all of the options are in view.")
        if (call != null) {
            if (call.isOpen && !call.isWhole) says.add("What this would allow is not shown in full.")
            if (call.canBeShown) says.add("Not all of what this would allow is in view.")
        } else {
            says.add("This chat has no details of what this would allow.")
        }
        return says.joinToString(" ")
    }
}
