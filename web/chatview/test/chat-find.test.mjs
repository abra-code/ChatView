// Tests for the search in a web chat: the engine (src/ChatSearch.js), the find of the store (ChatFind.js)
// and the channel `search` (ChatChannels.js). Many are those of ChatFindTests.swift of ChatView.

import { test } from "node:test";
import assert from "node:assert/strict";
import { installDom } from "./dom-stub.mjs";
import { make } from "./chat-harness.mjs";
import { chatConfiguration } from "../src/ChatConfiguration.js";
import { decodeTranscript, itemID } from "../src/ChatModel.js";
import { renderedText, searchItems, searchableText } from "../src/ChatSearch.js";
import { documentText, parseMarkdown, renderDocument } from "../src/ChatRichText.js";

const ALL = { messages: true, thoughts: true, toolCalls: true };
const message = (id, text, more) => ({ type: "message", message: { id, role: "agent", text, ...more } });
const call = (id, more) => ({ type: "toolCall", toolCall: { id, title: "run", kind: "execute", status: "completed", contentText: "", ...more } });
const image = (id, more) => ({ type: "image", id, role: "remote", image: { url: "https://example.test/p.jpg" }, ...more });

const ITEMS = [
    message("m1", "The quick brown **fox** jumps.", { role: "local" }),
    { type: "thought", message: { id: "t1", role: "agent", text: "Is it a fox or a dog?" } },
    call("c1", { title: "Search for fox", kind: "search", contentText: "Found fox in 2 files" }),
    message("m2", "A fox again, and a Fox."),
    { type: "system", id: "s1", text: "Fox session started" },
    message("m3", "fox (deleted)", { deleted: true }),
    { type: "file", file: { id: "f1", role: "remote", name: "fox.pdf", kind: "file" } },
];

const decoded = (items) => {
    const transcript = decodeTranscript({ version: 1, items });
    assert.deepEqual([transcript.unreadableItemCount, transcript.items.length], [0, items.length]);
    return transcript.items;
};
const places = (hits) => hits.map(({ itemID: id, field }) => `${id} ${field}`);
const found = (items, query, more) => places(searchItems(decoded(items), query, more));

// MARK: - The engine

test("messages, captions and file names are searched, and a deleted or unfinished message is not", () => {
    const items = decoded(ITEMS);
    assert.deepEqual(places(searchItems(items, "fox")), ["m1 body", "m2 body", "m2 body", "s1 caption", "f1 fileName"]);
    const streaming = { type: "message", message: { ...items[0].message, isStreaming: true } };
    assert.deepEqual(searchItems([streaming], "fox"), []);
    assert.deepEqual([searchItems(items, ""), searchItems(items, "  ")], [[], []]);
});

test("thoughts and tool calls are searched when asked for", () => {
    assert.deepEqual(found(ITEMS, "fox", { scope: ALL }),
        ["m1 body", "t1 body", "c1 title", "c1 body", "m2 body", "m2 body", "s1 caption", "f1 fileName"]);
    assert.deepEqual(found(ITEMS, "fox", { scope: { thoughts: true } }), ["t1 body"]);
});

test("the caption of a picture or file is searched as it is drawn, and the words for a screen reader are not", () => {
    const items = decoded([
        image("p1", { caption: "the **fox** at dusk" }),
        image("p2", { image: { url: "https://example.test/p.jpg", alt: "a fox" } }),
        { type: "file", file: { id: "f1", role: "remote", name: "fox.pdf", kind: "file", caption: "fox notes" } },
    ]);
    const hits = searchItems(items, "fox");
    assert.deepEqual(places(hits), ["p1 body", "f1 fileName", "f1 body"]);
    assert.deepEqual(hits[0].range, { start: 4, end: 7 });
});

test("a hit in Markdown is a place in the text that is drawn", () => {
    const [hit] = searchItems(decoded(ITEMS), "fox");
    assert.deepEqual([hit.range, hit.snippet], [{ start: 16, end: 19 }, "The quick brown fox jumps."]);
    assert.equal(searchItems(decoded([message("m", "un**believ**able")]), "unbelievable").length, 1);
    assert.equal(searchItems(decoded([message("m", "[here](https://fox.example)")]), "fox").length, 0);
});

