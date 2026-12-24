package com.abracode.chatview

// What a permission request says and what it leaves out (ChatPermissionText.kt). Port of
// Tests/ChatViewTests/ChatPermissionTextTests.swift, with the same cases.

import com.abracode.richtext.markdown.RichTextMarkdownParser
import com.abracode.richtext.search.RichTextSearchOptions
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class ChatPermissionTextTest {
    /** The text with each "{202E}" as the character of that number. */
    private fun chars(text: String): String =
        Regex("""\{([0-9A-F]+)\}""").replace(text) { String(Character.toChars(it.groupValues[1].toInt(16))) }

    @Test
    fun charactersWithoutALookAreShownByTheirNumber() {
        val cases = mapOf(
            "rm {202E}txt.exe" to "rm <U+202E>txt.exe",
            "a{0}b{7F}c{85}" to "a<U+0000>b<U+007F>c<U+0085>",
            "a{200B}b{2060}{FEFF}" to "a<U+200B>b<U+2060><U+FEFF>",
            "{3164}{2800}{115F}" to "<U+3164><U+2800><U+115F>",
            "a{E0041}{E0100}{FE00}" to "a<U+E0041><U+E0100><U+FE00>",
            "a{D}b" to "a<U+000D>b",
            "a{D}" to "a<U+000D>",
            // Half of a surrogate pair, which a Swift string cannot have.
            "a{D83D}b" to "a<U+D83D>b",
            // A flag needs its end, and not too many tags.
            "{1F3F4}{E0067}{E0062}" to "{1F3F4}<U+E0067><U+E0062>",
            "{1F3F4}{E007F}" to "{1F3F4}<U+E007F>",
            "{1F3F4}" + "{E0061}".repeat(7) + "{E007F}" to "{1F3F4}" + "<U+E0061>".repeat(7) + "<U+E007F>",
        )
        for ((text, visible) in cases) assertEquals(chars(visible), ChatVisibleText.visible(chars(text)))

        val scotland = "{1F3F4}{E0067}{E0062}{E0073}{E0063}{E0074}{E007F}"
        for (text in listOf(
            "", "plain\ttext\nand\r\nmore", "caf{E9} {1F600}", "{1F468}{200D}{1F469}", "{2764}{FE0F} {2764}{FE0E}",
            "{645}{200C}{6CC}", scotland, "a${scotland}b",
        )) {
            assertEquals(chars(text), ChatVisibleText.visible(chars(text)))
        }
    }

    @Test
    fun anEntityOfTheMarkdownIsShownByItsNumberToo() {
        assertEquals("a<U+202E>b c<U+200B>", ChatSearch.renderedText(chars("a&#x202E;b **c{200B}**"), isToolCall = true))
    }

    private fun isAll(source: String): Boolean = ChatMarkdownCoverage.isAllDrawn(source, RichTextMarkdownParser.parse(source))

    @Test
    fun markdownThatIsDrawnWhole() {
        for (source in listOf(
            "", "Plain text, with 2 * 3 * 4 and snake_case_word.",
            "# A *title* #\n\n**bold** and ***both*** and ~~gone~~ and `code`",
            "- one\n- two\n  1. three\n  1. four\n\n3) five", "> a quote\n> 1. with a list",
            "```sh\nrm -rf build\n1. x\n```", "~~~\n[x]: y\n~~~", "| a | b |\n|---|:-:|\n| 1 | 2 |\n| 3 |",
            "a &amp; b &lt;c&gt;", "`&amp;`", "a&nbsp;b", "a\\*b\\*", "<b>HTML</b> <!-- as it is -->", "[not a link]",
            "one  \ntwo\n***\nthree", "https://a.example/x?y=1 and www.b.example and me@c.example", "<https://a.example>",
            "[https://a.example/a](https://a.example/a)", "[a.example](https://a.example)",
            "https://a.example and https://a.example/longer", chars("{1F600} caf{E9}"),
        )) {
            assertTrue(source, isAll(source))
        }
    }

    @Test
    fun markdownThatLeavesSomethingOut() {
        for (source in listOf(
            "[here](https://a.example)", "[https://a.example](https://b.example)", "[x](//)",
            "[a][r]\n\n[r]: https://a.example", "[r]: https://a.example \"words\"",
            "[https://a.example](https://a.example \"and more\")", "- [here](https://a.example)",
            "> **[here](https://a.example)**", "| [here](https://a.example) |\n|---|",
            "![a picture](https://a.example/p.png)", "[]()evil [x](javascript:run)", "```sh and more words\nls\n```",
        )) {
            assertFalse(source, isAll(source))
        }
    }

    private fun option(name: String, kind: PermissionRequest.Option.Kind) = PermissionRequest.Option(name, name, kind)

    @Test
    fun anOptionSaysWhatItDoesWhereItsNameDoesNot() {
        val allow = PermissionRequest.Option.Kind.ALLOW_ONCE
        val always = PermissionRequest.Option.Kind.ALLOW_ALWAYS
        val reject = PermissionRequest.Option.Kind.REJECT_ONCE
        assertEquals(listOf("Yes", "No"), ChatPermissionText.labels(listOf(option("Yes", allow), option("No", reject))))
        assertEquals(
            listOf("Allows it always", "Rejects it this time"),
            ChatPermissionText.labels(listOf(option("  ", always), option("", reject))),
        )
        assertEquals(
            listOf("OK - Allows it this time", " ok  - Allows it always", "No"),
            ChatPermissionText.labels(listOf(option("OK", allow), option(" ok ", always), option("No", reject))),
        )
        assertEquals(listOf("No<U+202E>"), ChatPermissionText.labels(listOf(option(chars("No{202E}"), allow))))
    }

    @Test
    fun theNotice() {
        fun notice(call: ChatPermissionText.Call?) = ChatPermissionText.notice(false, false, call)
        fun call(isOpen: Boolean, isWhole: Boolean, isInView: Boolean) = ChatPermissionText.Call(isOpen, isWhole, isInView)
        val away = "Not all of what this would allow is in view."
        val cut = "What this would allow is not shown in full."
        assertEquals("This chat has no details of what this would allow.", notice(null))
        assertEquals("", notice(call(isOpen = true, isWhole = true, isInView = true)))
        assertEquals(away, notice(call(isOpen = true, isWhole = true, isInView = false)))
        assertEquals(cut, notice(call(isOpen = true, isWhole = false, isInView = true)))
        assertEquals("$cut $away", notice(call(isOpen = true, isWhole = false, isInView = false)))
        assertEquals(away, notice(call(isOpen = false, isWhole = false, isInView = true)))
        assertEquals(
            "The question is longer than what is in view. Not all of the options are in view.",
            ChatPermissionText.notice(true, true, call(isOpen = true, isWhole = true, isInView = true)),
        )
    }

    private fun call(content: String = "", diff: ToolCallDiff? = null, input: String? = null, output: String? = null) =
        ToolCallModel("t", "t", ToolCallModel.Kind.EDIT, ToolCallModel.Status.PENDING, content, diff, input, output)

    private fun lines(count: Int) = (0 until count).joinToString("\n")

    @Test
    fun whetherACallIsShownWhole() {
        val long = "x".repeat(100_000)
        val link = "[a](https://b.example)"
        for (whole in listOf(
            call(), call(long, input = long), call(output = long + "x"), call(link, output = link),
            call(diff = ToolCallDiff("p", null, lines(1_900))),
        )) {
            assertTrue(whole.isShownWhole(showsDiff = true))
            assertTrue(whole.withoutOutput().isShownWhole(showsDiff = true))
        }
        for (part in listOf(
            call(long + "x"), call(input = long + "x"), call(link), call("a&#x202E;b"),
            call(diff = ToolCallDiff("p", null, lines(2_100))), call(diff = ToolCallDiff("p", null, lines(4_100))),
            call(diff = ToolCallDiff("p", "a\nb", "a\nb")),
        )) {
            assertFalse(part.isShownWhole(showsDiff = true))
        }
        assertFalse(call(diff = ToolCallDiff("p", "a", "b")).isShownWhole(showsDiff = false))
    }

    /** The view asks on the main thread. These took more than a minute, or overflowed the stack. */
    @Test(timeout = 10_000)
    fun aLongCallOfEmptyLinesOrMarksIsCheckedQuickly() {
        for (text in listOf(
            "\n".repeat(100_000), " \n".repeat(50_000), "- \n".repeat(33_333), ">\n".repeat(50_000),
            "- ".repeat(49_000) + "1. x", " ".repeat(99_000) + "1. x", "> ".repeat(49_000) + "```py\nx\n```",
        )) {
            assertTrue(call(text).isShownWhole(showsDiff = true))
        }
        // The number of a list item and the language of a code block are still not words of their own.
        for (text in listOf("\n\n> - 1. a\n2) b", "\n \n```py\nx\n```", "x\r\n\r\n  12. y")) {
            assertTrue(text, call(text).isShownWhole(showsDiff = true))
        }
    }

    @Test
    fun searchFindsWhatTheCardOfAnAskedCallShows() {
        val long = chars("a{202E}b ") + "x".repeat(5_000) + " needle"
        // One that is over: a call that runs is not searched.
        val items = listOf(ChatItem.ToolCall(call(long).copy(status = ToolCallModel.Status.COMPLETED)))
        val scope = setOf(ChatSearchScope.TOOL_CALLS)
        fun hits(query: String, asked: Set<String>) =
            ChatSearch.matches(items, query, RichTextSearchOptions.Default, scope, null, asked).size
        assertEquals(1, hits("<U+202E>", emptySet()))
        assertEquals(0, hits("needle", emptySet()))
        assertEquals(1, hits("needle", setOf("t")))
    }
}
