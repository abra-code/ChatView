// Tests for the web's port of the chat transcript (src/ChatModel.js), against ChatView's fixtures
// (Fixtures/README.md) and against what the Swift code was measured to do with the texts written here.

import { test } from "node:test";
import assert from "node:assert/strict";
import { readFileSync, readdirSync } from "node:fs";
import { decodeItem, decodeTranscript, encodeItem, encodeTranscript, itemContent, itemID } from "../src/ChatModel.js";

const folder = new URL("../../../Fixtures/", import.meta.url);
const names = readdirSync(folder);
const fixture = (name) => readFileSync(new URL(name, folder), "utf8");

// The fixtures' form: sorted keys, no spaces. JavaScript writes numbers as Swift does here, so whole texts compare.
const canonical = (value) => JSON.stringify(value, (_, part) => (part && typeof part === "object" && !Array.isArray(part)
    ? Object.fromEntries(Object.entries(part).sort(([a], [b]) => (a < b ? -1 : 1))) : part));

const only = (itemJSON) => decodeTranscript({ items: [itemJSON] });
const isReadable = (itemJSON) => only(itemJSON).unreadableItemCount === 0;

const message = (fields) => ({ type: "message", message: { id: "m", role: "local", text: "", ...fields } });
const file = (fields) => ({ type: "file", file: { id: "f", role: "local", name: "n", ...fields } });
const image = (fields) => ({ type: "image", id: "i", role: "agent", image: { url: "a.png", ...fields } });

test("every transcript of the fixtures is written as it was read", () => {
    const transcripts = names.filter((name) => /^transcript-|^scenario-.*\.expected\.json$/.test(name));
    assert.ok(transcripts.length >= 24);
    for (const name of transcripts) {
        const text = fixture(name);
        const transcript = decodeTranscript(text);
        assert.equal(transcript.unreadableItemCount, 0, name);
        assert.deepEqual(transcript.unreadableFields, [], name);
        assert.equal(`${canonical(encodeTranscript(transcript))}\n`, text, name);
    }
});

test("the fixtures have every type of item, each with its id", () => {
    const types = new Set();
    for (const name of names.filter((name) => name.startsWith("transcript-"))) {
        for (const item of decodeTranscript(fixture(name)).items) {
            types.add(item.type);
            assert.equal(typeof itemID(item), "string", `${name}, ${item.type}`);
            assert.deepEqual(decodeItem(JSON.stringify(encodeItem(item))), item, `${name}, ${item.type}`);
        }
    }
    assert.deepEqual([...types].sort(), ["callEvent", "error", "file", "image", "memberEvent", "message", "sessionEvent",
        "system", "thought", "toolCall"]);
});

test("an item that cannot be read costs one row", () => {
    const transcript = decodeTranscript(fixture("lossy-unreadable-items.json"));
    assert.equal(transcript.unreadableItemCount, 9);
    assert.equal(`${canonical(encodeTranscript(transcript))}\n`, fixture("lossy-unreadable-items.expected.json"));
});

test("a placeholder takes an id no item has", () => {
    const system = (id) => ({ type: "system", id, text: "" });
    const { items } = decodeTranscript({ items: [1, system("unreadable-item-0"), system("unreadable-item-0-1")] });
    assert.deepEqual(items.map(itemID), ["unreadable-item-0-2", "unreadable-item-0", "unreadable-item-0-1"]);
});

test("a transcript is read from an object, text and bytes, and nothing else is one", () => {
    const expected = { version: 1, items: [], plan: [], unreadableItemCount: 0, unreadableFields: [] };
    const bytes = new TextEncoder().encode("{}");
    for (const value of [{}, "{}", "\uFEFF{}", bytes, bytes.buffer, { items: null, version: null, plan: null, usage: null }]) {
        assert.deepEqual(decodeTranscript(value), expected);
    }
    for (const value of [null, undefined, 1, true, [], "", "[]", "null", "\"x\"", "{", new Uint8Array([0xff]),
        { items: {} }, { version: "1" }, { version: 2.5 }, Promise.resolve({}), new Date(0), new Map()]) {
        assert.equal(decodeTranscript(value), null, JSON.stringify(value));
    }
});

test("a part that cannot be read is left out and named, and the conversation stays", () => {
    const transcript = decodeTranscript({
        ...message(), items: [message()], title: 3, usage: { used: "x" }, plan: [{ id: 0, content: "c", status: "later" }],
        participants: [{ id: "a" }],
    });
    assert.equal(transcript.items.length, 1);
    assert.deepEqual(transcript.unreadableFields, ["usage", "plan", "title", "participants"]);
    assert.deepEqual(encodeTranscript(transcript), { version: 1, items: [message()] });
});

test("an empty plan is not written, an empty list of participants is", () => {
    assert.deepEqual(encodeTranscript(decodeTranscript({ plan: [], participants: [] })), { version: 1, items: [], participants: [] });
});

test("null is no value, and unknown fields are ignored", () => {
    assert.deepEqual(only(message({ senderID: null, unknown: { a: 1 } })).items, [message()]);
    assert.deepEqual(only(file({ kind: null, transferStatus: null })).items, [file({ kind: "file", transferStatus: "completed" })]);
    assert.ok(!isReadable(message({ text: null })));
    assert.ok(!isReadable({ type: "message", message: null }));
    assert.ok(!isReadable({ type: null }));
});