test("the text for the search is that of the drawn document", () => {
    const { document } = installDom();
    for (const text of [
        "# Title\n\nOne *two* `three`  \nfour\n\n- a\n- b\n  1. c\n\n> quote\n> more\n\n---\n\nend",
        "| a | b |\n|---|---|\n| 1 | **2** |\n| 3 |\n\n```js\nconst a = \"b\"; // c\n```",
        "~~gone~~ [link](https://a.example) [bad](javascript:x) h\u00E9llo \u{1F98A}", "", "<b>not</b> markup",
    ]) {
        assert.equal(renderedText(text), documentText(renderDocument(parseMarkdown(text), { document })).text, text);
    }
    assert.equal(renderedText("a ![fox](https://a.example/p.png) b"), "a  b\n");
});

test("input and output of a tool call are searched as they are, and a text that repeats the output is not", () => {
    const output = "# fox comment\nline two";
    const items = decoded([call("c", { contentText: output, rawInput: "{\"command\":\"cat fox.py\"}", rawOutput: output })]);
    const hits = searchItems(items, "fox", { scope: ALL });
    assert.deepEqual(places(hits), ["c input", "c output"]);
    assert.deepEqual(hits[1].range, { start: 2, end: 5 });
});

test("a tool call is searched when it is over, in what its card shows", () => {
    for (const [status, count] of [["pending", 0], ["in_progress", 0], ["completed", 1], ["failed", 1]]) {
        assert.equal(found([call("c", { title: "fox", status })], "fox", { scope: ALL }).length, count, status);
    }
    const long = decoded([call("c", { rawOutput: `${"x".repeat(5000)}fox` })]);
    assert.equal(searchItems(long, "fox", { scope: ALL }).length, 0, "cut off");
    const hidden = decoded([call("c", { title: "a\u202Efox", contentText: "b&#x202E;fox", rawInput: "ab\u202Efox" })]);
    assert.deepEqual(searchItems(hidden, "<U+202E>fox", { scope: ALL }).map(({ range }) => range.start), [1, 1, 2]);
});

test("the captions of events are searched as they are drawn", () => {
    const items = [
        { type: "sessionEvent", sessionEvent: { id: "e1", kind: "resumed", model: "Gemma 4" } },
        { type: "memberEvent", memberEvent: { id: "e2", kind: "invited", actorName: "Alice", subjectName: "Bob" } },
        { type: "callEvent", callEvent: { id: "e3", kind: "missedIncoming", isVideo: true } },
        { type: "error", id: "e4", text: "It broke" },
    ];
    for (const [query, id] of [["with gemma", "e1"], ["alice invited", "e2"], ["missed video", "e3"], ["broke", "e4"]]) {
        assert.deepEqual(found(items, query), [`${id} caption`], query);
    }
});

test("the options of RichText apply to each text by itself", () => {
    assert.deepEqual(found(ITEMS, "Fox", { options: { caseSensitive: true } }), ["m2 body", "s1 caption"]);
    assert.deepEqual(found(ITEMS, "^Fox", { options: { regularExpression: true }, scope: ALL }), ["s1 caption", "f1 fileName"]);
    assert.deepEqual(found(ITEMS, "F[ox", { options: { regularExpression: true } }), []);
});

test("an index gets the plain text of an item", () => {
    const items = decoded(ITEMS);
    assert.equal(searchableText(items[0]), "The quick brown fox jumps.");
    assert.deepEqual([searchableText(items[5]), searchableText(items[1])], ["", ""]);
    assert.equal(searchableText(items[2], ALL), "Search for fox\nFound fox in 2 files");
    const named = { type: "file", file: { id: "f", role: "remote", name: "my\u202Ecat.pdf", kind: "file", caption: "a **cat**" } };
    assert.equal(searchableText(named), "my\u202Ecat.pdf\na cat", "the name itself, and not how it is drawn");
    assert.equal(searchItems([named], "<U+202E>cat").length, 1);
});

// MARK: - The find of the store

/** Looks for this without the pause. */
function searchFor(find, query) {
    find.query = query;
    find.settle();
}

/** The hits in an item: the text, where they begin, and ">" before the one the reader is on. */
const hitsIn = (find, id) => find.hitsIn(id).map((hit) => `${hit === find.current ? ">" : ""}${hit.field} ${hit.range.start}`);

/** A chat with these items, and its find. */
function withItems(items = ITEMS, properties = { readOnly: true }) {
    const chat = make({ properties });
    chat.find = chat.store.find;
    chat.give = (name, value) => chat.store.channels.receive(name, value);
    chat.show = (list) => chat.give("content", { version: 1, items: list });
    chat.at = () => chat.find.current?.itemID;
    chat.told = 0;
    chat.store.channels.start({});
    chat.show(items);
    chat.find.subscribe(() => { chat.told += 1; });
    return chat;
}

