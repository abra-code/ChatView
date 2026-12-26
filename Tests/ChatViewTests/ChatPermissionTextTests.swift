// What a permission request says and what it leaves out (ChatPermissionText.swift). The web and Android have the same cases.

import RichText
import XCTest
@_spi(ChatViewHost) @testable import ChatView

final class ChatPermissionTextTests: XCTestCase {
    func testCharactersWithoutALookAreShownByTheirNumber() {
        let cases = [
            "rm \u{202E}txt.exe": "rm <U+202E>txt.exe", "a\u{0}b\u{7F}c\u{85}": "a<U+0000>b<U+007F>c<U+0085>",
            "a\u{200B}b\u{2060}\u{FEFF}": "a<U+200B>b<U+2060><U+FEFF>", "\u{3164}\u{2800}\u{115F}": "<U+3164><U+2800><U+115F>",
            "a\u{E0041}\u{E0100}\u{FE00}": "a<U+E0041><U+E0100><U+FE00>", "a\rb": "a<U+000D>b", "a\r": "a<U+000D>",
            // A flag needs its end, and not too many tags.
            "\u{1F3F4}\u{E0067}\u{E0062}": "\u{1F3F4}<U+E0067><U+E0062>",
            "\u{1F3F4}\u{E007F}": "\u{1F3F4}<U+E007F>",
            "\u{1F3F4}" + String(repeating: "\u{E0061}", count: 7) + "\u{E007F}": "\u{1F3F4}" + String(repeating: "<U+E0061>", count: 7) + "<U+E007F>",
        ]
        for (text, visible) in cases {
            XCTAssertEqual(ChatVisibleText.visible(text), visible)
        }
        let scotland = "\u{1F3F4}\u{E0067}\u{E0062}\u{E0073}\u{E0063}\u{E0074}\u{E007F}"
        for text in ["", "plain\ttext\nand\r\nmore", "caf\u{E9} \u{1F600}", "\u{1F468}\u{200D}\u{1F469}", "\u{2764}\u{FE0F} \u{2764}\u{FE0E}", "\u{645}\u{200C}\u{6CC}", scotland] {
            XCTAssertEqual(Array(ChatVisibleText.visible(text).unicodeScalars), Array(text.unicodeScalars), text)
        }
    }

    func testAnEntityOfTheMarkdownIsShownByItsNumberToo() {
        let document = ChatVisibleText.document(markdown: "a&#x202E;b **c\u{200B}**")
        guard case .paragraph(let inlines)? = document.blocks.first else { return XCTFail("\(document)") }
        XCTAssertEqual(inlines.plainText, "a<U+202E>b c<U+200B>")
        XCTAssertEqual(ChatSearch.renderedText(markdown: "a&#x202E;b", isToolCall: true), "a<U+202E>b")
    }

    private func isAll(_ source: String) -> Bool {
        ChatMarkdownCoverage.isAllDrawn(source, RichTextMarkdownParser.parse(source))
    }

    func testMarkdownThatIsDrawnWhole() {
        for source in [
            "", "Plain text, with 2 * 3 * 4 and snake_case_word.", "# A *title* #\n\n**bold** and ***both*** and ~~gone~~ and `code`",
            "- one\n- two\n  1. three\n  1. four\n\n3) five", "> a quote\n> 1. with a list", "```sh\nrm -rf build\n1. x\n```",
            "~~~\n[x]: y\n~~~", "| a | b |\n|---|:-:|\n| 1 | 2 |\n| 3 |", "a &amp; b &lt;c&gt;", "`&amp;`", "a\\*b\\*",
            "<b>HTML</b> <!-- as it is -->", "[not a link]", "one  \ntwo\n***\nthree",
            "https://a.example/x?y=1 and www.b.example and me@c.example", "<https://a.example>",
            "[https://a.example/a](https://a.example/a)", "[a.example](https://a.example)",
            "https://a.example and https://a.example/longer", "\u{1F600} caf\u{E9}",
        ] {
            XCTAssertTrue(isAll(source), source)
        }
    }

    func testMarkdownThatLeavesSomethingOut() {
        for source in [
            "[here](https://a.example)", "[https://a.example](https://b.example)", "[x](//)", "[a][r]\n\n[r]: https://a.example",
            "[r]: https://a.example \"words\"", "[https://a.example](https://a.example \"and more\")", "- [here](https://a.example)",
            "> **[here](https://a.example)**", "| [here](https://a.example) |\n|---|", "![a picture](https://a.example/p.png)",
            "[]()evil [x](javascript:run)", "```sh and more words\nls\n```",
        ] {
            XCTAssertFalse(isAll(source), source)
        }
    }

    func testTheComparisonIsFastEnough() {
        let source = (0..<4000).map { "https://a.example/\($0)" }.joined(separator: " ")
        let start = ContinuousClock.now
        XCTAssertTrue(isAll(source))
        print("comparison took", ContinuousClock.now - start)
    }

    private func option(_ name: String, _ kind: PermissionRequest.Option.Kind) -> PermissionRequest.Option {
        PermissionRequest.Option(id: name, name: name, kind: kind)
    }

