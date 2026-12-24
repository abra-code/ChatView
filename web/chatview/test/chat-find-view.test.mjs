// Tests for the find of a web chat on screen: its bar and keys (src/view/ChatFindBar.js), its marks
// (ChatFindMarks.js), and how the reader is brought to a hit (ChatTranscriptView.js). What it finds: chat-find.test.mjs.

import { test, beforeEach } from "node:test";
import assert from "node:assert/strict";
import { installChatPage, openTranscript, settled, textOf } from "./chat-page.mjs";
import { openChat } from "./chat-whole.mjs";

// What a browser has and the test page has not: highlights, ranges, and where things are.
let page, highlights, rects;
beforeEach(() => {
    page = installChatPage();
    highlights = new Map();
    rects = { hit: { top: 50, bottom: 60, left: 0, right: 10 } };
    globalThis.CSS = { highlights, supports: () => true };
    globalThis.Highlight = class extends Set {};
    globalThis.getComputedStyle = () => ({ direction: "ltr", overflowY: rects.isStyled === false ? "visible" : "auto" });
    document.createRange = () => ({ setStart() {}, setEnd() {}, getBoundingClientRect: () => rects.hit });
});

const message = (id, text) => ({ type: "message", message: { id, role: "agent", text } });
const ITEMS = [
    message("m1", "A **fox** and a fox"),
    { type: "thought", message: { id: "t", role: "agent", text: "thought fox" } },
    { type: "toolCall", toolCall: { id: "c", title: "Find a fox", kind: "search", status: "completed", contentText: "body fox", rawInput: "input fox",
        rawOutput: "output fox" } },
    { type: "system", id: "s", text: "system fox" },
    { type: "error", id: "e", text: "error fox" },
    { type: "sessionEvent", sessionEvent: { id: "v", kind: "resumed", model: "fox" } },
    { type: "image", id: "i", role: "agent", image: { url: "https://example.test/fox.png", alt: "fox" }, caption: "fox" },
    { type: "file", file: { id: "f", role: "remote", name: "fox.pdf", kind: "file" } },
    { type: "memberEvent", memberEvent: { id: "j", kind: "joined", subjectName: "Fox" } },
    { type: "callEvent", callEvent: { id: "k", kind: "completed" } },
];

/** A chat in the page that shows these items in a view 100 high. */
async function placed({ items = ITEMS, properties } = {}) {
    const chat = await openChat({ properties });
    chat.bar = chat.one(".rt-find-bar");
    chat.search = chat.one(".rt-find-field");
    Object.assign(chat.scroller, { scrollHeight: 1000, clientHeight: 100 });
    page.resized(chat.scroller);
    chat.scroller.getBoundingClientRect = () => ({ top: 0, bottom: 100, left: 0, right: 100 });
    chat.set = (name, value) => chat.store.channels.receive(name, value);
    chat.key = (key, more, on = chat.scroller) => on.fire("keydown", { key, ...more });
    chat.find = async (query) => {
        chat.search.value = query;
        chat.search.fire("input");
        await chat.step();
    };
    chat.step = async () => {
        chat.key("Enter", {}, chat.search);
        await settled();
    };
    /** The user has stopped typing. */
    chat.pause = async () => {
        chat.scheduler.advance(200);
        await settled();
    };
    chat.include = (name) => chat.one(".rt-find-menu").children.find((item) => textOf(item) === name).fire("click");
    chat.set("content", { version: 1, items });
    await settled();
    chat.scroller.scrollTop = 0;
    return chat;
}

/** A store and its transcript alone. */
const makeView = () => openTranscript();

/** What has the keyboard: not the node itself, as a failed comparison would print the whole page. */
const focused = () => document.activeElement?.className.split(" ")[0];
/** The marked words, with some of what is around each. */
const markedIn = (name) => [...highlights.get(name) ?? []].map(({ startContainer, startOffset, endContainer, endOffset }) => {
    assert.ok(startContainer === endContainer);
    return `${startContainer.data.slice(0, startOffset)}[${startContainer.data.slice(startOffset, endOffset)}]`;
});
const all = () => markedIn("rt-find-match");
const current = () => markedIn("rt-find-current");