test("the reader steps through the hits, around the end, and closes the find", () => {
    const { find, at } = withItems();
    assert.equal(find.summary, "");
    searchFor(find, "fox");
    assert.deepEqual([find.hits.length, find.summary, at()], [5, "1 of 5", "m1"]);
    find.next();
    find.next();
    assert.deepEqual([find.summary, at()], ["3 of 5", "m2"]);
    assert.deepEqual([hitsIn(find, "m1"), hitsIn(find, "m2"), hitsIn(find, "m3")], [["body 16"], ["body 2", ">body 19"], []]);
    find.next();
    find.next();
    find.next();
    assert.equal(find.currentIndex, 0);
    find.previous();
    assert.equal(find.currentIndex, 4);

    find.present();
    find.dismiss();
    assert.deepEqual([find.isPresented, find.query, find.hits, find.current, find.summary], [false, "", [], undefined, ""]);
});

test("a tool call with hits in two texts has the current one in one of them", () => {
    const { find } = withItems();
    find.scope = { thoughts: true, toolCalls: true };
    searchFor(find, "search for fox");
    assert.deepEqual(hitsIn(find, "c1"), [">title 0"]);
    searchFor(find, "fox");
    assert.equal(find.hits.length, 8);
    find.next();
    find.next();
    assert.deepEqual(hitsIn(find, "c1"), [">title 11", "body 6"]);
    find.next();
    assert.deepEqual(hitsIn(find, "c1"), ["title 11", ">body 6"]);
});

test("a change of the options or the scope searches at once, and the same ones do not", () => {
    const chat = withItems();
    const { find } = chat;
    searchFor(find, "Fox");
    find.options = { caseSensitive: true };
    assert.equal(find.hits.length, 2);
    find.scope = { toolCalls: true };
    find.options = { regularExpression: true };
    find.query = "f(ox";
    find.settle();
    assert.deepEqual([find.summary, find.hits], ["Invalid expression", []]);
    searchFor(find, "f[o]x");
    assert.equal(find.summary, "1 of 7");
    find.options = {};
    assert.equal(find.summary, "No matches");
    find.next();
    find.previous();
    assert.equal(find.currentIndex, null);
    const { told } = chat;
    find.options = {};
    find.scope = { toolCalls: true };
    searchFor(find, "f[o]x");
    assert.equal(chat.told, told);
});

test("the search waits for a pause in the typing, and the text in the field does not", () => {
    const { find, scheduler } = withItems();
    find.query = "fo";
    assert.equal(find.canSearchOn, false, "it runs by itself");
    scheduler.advance(100);
    find.query = "fox";
    scheduler.advance(100);
    assert.deepEqual([find.query, find.hits, find.summary], ["fox", [], ""]);
    scheduler.advance(50);
    assert.equal(find.summary, "1 of 5");

    find.query = "again";
    find.next();
    assert.equal(find.summary, "1 of 1", "Return searches at once, and shows the first hit");
    find.query = "fox";
    searchFor(find, "fox");
    assert.deepEqual([find.summary, scheduler.waiting], ["1 of 5", []]);
    find.query = "quick";
    find.dismiss();
    assert.deepEqual([find.query, scheduler.waiting], ["", []]);
});

test("another conversation is searched, and the reader stays on their hit", () => {
    const chat = withItems([message("m1", "fox one"), message("m2", "fox two")]);
    const { find, at, show } = chat;
    searchFor(find, "fox");
    find.next();
    show([message("m0", "fox zero"), message("m1", "fox one"), message("m2", "fox two")]);
    assert.deepEqual([find.summary, at()], ["3 of 3", "m2"]);
    show([message("m0", "fox zero"), message("m1", "fox one")]);
    assert.deepEqual([find.summary, at()], ["1 of 2", "m0"]);
    find.dismiss();
    const { told } = chat;
    show([message("m9", "fox nine")]);
    assert.deepEqual([find.hits, chat.told], [[], told]);
});

test("a message is searched when it is complete", () => {
    const chat = withItems([message("m1", "fox one")], {});
    const { find, route, scheduler } = chat;
    searchFor(find, "fox");
    const { told } = chat;
    route({ event: "messageStart", itemID: "a", role: "agent" }, { event: "messageDelta", itemID: "a", text: "a fox and " });
    scheduler.advance(1000);
    route({ event: "messageDelta", itemID: "a", text: "another fox" });
    scheduler.advance(1000);
    assert.equal(chat.store.items.length, 2);
    assert.equal(chat.told, told, "no work for the text that streams in");
    route({ event: "messageEnd", itemID: "a", stopReason: "end_turn" });
    assert.equal(find.summary, "1 of 3");
});