    func testALongTextOfEmptyLinesOrMarksIsComparedQuickly() {
        let clock = ContinuousClock()
        for (name, text) in [
            ("empty lines", String(repeating: "\n", count: 100_000)),
            ("lines of a space", String(repeating: " \n", count: 50_000)),
            ("empty list items", String(repeating: "- \n", count: 33_333)),
            ("empty quotes", String(repeating: ">\n", count: 50_000)),
            ("spaces", String(repeating: " ", count: 99_000) + "1. x"),
            ("form feeds", String(repeating: "\u{C}", count: 100_000)),
            ("fences", String(repeating: "```\n", count: 25_000)),
            ("digits", String(repeating: "1", count: 100_000)),
        ] {
            var isWhole = false
            // The words of nothing but marks, so that the time is that of the comparison and not of the parser.
            let time = clock.measure { isWhole = ChatMarkdownCoverage.isAllDrawn(text, [.paragraph([.text(text)])]) }
            XCTAssertTrue(isWhole, name)
            XCTAssertLessThan(time, .seconds(5), name)
        }
        // The number of a list item and the language of a code block are still not words of their own.
        for text in ["\n\n> - 1. a\n2) b", "\n \n```py\nx\n```", "x\r\n\r\n  12. y"] {
            XCTAssertTrue(isAll(text), text)
        }
    }

    /// What each pass takes out, and what it leaves.
    func testTheWordsOfAMarkdownText() {
        for (text, words) in [
            // Numbers of list items: up to nine digits at the beginning of a line, with space after.
            "1. a\n2) b\r\n > - * 3. c": "abc", "123456789. a\n1234567890. b": "a1234567890b", "1.a\nb 2. c\n-3. d\n4.": "1ab2c3d4",
            "\u{661}. a\n1.\u{A0}b": "ab",
            // The language of a code block, alone on its line.
            "```swift\na\n  ~~~~ c++ \t\nb": "ab", "``sh\n```a b\n```\u{E9}-1\nx```sh": "shabxsh", "1. ```py\nx": "x",
            // Entities, once.
            "&amp;&#39;&amp;lt; &copy; &amp": "ltcopyamp",
            "snake_case, \u{201C}so\u{201D}\u{3000}caf\u{E9}!": "snakecase\u{201C}so\u{201D}caf\u{E9}",
        ] {
            XCTAssertEqual(ChatMarkdownWords.words(text, without: []), words, text)
        }
        XCTAssertEqual(ChatMarkdownWords.words("http://a.b/c and http://a.b or a.b", without: ["http://a.b/c", "", "http://a.b", "a.b"]), "andor")
    }

    func testAnOptionSaysWhatItDoesWhereItsNameDoesNot() {
        XCTAssertEqual(ChatPermissionText.labels(of: [option("Yes", .allowOnce), option("No", .rejectOnce)]), ["Yes", "No"])
        XCTAssertEqual(ChatPermissionText.labels(of: [option("  ", .allowAlways), option("", .rejectOnce)]),
                       ["Allows it always", "Rejects it this time"])
        XCTAssertEqual(ChatPermissionText.labels(of: [option("OK", .allowOnce), option(" ok ", .allowAlways), option("No", .rejectOnce)]),
                       ["OK - Allows it this time", " ok  - Allows it always", "No"])
        XCTAssertEqual(ChatPermissionText.labels(of: [option("No\u{202E}", .allowOnce)]), ["No<U+202E>"])
    }

    func testTheNotice() {
        typealias Call = ChatPermissionText.Call
        func notice(_ call: Call?) -> String { ChatPermissionText.notice(isQuestionCut: false, areOptionsCut: false, call: call) }
        let away = "Not all of what this would allow is in view."
        let cut = "What this would allow is not shown in full."
        XCTAssertEqual(notice(nil), "This chat has no details of what this would allow.")
        XCTAssertEqual(notice(Call(isOpen: true, isWhole: true, isInView: true)), "")
        XCTAssertEqual(notice(Call(isOpen: true, isWhole: true, isInView: false)), away)
        XCTAssertEqual(notice(Call(isOpen: true, isWhole: false, isInView: true)), cut)
        XCTAssertEqual(notice(Call(isOpen: true, isWhole: false, isInView: false)), "\(cut) \(away)")
        XCTAssertEqual(notice(Call(isOpen: false, isWhole: false, isInView: true)), away)
        XCTAssertEqual(ChatPermissionText.notice(isQuestionCut: true, areOptionsCut: true, call: Call(isOpen: true, isWhole: true, isInView: true)),
                       "The question is longer than what is in view. Not all of the options are in view.")
    }

    private func call(_ content: String = "", diff: ToolCallDiff? = nil, input: String? = nil, output: String? = nil) -> ToolCallModel {
        ToolCallModel(id: "t", title: "t", kind: .edit, status: .pending, contentText: content, diff: diff, rawInput: input, rawOutput: output)
    }

    private func lines(_ count: Int) -> String { (0..<count).map(String.init).joined(separator: "\n") }

    func testWhetherACallIsShownWhole() {
        let long = String(repeating: "x", count: 100_000)
        for whole in [
            call(), call(long, input: long), call(output: long + "x"), call("[a](https://b.example)", output: "[a](https://b.example)"),
        ] {
            XCTAssertTrue(whole.isShownWhole(showsDiff: true))
        }
        let short = call(diff: ToolCallDiff(path: "p", oldText: nil, newText: lines(1_900)))
        #if canImport(DiffView)
        XCTAssertTrue(short.isShownWhole(showsDiff: true))
        #else
        XCTAssertFalse(short.isShownWhole(showsDiff: true), "nothing draws a diff here")
        #endif
        for part in [
            call(long + "x"), call(input: long + "x"), call("[a](https://b.example)"), call("a&#x202E;b"),
            call(diff: ToolCallDiff(path: "p", oldText: nil, newText: lines(2_100))),
            call(diff: ToolCallDiff(path: "p", oldText: nil, newText: lines(4_100))),
            call(diff: ToolCallDiff(path: "p", oldText: "a\nb", newText: "a\nb")),
        ] {
            XCTAssertFalse(part.isShownWhole(showsDiff: true))
        }
        XCTAssertFalse(call(diff: ToolCallDiff(path: "p", oldText: "a", newText: "b")).isShownWhole(showsDiff: false))
    }
}
