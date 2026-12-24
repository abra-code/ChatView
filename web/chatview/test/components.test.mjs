// The two components the chat is built on, RichText and DiffView: that their copies work from where they are, and that only
// ChatRichText.js and ChatDiffView.js import them.

import { test } from "node:test";
import assert from "node:assert/strict";
import { readdirSync, readFileSync } from "node:fs";
import { installDom } from "./dom-stub.mjs";
import * as richText from "../src/ChatRichText.js";
import { DiffView, firstCharacters } from "../src/ChatDiffView.js";

test("Markdown is read, drawn and searched", () => {
    const { document } = installDom();
    const blocks = richText.parseMarkdown("# Title\n\nun**believ**able");
    const drawn = richText.renderDocument(blocks, { document });
    assert.deepEqual(drawn.children.map((node) => node.tagName), ["H1", "P"]);
    assert.match(richText.documentText(drawn).text, /unbelievable/);
    assert.equal(richText.ranges(richText.plainText(blocks), "believ", richText.defaultSearchOptions).length, 1);
});

test("a change is drawn, and says whether all of it is", () => {
    installDom();
    const diff = new DiffView({ oldText: "one\ntwo\n", newText: "one\nthree\n" });
    assert.match(diff.node.textContent, /two.*three/);
    assert.equal(diff.isComplete, true);
    diff.show({ oldText: "", newText: "a\nb\nc\n", maxRenderedLines: 1 });
    assert.equal(diff.isComplete, false);
    assert.equal(firstCharacters("a\u{1F468}\u200D\u{1F469}\u200D\u{1F467}b", 2), "a\u{1F468}\u200D\u{1F469}\u200D\u{1F467}");
});

test("one file imports RichText, and one DiffView", () => {
    const source = new URL("../src/", import.meta.url);
    const importers = (component) => readdirSync(source, { recursive: true })
        .filter((name) => name.endsWith(".js") && readFileSync(new URL(name, source), "utf8").includes(`/${component}/`));
    assert.deepEqual(importers("richtext"), ["ChatRichText.js"]);
    assert.deepEqual(importers("diffview"), ["ChatDiffView.js"]);
});