test("a tool call is searched when it settles, and with the longer text once the user was asked about it", () => {
    const { find, route, store } = withItems([message("m1", "fox one")], {});
    find.scope = ALL;
    searchFor(find, "fox");
    route({ event: "toolCall", toolCall: { id: "c", title: "fox hunt", kind: "search", status: "in_progress", contentText: "" } });
    assert.equal(find.hits.length, 1);
    route({ event: "toolCallUpdate", update: { id: "c", status: "completed", rawOutput: `${"x".repeat(5000)} fox` } });
    assert.deepEqual(places(find.hits), ["m1 body", "c title"]);
    route({ event: "permissionRequest", request: { id: "p", toolCallID: "c", title: "?", options: [{ id: "o", name: "Yes", kind: "allow_once" }] } });
    assert.equal(store.status.pendingPermissions.length, 1);
    assert.deepEqual(places(find.hits), ["m1 body", "c title", "c output"]);
});

test("a card shows as much of a tool call as the find looks through, as long as the conversation is shown", () => {
    const { store, show } = withItems([call("c", {})]);
    const ask = (...ids) => store.state.set({ pendingPermissions: ids.map((id) => ({ id: `p-${id}`, toolCallID: id, options: [] })) });
    ask("c", "d");
    ask("d");
    ask("d", undefined);
    assert.deepEqual(["c", "d", undefined].map((id) => store.state.wasAsked(id)), [true, true, false]);
    show([call("c", { title: "another" })]);
    assert.equal(store.state.wasAsked("c"), false);
    ask("d");
    store.state.replaceAll([]);
    assert.equal(store.state.wasAsked("d"), true, "the question is there still");
});

test("a message with a new id keeps its hits, and the reader their place", () => {
    const { find, route, at } = withItems([message("m1", "fox one")], {});
    searchFor(find, "fox");
    route({ event: "messageReceived", message: { id: "local-1", role: "local", text: "a fox" } });
    find.next();
    assert.equal(at(), "local-1");
    route({ event: "messageIDConfirmed", localID: "local-1", serverID: "srv-9" });
    assert.deepEqual([find.hits.map(({ itemID: id }) => id), at()], [["m1", "srv-9"], "srv-9"]);
});

test("a message that was edited is searched in its new text", () => {
    const { find, store } = withItems([message("m1", "fox one"), message("m2", "dog")]);
    searchFor(find, "fox");
    store.state.update(1, decoded([message("m2", "a fox")])[0]);
    assert.deepEqual(find.hits.map(({ itemID: id, range }) => [id, range.start]), [["m1", 0], ["m2", 2]]);
    store.state.update(0, decoded([message("m1", "one **fox**")])[0]);
    assert.deepEqual(find.hits.map(({ range }) => range.start), [4, 2]);
});

test("the reader is moved for a search, a step and another conversation, and not for a message that comes or goes", () => {
    const { find, store, show, route } = withItems([message("m1", "fox one")], {});
    let last = find.moves;
    const isMoved = () => { const { moves } = find; const is = moves !== last; last = moves; return is; };
    searchFor(find, "fox");
    assert.equal(isMoved(), true);
    find.next();
    assert.equal(isMoved(), true, "also onto the only hit");
    find.options = { caseSensitive: true };
    assert.equal(isMoved(), true);
    route({ event: "messageReceived", message: { id: "m2", role: "remote", text: "a fox" } });
    store.state.remove(0);
    assert.deepEqual([isMoved(), find.current.itemID], [false, "m2"]);
    show([message("m9", "fox nine")]);
    assert.equal(isMoved(), true);
});

test("what a view does not draw is left out", () => {
    const { find } = withItems();
    find.limitTo((item, field) => item.type !== "file" && field !== "title");
    find.scope = ALL;
    searchFor(find, "fox");
    assert.deepEqual(places(find.hits), ["m1 body", "t1 body", "c1 body", "m2 body", "m2 body", "s1 caption"]);
    assert.equal(find.hits[0].snippet, undefined, "nobody sees it, and it takes long to make");
});

