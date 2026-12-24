// What chatview.css says of the controls that the views make.

import { test } from "node:test";
import assert from "node:assert/strict";
import { readdirSync, readFileSync } from "node:fs";

const read = (path) => readFileSync(new URL(path, import.meta.url), "utf8");
const source = readdirSync(new URL("../src/view/", import.meta.url)).map((name) => read(`../src/view/${name}`)).join("\n");
const css = read("../src/chatview.css").replace(/\/\*.*?\*\//gs, "");

test("the rules of the page for buttons, headings, dialogs and fields reach none of the chat", () => {
    const reverted = [...css.matchAll(/([^{}]+)\{ all: revert; \}/g)].flatMap(([, selector]) => selector.match(/[\w-]+/g));
    // make("button", "cv-name ..."), and make(isOne ? "button" : "div", "cv-name")
    const made = [...source.matchAll(/make\(([^,()]*"(?:button|h[1-6]|dialog|a)"[^,()]*), ["`]([\w-]+)/g)].map(([, , name]) => name);
    const count = (pattern) => source.match(pattern).length;
    const tags = count(/"(?:button|h[1-6]|dialog|a)"/g) - count(/(?:type = |\? )"button"(?! : "(?:div|span)", )|closest\?\.\("a"\)/g);
    assert.equal(made.length, tags, "a control is made in a way that this test does not know");
    assert.ok(made.length > 12);
    const ofRichText = ["rt-find-menu-item"]; // richtext.css has the rules for it
    for (const name of [...made, "cv-field"].filter((one) => !ofRichText.includes(one))) {
        assert.ok(reverted.includes(name), `.${name} is not in a list of "all: revert"`);
    }
    assert.deepEqual([...source.matchAll(/createElement\("(\w+)"\)/g)].map(([, tag]) => tag), ["textarea"], "which is the field");
});

test("the text of a chat has its own style, but for the family", () => {
    const [, first] = /\.cv-view \{([^}]*)\}/.exec(css);
    for (const name of ["font-size", "font-weight", "font-style", "letter-spacing", "word-spacing", "text-transform", "text-indent"]) {
        assert.match(first, new RegExp(`\\s${name}:`), name);
    }
    assert.doesNotMatch(first, /font-family|\sfont:/);
});

test("both kinds of links have the colors that RichText gives them", () => {
    const own = [...css.matchAll(/--cv-i-link: var\(--cv-link, (.*)\);/g)].map(([, color]) => color);
    assert.deepEqual(own, ["#0068da", "rgb(0, 122, 255)", "#419cff", "rgb(9, 132, 255)"]);
    const richText = read("../../richtext/richtext.css").split("\n").filter((line) => /-link:/.test(line)).join("\n");
    for (const color of own) assert.ok(richText.includes(color), color);
    assert.match(css, /--rt-link: var\(--cv-link, inherit\);/);
});