test("a value of the wrong type refuses its item", () => {
    for (const fields of [{ id: 1 }, { deleted: 0 }, { reactions: {} }, { reactions: [null] }, { replyTo: { itemID: "x" } },
        { text: ["a"] }, { timestamp: 5 }, { reactions: [{ emoji: "a", count: "1", mine: true }] }]) {
        assert.ok(!isReadable(message(fields)), JSON.stringify(fields));
    }
    assert.ok(!isReadable({ type: "sessionEvent", sessionEvent: { id: "s", kind: "resumed", digest: {} } }));
});

test("an unknown enum value refuses its item", () => {
    assert.ok(!isReadable(message({ role: "robot" })));
    assert.ok(!isReadable(message({ status: "Read" })));
    assert.ok(!isReadable(file({ kind: "video" })));
    const call = { id: "t", title: "", kind: "read", status: "in_progress", contentText: "" };
    assert.ok(isReadable({ type: "toolCall", toolCall: call }));
    assert.ok(!isReadable({ type: "toolCall", toolCall: { ...call, status: "inProgress" } }));
});

test("whole numbers and others", () => {
    for (const [text, isInteger] of [["1", true], ["1.0", true], ["1.5e1", true], ["-0", true], ["1e18", true], ["1.5", false],
        ["9223372036854775808", false], ["1e19", false]]) {
        const read = (name) => decodeItem(`{"type":"file","file":{"id":"f","role":"local","name":"n","${name}":${text}}}`);
        assert.equal(read("sizeBytes") !== null, isInteger, text);
        assert.equal(read("progress").file.progress, Number(text), text);
    }
    for (const value of [true, "1", NaN, Infinity]) {
        assert.ok(!isReadable(file({ sizeBytes: value })), String(value));
        assert.ok(!isReadable(file({ progress: value })), String(value));
    }
});

test("an image has both numbers of its size or none", () => {
    assert.deepEqual(only(image({ pixelWidth: 3, pixelHeight: 4.5 })).items, [image({ alt: "", pixelWidth: 3, pixelHeight: 4.5 })]);
    assert.deepEqual(only(image({ pixelWidth: 3 })).items, [image({ alt: "" })]);
    assert.ok(!isReadable(image({ pixelWidth: "3" })));
    // Swift reads the height only after a width.
    assert.deepEqual(only(image({ pixelHeight: "4" })).items, [image({ alt: "" })]);
    assert.ok(!isReadable(image({ pixelWidth: 3, pixelHeight: "4" })));
});

test("an address may be relative, and is kept as written", () => {
    for (const url of ["a b.png", "#f", "100%.png", "http://a/?q=1 2", "data:image/png;base64,AA==", "file:///a.png", "a/b:c",
        "?x:y", "a:b/c"]) {
        assert.equal(only(file({ url })).items[0].file?.url, url);
    }
    // A colon before the first "/", "?" or "#" asks for a scheme, as in Swift: a browser drops the blanks of the others
    // and reads them as absolute.
    for (const url of ["", "http://[", "http://exa mple/", "http://a:b/", " javascript:x", "java\tscript:x", "java\nscript:x",
        " http://a/", "1:2", "+a:b"]) {
        assert.ok(!isReadable(file({ url })), url);
    }
});

test("half a surrogate pair is no text", () => {
    assert.ok(isReadable(message({ text: "\u{1F600}" })));
    assert.ok(!isReadable(message({ text: "\uD83D" })));
    assert.deepEqual(decodeTranscript("{\"title\":\"\\ud800\"}").unreadableFields, ["title"]);
    assert.equal(only({ type: "\uD800" }).items[0].text, "This entry could not be read (no type given).");
});

test("names an object inherits are no fields and no types", () => {
    const items = [{ type: "__proto__" }, { type: "constructor" }, { type: "toString" }];
    assert.equal(decodeTranscript({ items }).unreadableItemCount, 3);
    assert.ok(!isReadable(message({ role: "constructor" })));

    const hostile = decodeTranscript(`{"__proto__":{"title":"evil"},"items":[
        {"type":"system","id":"a","__proto__":{"text":"evil"}},
        {"__proto__":{"type":"system","id":"a","text":"evil"}},
        {"type":"system","id":"a","text":"t","__proto__":{"polluted":true}}]}`);
    assert.equal(hostile.title, undefined);
    assert.equal(hostile.unreadableItemCount, 2);
    assert.deepEqual(hostile.items[2], { type: "system", id: "a", text: "t" });
    assert.equal(hostile.items[2].polluted, undefined);
    assert.equal({}.polluted, undefined);

    assert.equal(only(Object.create(message())).unreadableItemCount, 1);
});

test("whether a message is streaming is not written", () => {
    const [item] = only(message({ isStreaming: true })).items;
    assert.equal(itemContent(item).isStreaming, undefined);
    item.message.isStreaming = true;
    assert.deepEqual(encodeItem(item), message());
});

test("a field with a default is always written, as Swift does", () => {
    assert.deepEqual(encodeItem(file({})), file({ kind: "file", transferStatus: "completed" }));
    assert.deepEqual(encodeItem(image({})), image({ alt: "" }));
});

test("a field set to undefined or null is not written", () => {
    assert.deepEqual(encodeItem(message({ status: undefined, reactions: null })), message());
    assert.ok(!("status" in encodeItem(message({ status: undefined }))));
});

test("reading makes a copy", () => {
    const source = { items: [message({ reactions: [{ emoji: "a", count: 1, mine: true }] })] };
    const { items } = decodeTranscript(source);
    items[0].message.reactions[0].count = 2;
    assert.equal(source.items[0].message.reactions[0].count, 1);
});