test("a deleted message loses its hits", () => {
    const { find, store } = withItems();
    searchFor(find, "quick");
    const index = store.items.findIndex((item) => itemID(item) === "m1");
    store.state.update(index, { type: "message", message: { ...store.items[index].message, deleted: true } });
    assert.equal(find.summary, "No matches");
    store.state.remove(index);
    assert.equal(find.summary, "No matches");
});

test("the bar takes the keyboard for the reader, and is asked for it once", () => {
    const { find } = withItems();
    find.present(false);
    assert.deepEqual([find.isPresented, find.focusRequests], [true, 0]);
    find.present();
    assert.deepEqual([find.focusRequests, find.focusHonored], [1, 0]);
    find.markFocusHonored();
    assert.equal(find.focusHonored, 1);
});

// MARK: - Regular expressions

/** A chat whose find looks for a regular expression. */
function withExpression(items, properties) {
    const chat = withItems(items, properties);
    chat.find.options = { regularExpression: true };
    chat.type = (query) => { chat.find.query = query; };
    return chat;
}

test("a regular expression is searched for when the reader presses Return, and not before", () => {
    const chat = withExpression();
    const { find, give, scheduler, store } = chat;
    assert.equal(find.summary, "");
    chat.type("f.x");
    scheduler.advance(10_000);
    assert.deepEqual([find.summary, find.hits, scheduler.waiting], ["Press Return", [], []]);
    find.next();
    assert.equal(find.summary, "1 of 5");
    find.next();
    assert.equal(find.summary, "2 of 5");
    chat.type("f.");
    assert.deepEqual([find.summary, find.hits, find.current, find.hitsIn("m1")], ["Press Return", [], undefined, []], "the old hits go");
    assert.equal(find.canSearchOn, true);
    chat.type("f(");
    assert.deepEqual([find.summary, find.canSearchOn], ["Invalid expression", false], "at once, as nothing has to run for it");
    find.previous();
    assert.deepEqual([find.summary, find.canSearchOn], ["Invalid expression", false]);
    give("search", "f.x"); // by the host
    store.channels.stop();
    store.channels.start({ search: "f.x" });
    scheduler.advance(10_000);
    assert.equal(find.summary, "Press Return");
    find.next();
    assert.equal(find.summary, "1 of 5");
    chat.type("");
    assert.deepEqual([find.summary, find.hits, find.canSearchOn], ["", [], false]);
});

test("an option or another scope waits for Return as well, and without the expression the search runs at once", () => {
    const { find, type, scheduler } = withExpression();
    type("Fox");
    find.next();
    find.options = { regularExpression: true, caseSensitive: true };
    assert.equal(find.summary, "Press Return");
    find.next();
    assert.equal(find.summary, "1 of 2");
    find.scope = ALL;
    assert.equal(find.summary, "Press Return");
    find.options = {};
    assert.equal(find.summary, "1 of 8");
    find.query = "fo";
    find.options = { regularExpression: true };
    assert.deepEqual([find.summary, scheduler.waiting], ["Press Return", []], "nor does the pause of the typing run it");
});

test("what comes later is not searched for a regular expression before the next Return", () => {
    const chat = withExpression([message("m1", "fox one"), message("m2", "dog")], {});
    const { find, route, store } = chat;
    chat.type("f.x");
    find.next();
    route({ event: "messageStart", itemID: "a", role: "agent" }, { event: "messageDelta", itemID: "a", text: "a fox and " });
    assert.equal(find.summary, "1 of 1", "a message that is arriving is never searched");
    route({ event: "messageEnd", itemID: "a", stopReason: "end_turn" });
    assert.deepEqual([find.summary, find.hitsIn("a")], ["1 of 1 so far", []]);
    store.state.update(1, message("m2", "a fox"));
    assert.equal(find.hits.length, 1);
    find.next();
    assert.deepEqual([find.summary, places(find.hits)], ["2 of 3", ["m1 body", "m2 body", "a body"]], "it goes on with them, and steps");
    store.state.update(0, message("m1", "one fox"));
    assert.deepEqual([find.summary, chat.at()], ["1 of 2 so far", "m2"], "a hit in another text is no hit");
    store.state.update(0, message("m1", ""));
    assert.equal(find.summary, "1 of 2", "nothing is left to search");
});

test("another conversation waits for Return, and shows then its first hit", () => {
    const { find, type, show, at } = withExpression();
    type("f.x");
    find.next();
    find.next();
    show([message("n1", "one"), message("n2", "fox"), message("n3", "fox")]);
    assert.deepEqual([find.summary, find.hits], ["No matches so far", []]);
    const { moves } = find;
    find.next();
    assert.deepEqual([find.summary, at(), find.moves > moves], ["1 of 2", "n2", true]);
});