test("the hits in every row that can be searched are marked where the text is", async () => {
    const chat = await placed({ properties: { surfaces: { thoughts: "inline" } } });
    await chat.find("fox");
    assert.deepEqual(all(), ["[fox]", " and a [fox]", "system [fox]", "error [fox]", "Resumed with [fox]"], "not what is not drawn");
    chat.include("Include Thoughts");
    chat.include("Include Tool Calls");
    await settled();
    assert.equal(textOf(chat.one(".rt-find-summary")), "1 of 10");
    assert.equal(all().length, 7, "the card is folded");
    chat.one(".cv-tool-header").fire("click");
    page.resized(chat.scroller);
    await settled();
    assert.deepEqual(all().slice(-3).map((text) => text.split(" ")[0]).sort(), ["body", "input", "output"]);
    await chat.find("and");
    assert.deepEqual(all(), [" [and]"]);
    chat.key("Escape", {}, chat.search);
    await settled();
    assert.deepEqual([all(), current()], [[], []]);
});

test("a step unfolds what the hit is in", async () => {
    const chat = await placed();
    await chat.find("fox");
    chat.include("Include Thoughts");
    chat.include("Include Tool Calls");
    await settled();
    const seen = [];
    for (let step = 0; step < 10; step += 1) {
        seen.push(current()[0]);
        assert.equal(current().length, 1);
        await chat.step();
    }
    assert.deepEqual(seen, ["[fox]", " and a [fox]", "thought [fox]", "Find a [fox]", "body [fox]", "input [fox]", "output [fox]",
        "system [fox]", "error [fox]", "Resumed with [fox]"]);
    chat.one(".cv-tool-header").fire("click");
    for (let step = 0; step < 4; step += 1) await chat.step();
    assert.deepEqual(current(), ["body [fox]"], "also one that the reader has folded again");
    assert.deepEqual([chat.one(".cv-tool-header").getAttribute("aria-expanded"), chat.all(".cv-found").length], ["true", 1]);
});

test("a row that is drawn anew is marked anew", async () => {
    const chat = await placed({ items: [message("a", "fox one"), message("b", "two")] });
    await chat.find("fox");
    const [before] = highlights.get("rt-find-match");
    chat.set("append", message("c", "a fox"));
    await settled();
    assert.deepEqual(all(), ["[fox]", "a [fox]"]);
    assert.ok(highlights.get("rt-find-match").has(before), "the others stay as they are");
    chat.set("content", { version: 1, items: [message("a", "one fox")] });
    await settled();
    assert.deepEqual([all(), current()], [["one [fox]"], ["one [fox]"]]);
});

test("all rows are marked anew for another conversation with the same hits", async () => {
    const { store } = await makeView();
    const items = [{ type: "message", message: { id: "m", role: "agent", text: "a fox" } }];
    store.state.replaceAll(items);
    store.find.query = "fox";
    store.find.settle();
    await settled();
    const [before] = highlights.get("rt-find-match");
    store.state.replaceAll(structuredClone(items));
    await settled();
    const [after, ...others] = highlights.get("rt-find-match");
    assert.deepEqual([before !== after, others.length], [true, 0]);
});

test("a row that is another node now is marked, also with the same text", async () => {
    const { store, view } = await makeView();
    const at = (role) => ({ type: "message", message: { id: "m", role, text: "a fox" } });
    store.state.append(at("agent"));
    store.find.query = "fox";
    store.find.settle();
    await settled();
    const [before] = highlights.get("rt-find-match");
    store.state.update(0, at("local"));
    await settled();
    const [after, ...others] = highlights.get("rt-find-match");
    assert.deepEqual([before !== after, others.length, view.node.querySelectorAll(".cv-found").length], [true, 0, 1]);
});

