// Tests for what Markdown leaves unsaid (src/ChatMarkdown.js).

import { test } from "node:test";
import assert from "node:assert/strict";
import { isAllDrawn } from "../src/ChatMarkdown.js";
import { parseMarkdown } from "../src/ChatRichText.js";

const isAll = (source) => isAllDrawn(source, parseMarkdown(source));

test("a text that is drawn whole", () => {
    for (const source of [
        "", "Plain text, with 2 * 3 * 4 and snake_case_word.", "# A *title* #\n\n**bold** and ***both*** and ~~gone~~ and `code`",
        "- one\n- two\n  1. three\n  1. four\n\n3) five", "> a quote\n> 1. with a list", "```sh\nrm -rf build\n1. x\n```", "~~~\n[x]: y\n~~~",
        "| a | b |\n|---|:-:|\n| 1 | 2 |\n| 3 |", "a &amp; b &lt;c&gt;", "`&amp;`", "a\\*b\\*", "<b>HTML</b> <!-- as it is -->", "[not a link]", "one  \ntwo\n***\nthree",
        "https://a.example/x?y=1 and www.b.example and me@c.example", "<https://a.example>", "[https://a.example/a](https://a.example/a)",
        "[a.example](https://a.example)", "https://a.example and https://a.example/longer", "\u{1F600} caf\u00E9",
    ]) assert.equal(isAll(source), true, source);
});

test("a text of which something is not drawn", () => {
    for (const source of [
        "[here](https://a.example)", "[https://a.example](https://b.example)", "[x](//)", "[a][r]\n\n[r]: https://a.example", "[r]: https://a.example \"words\"",
        "[https://a.example](https://a.example \"and more\")", "- [here](https://a.example)", "> **[here](https://a.example)**",
        "| [here](https://a.example) |\n|---|", "![a picture](https://a.example/p.png)", "[]()evil [x](javascript:run)", "```sh and more words\nls\n```",
        // An address that is drawn takes only its own places out, and not every "s" of the text.
        "[s](s) [e](e) [c](c) [r](r) [t](t) [x](x)\n\n[x]: secret", "[e](https://e) [x](https://x)\n\n[x]: e",
        "[a.example](https://a.example) and [a.example](https://a.example)\n\n[a.example]: https://a.example",
    ]) assert.equal(isAll(source), false, source);
});