test("a search for a regular expression stops after a second, and each Return goes on", () => {
    const texts = ["a fox", "dog", "cat", "fox", "cow", "fox", "hen", "rat", "fox", "owl"];
    const { find, type, scheduler, at } = withExpression(texts.map((text, index) => message(`m${index}`, text)));
    let time = 0;
    scheduler.elapsed = () => { time += 300; return time; }; // for each text
    type("f.x");
    find.next();
    assert.deepEqual([find.summary, places(find.hits)], ["1 of 2 so far", ["m0 body", "m3 body"]], "the first four");
    find.previous();
    assert.deepEqual([find.summary, at()], ["3 of 3 so far", "m5"], "around the end of what is known now");
    find.next();
    assert.deepEqual([find.summary, at()], ["4 of 4", "m8"]);
    const before = time;
    find.next();
    assert.deepEqual([find.summary, time], ["1 of 4", before], "a step in a finished search costs nothing");

    scheduler.elapsed = () => { time += 5_000; return time; };
    type("o.l");
    for (let press = 1; press < 10; press += 1) {
        find.next();
        assert.equal(find.summary, "No matches so far", "one text for each Return at least");
    }
    find.next();
    assert.deepEqual([find.summary, at()], ["1 of 1", "m9"]);
    find.options = {};
    searchFor(find, "fox");
    assert.equal(find.summary, "1 of 4", "another search is not stopped");
});

// MARK: - The channel

test("a search of the host shows the bar and leaves the keyboard, and an empty one ends it", () => {
    const { find, give, logger, scheduler } = withItems();
    let told = 0;
    for (const text of ["f", "fo", "fox"]) give("search", text);
    find.subscribe(() => { told += 1; });
    assert.deepEqual([find.isPresented, find.hits], [true, []]);
    scheduler.advance(150);
    assert.equal(told, 1, "one search for all that came at once");
    assert.deepEqual([find.isPresented, find.query, find.summary, find.focusRequests], [true, "fox", "1 of 5", 0]);
    give("search", undefined);
    give("search", null);
    assert.equal(logger.messages.length, 0);
    give("search", 42);
    give("search", 42);
    assert.deepEqual([find.isPresented, find.query], [true, "fox"]);
    assert.deepEqual(logger.messages.map(({ level }) => level), ["warning"]);
    for (const empty of ["", "  "]) {
        give("search", "fox");
        give("search", empty);
        assert.deepEqual([find.isPresented, find.query, find.hits], [false, "", []]);
    }
});

test("the same search again does not open a bar that the reader has closed", () => {
    const { find, give } = withItems();
    give("search", "fox");
    find.dismiss();
    give("search", "fox");
    assert.deepEqual([find.isPresented, find.query], [false, ""]);
    give("search", "");
    give("search", "fox");
    assert.deepEqual([find.isPresented, find.query], [true, "fox"]);
});

test("without the find bar the hits of the host's search are marked still", () => {
    const { find, give, scheduler } = withItems(ITEMS, { readOnly: true, showFindBar: false });
    give("search", "fox");
    scheduler.advance(150);
    assert.deepEqual([find.isPresented, find.hits.length], [false, 5]);
});

test("a search that is there first applies to the conversation that comes", () => {
    const { store, scheduler } = make({ properties: { readOnly: true } });
    store.channels.start({ search: "fox" });
    assert.deepEqual([store.find.query, store.find.hits], ["fox", []]);
    scheduler.advance(150);
    store.channels.receive("content", { version: 1, items: ITEMS });
    assert.equal(store.find.summary, "1 of 5");
});

test("a chat that goes away does not search, and does so when it is back", () => {
    const { find, give, store, scheduler } = withItems();
    find.query = "fox";
    store.channels.stop();
    assert.deepEqual([scheduler.waiting, find.hits, find.summary], [[], [], ""]);
    give("search", "quick");
    assert.equal(find.query, "fox");
    store.channels.start({});
    scheduler.advance(150);
    assert.equal(find.summary, "1 of 5");
});

test("the find bar is shown unless showFindBar is false", () => {
    const logger = { log() {} };
    assert.deepEqual([{}, { showFindBar: false }, { showFindBar: "no" }].map((properties) => chatConfiguration(properties, logger).showFindBar),
        [true, false, true]);
});