test("the reader is brought to a hit, and to one in view without a movement", async () => {
    const chat = await placed({ items: [message("a", "fox one"), message("b", "fox two")] });
    chat.scroller.scrollTop = 900;
    await chat.find("fox");
    assert.equal(chat.scroller.scrollTop, 900);
    assert.ok(chat.one(".cv-latest").classList.contains("cv-latest-shown"), "what arrives does not take it out of view");
    rects.hit = { top: -400, bottom: -380, left: 0, right: 10 };
    await chat.step();
    assert.equal(chat.scroller.scrollTop, 900 - 390 - 50, "to the middle");
    chat.set("append", message("c", "a fox"));
    await settled();
    assert.equal(chat.scroller.scrollTop, 460, "not for a message that comes");
});

test("the reader is brought to the hit when the chat has its look", async () => {
    rects.isStyled = false;
    rects.hit = { top: 300, bottom: 310, left: 0, right: 10 };
    const chat = await placed({ items: [message("a", "fox one"), message("b", "fox two")] });
    const before = chat.scroller.scrollTop;
    await chat.find("fox");
    assert.equal(chat.scroller.scrollTop, before);
    rects.isStyled = true;
    page.resized(chat.scroller); // the look has given it another size
    await settled();
    assert.notEqual(chat.scroller.scrollTop, before);
});

test("a long line of code is moved to the side", async () => {
    const chat = await placed({ items: [message("a", "```\nlong fox\n```")] });
    const box = chat.one(".rt-code-block");
    Object.assign(box, { scrollLeft: 0, scrollWidth: 900, clientWidth: 100, getBoundingClientRect: () => ({ left: 0, right: 100 }) });
    rects.hit = { top: 50, bottom: 60, left: 500, right: 520 };
    await chat.find("fox");
    assert.equal(box.scrollLeft, 460);
});

test("the keys open the bar, step, and close it, and the keyboard goes back", async () => {
    const chat = await placed();
    const composer = chat.field;
    const isMac = { metaKey: true };
    assert.equal(chat.bar.hidden, true);
    assert.equal(chat.key("f", { ...isMac, ctrlKey: false }).defaultPrevented || chat.key("f", { ctrlKey: true }).defaultPrevented, true);
    assert.deepEqual([chat.bar.hidden, focused()], [false, "rt-find-field"]);
    chat.search.fire("focus", { relatedTarget: composer });
    chat.key("Escape", {}, chat.search);
    assert.deepEqual([chat.bar.hidden, focused()], [true, "cv-field"]);

    chat.set("search", "fox");
    assert.deepEqual([chat.bar.hidden, chat.search.value, focused()], [false, "fox", "cv-field"], "the host does not take the keyboard");
    const event = chat.key("Escape", {}, composer);
    assert.deepEqual([chat.bar.hidden, focused(), event.defaultPrevented], [true, "cv-field", true]);
    chat.key("f", isMac);
    chat.key("f", { ctrlKey: true });
    chat.search.fire("focus", { relatedTarget: composer });
    composer.disabled = true;
    chat.key("Escape", {}, chat.search);
    assert.equal(focused(), "cv-scroller", "when it takes no keys now");
    chat.set("search", "a fox");
    chat.search.focus();
    chat.search.fire("focus", {});
    chat.key("Escape", {}, chat.search);
    assert.equal(focused(), "cv-scroller", "when it was nowhere in the chat");
    chat.set("search", "the fox");
    chat.key("Escape", { defaultPrevented: true });
    assert.equal(chat.bar.hidden, false, "something else has taken the key");
});

test("a bar that was closed from elsewhere in the chat does not send the keyboard back there the next time", async () => {
    const chat = await placed();
    const composer = chat.field;
    chat.key("f", { metaKey: true });
    chat.key("f", { ctrlKey: true });
    chat.search.fire("focus", { relatedTarget: composer });
    composer.focus();
    chat.key("Escape", {}, composer);
    assert.deepEqual([chat.bar.hidden, focused()], [true, "cv-field"]);
    chat.set("search", "fox");
    chat.search.focus();
    chat.search.fire("focus", {});
    chat.key("Escape", {}, chat.search);
    assert.equal(focused(), "cv-scroller", "after an Escape in the composer");

    chat.set("search", "a fox");
    chat.search.fire("focus", { relatedTarget: composer });
    chat.set("search", ""); // the host closes it
    chat.set("search", "the fox");
    chat.search.focus();
    chat.search.fire("focus", { relatedTarget: document.createElement("input") });
    chat.key("Escape", {}, chat.search);
    assert.equal(focused(), "cv-scroller", "when it comes from outside the chat");
});

test("the arrow keys go through all of the menu", async () => {
    const chat = await placed();
    const menu = chat.one(".rt-find-menu");
    const items = menu.querySelectorAll(".rt-find-menu-item");
    assert.deepEqual(items.map((item) => textOf(item)),
        ["Match Case", "Whole Words", "Match Diacritics", "Regular Expression", "Include Thoughts", "Include Tool Calls"]);
    chat.set("search", "fox");
    chat.one(".rt-find-options").fire("click");
    const press = (key) => { chat.key(key, {}, document.activeElement); return items.indexOf(document.activeElement); };
    items[3].focus();
    assert.deepEqual(["ArrowDown", "ArrowDown", "ArrowDown", "ArrowUp", "Home", "End"].map(press), [4, 5, 0, 5, 0, 5]);
    items[4].fire("click");
    assert.deepEqual([menu.hidden, items[4].getAttribute("aria-checked"), items[5].getAttribute("aria-checked"), focused()],
        [true, "true", "false", "rt-find-field"]);
});

test("without showFindBar there is no bar and no key, and the search of the host is marked", async () => {
    const chat = await placed({ properties: { showFindBar: false } });
    assert.ok(!chat.bar);
    chat.key("f", { metaKey: true });
    chat.key("f", { ctrlKey: true });
    chat.set("search", "fox");
    await chat.pause();
    assert.equal(all().length, 5);
});

test("a chat that leaves the page takes its marks and its open menu along", async () => {
    const chat = await placed();
    await chat.find("fox");
    chat.one(".rt-find-options").fire("click");
    chat.leave();
    assert.deepEqual([all(), current(), chat.one(".rt-find-menu").hidden], [[], [], true]);
    await chat.comeBack();
    assert.equal(all().length, 5, "and brings the marks back");
});

test("the look of the current row goes when the chat leaves the page, also from the only row", async () => {
    const chat = await placed({ items: [message("a", "fox")] });
    await chat.find("fox");
    const count = () => chat.all(".cv-found").length;
    assert.equal(count(), 1);
    chat.leave();
    assert.equal(count(), 0);
    await chat.comeBack();
    assert.equal(count(), 1);
});

test("a change of a row without hits does not go through all rows", async () => {
    const { store, view } = await makeView();
    const at = (id, text) => ({ type: "message", message: { id, role: "agent", text } });
    const thought = (text) => ({ type: "thought", message: { id: "t", role: "agent", text } });
    for (const item of [at("a", "a fox"), at("b", "dog"), thought("fox")]) store.state.append(item);
    store.find.query = "fox";
    store.find.settle();
    await settled();
    let passes = 0;
    Object.defineProperty(view.node, "isConnected", { get: () => { passes += 1; return true; } }); // each pass asks for it
    const passesAfter = async (action) => { passes = 0; action(); await settled(); return passes; };
    assert.equal(await passesAfter(() => store.state.append(at("c", "cat"))), 0, "added");
    assert.equal(await passesAfter(() => store.state.update(1, at("b", "two dogs"))), 0, "another text");
    assert.equal(await passesAfter(() => store.state.update(2, thought("two foxes"))), 0, "not searched");
    assert.equal(await passesAfter(() => store.state.remove(1)), 0, "removed");
    const read = { type: "message", message: { ...at("a", "a fox").message, status: "read" } };
    assert.equal(await passesAfter(() => store.state.update(0, read)), 1, "with a hit");
    assert.equal(await passesAfter(() => store.state.update(0, at("a", "cow"))), 1, "that had a hit");
    assert.deepEqual(all(), []);
});

test("the bar says that a regular expression waits for Return", async () => {
    const chat = await placed();
    chat.set("search", "f.x");
    chat.one(".rt-find-menu").children.find((item) => textOf(item) === "Regular Expression").fire("click");
    const summary = () => textOf(chat.one(".rt-find-summary"));
    await chat.pause();
    assert.deepEqual([summary(), all()], ["Press Return", []]);
    await chat.step();
    assert.deepEqual([summary(), all().length], ["1 of 5", 5]);
    chat.set("append", message("n", "fix"));
    await settled();
    assert.deepEqual([summary(), all().length], ["1 of 5 so far", 5]);
});

test("the buttons run a search for a regular expression, for a keyboard without Return", async () => {
    const chat = await placed({ items: [message("a", "fox one"), message("b", "two"), message("c", "a fox")] });
    const [previous, next] = [".rt-find-previous", ".rt-find-next"].map((name) => chat.one(name));
    const areOff = () => [previous.disabled, next.disabled];
    const type = (query) => { chat.search.value = query; chat.search.fire("input"); };
    const press = async (button) => { button.focus(); button.fire("click"); await settled(); };
    chat.set("search", "f.x");
    assert.deepEqual(areOff(), [true, true], "a text is searched by itself");
    chat.one(".rt-find-menu").children.find((item) => textOf(item) === "Regular Expression").fire("click");
    assert.deepEqual(areOff(), [false, false]);
    await press(next);
    assert.deepEqual([textOf(chat.one(".rt-find-summary")), areOff(), focused()], ["1 of 2", [false, false], "rt-find-button"]);
    type("f(");
    assert.deepEqual([textOf(chat.one(".rt-find-summary")), areOff()], ["Invalid expression", [true, true]]);
    type("z.");
    await press(previous);
    assert.deepEqual([textOf(chat.one(".rt-find-summary")), areOff(), focused()], ["No matches", [true, true], "rt-find-field"],
        "nothing is left to do");
    chat.set("append", message("d", "zoo"));
    await settled();
    assert.deepEqual([textOf(chat.one(".rt-find-summary")), areOff()], ["No matches so far", [false, false]]);
    chat.ctx.enabled.isEnabled = false;
    chat.set("search", "zo");
    assert.deepEqual(areOff(), [true, true], "in a disabled view");
    chat.ctx.enabled.isEnabled = true;
    assert.deepEqual(areOff(), [false, false]);
});

test("a browser without highlights finds and scrolls all the same", async () => {
    delete globalThis.Highlight;
    globalThis.CSS = {};
    rects.hit = { top: 300, bottom: 310, left: 0, right: 10 };
    const chat = await placed();
    const before = chat.scroller.scrollTop;
    await chat.find("fox");
    assert.deepEqual([textOf(chat.one(".rt-find-summary")), chat.scroller.scrollTop !== before], ["1 of 5", true]);
});

test("the card of a call that was asked about shows as much when its row is made anew", async () => {
    const { store, view } = await makeView();
    const rawOutput = `${"x".repeat(5000)}fox`;
    const item = { type: "toolCall", toolCall: { id: "c", title: "Run", kind: "execute", status: "completed", contentText: "", rawOutput } };
    store.state.append(item);
    store.state.set({ pendingPermissions: [{ id: "p", toolCallID: "c", options: [] }] });
    store.state.set({ pendingPermissions: [] });
    store.state.remove(0);
    store.state.append(item);
    const [card] = view.node.querySelectorAll(".cv-tool");
    card.children[0].fire("click");
    assert.ok(textOf(card).endsWith("xfox"));
    store.find.scope = { toolCalls: true };
    store.find.query = "fox";
    store.find.settle();
    assert.equal(store.find.hits.length, 1);
});
