// Tests for replies and editing in a chat between people (src/view/ChatReply.js): from the menu of a message to the bar
// above the composer and what is sent, and from the quote in a reply back to the original.

import { test, beforeEach } from "node:test";
import assert from "node:assert/strict";
import { installChatPage, settled, shownText as textOf } from "./chat-page.mjs";
import { openChat } from "./chat-whole.mjs";

beforeEach(() => { installChatPage(); });

const message = (id, fields) => ({ type: "message", message: { id, role: "remote", senderID: "ann", text: `text ${id}`, ...fields } });
const own = (id, fields) => message(id, { role: "local", senderID: "me", ...fields });
const picture = { type: "image", id: "p", role: "remote", senderID: "ann", image: { url: "https://a.example/p.png", alt: "A cat" } };
const file = { type: "file", file: { id: "f", role: "remote", senderID: "bob", name: "a.txt", kind: "file", transferStatus: "completed" } };
const participants = [{ id: "me", name: "Me", isSelf: true }, { id: "ann", name: "Ann" }];

/** A chat in the page with these items. */
async function shown(items, { properties, capabilities = ["replies", "messageIdentity", "deletion"] } = {}) {
    const all = { appearance: { alignment: "dual" }, features: { replies: true }, ...properties };
    const chat = await openChat({ properties: all, capabilities });
    let count = 0;
    chat.load = (list) => {
        const line = { type: "system", id: `line ${count += 1}`, text: "A line" }; // the same content twice is loaded once
        chat.store.channels.receive("content", { version: 1, items: [...list, line], participants });
        return settled();
    };
    chat.box = (index) => chat.all(".cv-held").at(index);
    chat.bar = () => chat.one(".cv-replying").children.map(textOf).join("");
    chat.rows = () => chat.one(".cv-menu")?.children ?? [];
    chat.entries = (index) => {
        if (chat.one(".cv-menu")) chat.press("Escape");
        chat.box(index).fire("contextmenu");
        return chat.rows().map(textOf);
    };
    chat.choose = (index, title) => {
        chat.entries(index);
        chat.rows().find((row) => textOf(row) === title).click();
    };
    chat.reply = (index) => chat.choose(index, "Reply");
    chat.edit = (index) => chat.choose(index, "Edit");
    chat.write = (text) => {
        chat.type(text);
        chat.send.click();
        return settled();
    };
    chat.edits = () => chat.transport.sent.filter(({ command }) => command === "editMessage").map(({ itemID, newText }) => [itemID, newText]);
    chat.sent = () => chat.transport.sent.filter(({ command }) => command === "sendMessage").map(({ text, replyTo }) => [text, replyTo]);
    await chat.load(items);
    return chat;
}

// MARK: - The reply

test("a message, a picture and a file can be answered, where the document and the transport allow it", async () => {
    const items = [message("a"), own("b"), message("c", { deleted: true }), picture, file];
    const entriesOf = async (options) => {
        const chat = await shown(items, options);
        const entries = [0, 1, 2, 3, 4].map((index) => chat.entries(index).filter((title) => title === "Reply").length);
        chat.leave();
        return entries.join("");
    };
    assert.equal(await entriesOf(), "11011");
    assert.equal(await entriesOf({ properties: { features: {} } }), "00000");
    assert.equal(await entriesOf({ capabilities: [] }), "00000");
    assert.equal(await entriesOf({ properties: { readOnly: true } }), "00000");
    assert.equal(await entriesOf({ properties: { input: { enabled: false } } }), "00000", "there is nothing to write into");
    const chat = await shown(items);
    chat.ctx.enabled.isEnabled = false;
    assert.deepEqual(chat.entries(0), []);
});

test("the entries are in the order of the other platforms", async () => {
    const features = { reactions: true, replies: true, deletion: true };
    const chat = await shown([own("a")], { properties: { features }, capabilities: ["replies", "reactions", "deletion"] });
    assert.deepEqual(chat.entries(0), ["React", "Reply", "Delete"]);
});

test("the bar says what is answered, and the next message is a reply, and only that", async () => {
    const chat = await shown([message("a", { text: "One\ntwo" }), picture, file]);
    assert.equal(chat.bar(), "");
    chat.reply(1);
    assert.equal(chat.bar(), "Replying to AnnA cat");
    chat.reply(2);
    assert.equal(chat.bar(), "Replyinga.txt", "nobody knows the name of this one");
    chat.reply(0);
    assert.equal(chat.bar(), "Replying to AnnOne two");
    assert.ok(document.activeElement === chat.field);
    await chat.write(" ");
    assert.equal(chat.bar(), "Replying to AnnOne two", "nothing was sent");
    await chat.write("yes");
    assert.equal(chat.bar(), "");
    await chat.write("more");
    assert.deepEqual(chat.sent(), [["yes", "a"], ["more", undefined]]);
    assert.deepEqual(chat.all(".cv-quote").map((node) => node.getAttribute("aria-label")), ["In reply to Ann: One two"]);
});

test("a reply is given up with its button, and the text stays", async () => {
    const chat = await shown([message("a")]);
    chat.reply(0);
    chat.field.value = "draft";
    const cancel = chat.one(".cv-replying-cancel");
    let isPrevented = false;
    cancel.fire("mousedown", { preventDefault() { isPrevented = true; } });
    cancel.focus();
    cancel.click();
    assert.deepEqual([isPrevented, chat.bar(), chat.field.value], [true, "", "draft"]);
    assert.ok(document.activeElement === chat.field);
    await chat.write("draft");
    assert.deepEqual(chat.sent(), [["draft", undefined]]);
});

test("the bar follows its message, and goes when that can no longer be answered", async () => {
    const items = [message("a"), own("b")];
    const chat = await shown(items);
    chat.reply(0);
    const edited = (id, newText) => ({ event: "messageEdited", itemID: id, newText, editedAt: "2026-01-01T10:00:00Z" });
    await chat.emit(edited("a", "new"), edited("b", "other"));
    assert.equal(chat.bar(), "Replying to Annnew");
    for (const end of [
        () => chat.emit({ event: "messageDeleted", itemID: "a" }),
        () => chat.load(items),
    ]) {
        await chat.load(items);
        chat.reply(0);
        assert.notEqual(chat.bar(), "");
        await end();
        assert.equal(chat.bar(), "");
    }
    await chat.load(items);
    chat.reply(0);
    chat.connect("messageIdentity"); // another transport, which knows no replies
    await settled();
    assert.equal(chat.bar(), "");
    await chat.write("yes");
    assert.deepEqual(chat.sent(), [["yes", undefined]]);
});

test("a message that gets its id from the server while it is answered is still the one", async () => {
    const chat = await shown([message("a")]);
    await chat.write("mine");
    const { localID } = chat.transport.sent.find(({ command }) => command === "sendMessage");
    chat.reply(1);
    await chat.emit({ event: "messageIDConfirmed", localID, serverID: "s1" });
    assert.match(chat.bar(), /mine$/);
    await chat.write("again");
    assert.deepEqual(chat.sent(), [["mine", undefined], ["again", "s1"]]);
});

test("so is one that the server has delivered already, and the copy of the chat goes", async () => {
    const chat = await shown([message("a")]);
    await chat.write("mine");
    chat.reply(1);
    await chat.emit({ event: "messageReceived", message: { id: "s1", role: "local", text: "mine" } });
    assert.equal(chat.all(".cv-held").length, 3);
    await chat.emit({ event: "messageIDConfirmed", localID: "user-1", serverID: "s1" });
    assert.equal(chat.all(".cv-held").length, 2);
    assert.match(chat.bar(), /mine$/);
    await chat.write("again");
    assert.deepEqual(chat.sent().at(-1), ["again", "s1"]);
    await chat.emit({ event: "messageIDConfirmed", localID: "a", serverID: "b" });
    chat.reply(1);
    await chat.emit({ event: "messageIDConfirmed", localID: "b", serverID: "c" });
    assert.match(chat.bar(), /mine$/, "another one changes nothing");
});

test("while there is no connection the bar waits with the field", async () => {
    const chat = await shown([message("a")], { capabilities: ["replies", "reportsConnectionState"] });
    assert.equal(chat.field.disabled, true);
    chat.reply(0);
    document.activeElement?.blur?.();
    assert.equal(chat.bar(), "Replying to Anntext a");
    await chat.emit({ event: "connectionStateChanged", state: "connected" });
    assert.deepEqual([chat.field.disabled, chat.bar()], [false, "Replying to Anntext a"]);
    assert.ok(document.activeElement === chat.field);
});

test("a long press selects no text where the only entry is Reply", async () => {
    const chat = await shown([message("a")]);
    const list = chat.one(".cv-list");
    assert.deepEqual(["messages", "files"].map((name) => list.classList.contains(`cv-menu-${name}`)), [true, true]);
});

// MARK: - Editing

const EDITING = { properties: { features: { replies: true, editing: true } }, capabilities: ["replies", "editing", "messageIdentity"] };

test("the user's own messages can be edited, where the document and the transport allow it", async () => {
    const items = [message("a"), own("b"), own("c", { deleted: true }), { ...picture, role: "local", senderID: "me" }, own("d")];
    const entriesOf = async (options) => {
        const chat = await shown(items, options);
        const entries = [0, 1, 2, 3, 4].map((index) => chat.entries(index).join(" "));
        chat.leave();
        return entries;
    };
    assert.deepEqual(await entriesOf(EDITING), ["Reply", "Reply Edit", "", "Reply", "Reply Edit"]);
    const { properties, capabilities } = EDITING;
    for (const options of [
        { capabilities }, { properties, capabilities: ["replies"] }, { capabilities, properties: { ...properties, readOnly: true } },
        { capabilities, properties: { ...properties, input: { enabled: false } } },
    ]) assert.equal((await entriesOf(options)).join().includes("Edit"), false);
    const chat = await shown(items, EDITING);
    chat.ctx.enabled.isEnabled = false;
    assert.deepEqual(chat.entries(1), []);
});

test("the field has the text of the message, Send changes it, and then the user goes on with what they wrote", async () => {
    const chat = await shown([own("a", { text: "**One** " }), message("b")], EDITING);
    chat.field.value = "draft";
    chat.edit(0);
    assert.deepEqual([chat.bar(), chat.field.value, chat.field.selection], ["Editing message", "**One** ", [8, 8]]);
    assert.equal(chat.one(".cv-replying-cancel").getAttribute("aria-label"), "Cancel editing");
    assert.ok(document.activeElement === chat.field);
    await chat.write(" Two ");
    assert.deepEqual([chat.edits(), chat.sent(), chat.bar(), chat.field.value], [[["a", "Two"]], [], "", "draft"]);
    assert.equal(textOf(chat.box(0).querySelectorAll(".cv-bubble")[0]), "One", "until the server says so");
    chat.edit(0);
    await chat.write("**One**");
    assert.equal(chat.edits().length, 1, "nothing is another text");
    await chat.write("new");
    assert.deepEqual(chat.sent(), [["new", undefined]]);
});

test("editing ends with its button, a reply, another conversation, and with the message", async () => {
    const items = [own("a"), message("b")];
    for (const [name, end, bar] of [
        ["button", (chat) => chat.one(".cv-replying-cancel").click(), ""],
        ["reply", (chat) => chat.reply(1), "Replying to Anntext b"],
        ["load", (chat) => chat.load(items), ""],
        ["delete", (chat) => chat.emit({ event: "messageDeleted", itemID: "a" }), ""],
        ["no editing", (chat) => { chat.connect("replies", "messageIdentity"); return settled(); }, ""],
        ["transport", (chat) => { chat.connect("messageIdentity"); return settled(); }, ""],
    ]) {
        const chat = await shown(items, EDITING);
        chat.field.value = "draft";
        chat.edit(0);
        chat.field.value = "changed";
        chat.field.fire("input");
        await end(chat);
        assert.deepEqual([chat.bar(), chat.field.value], [bar, "draft"], name);
        await chat.write("new");
        assert.deepEqual([chat.edits(), chat.sent().length], [[], 1], name);
        chat.leave();
    }
});

test("Edit chosen for a message that is gone by then changes nothing", async () => {
    const chat = await shown([own("a")], EDITING);
    chat.field.value = "draft";
    chat.entries(0);
    const edit = chat.rows().find((row) => textOf(row) === "Edit");
    const isLoaded = chat.load([message("b")]);
    edit.click();
    await isLoaded;
    assert.deepEqual([chat.bar(), chat.field.value], ["", "draft"]);
});

test("a message is edited after another one, or in place of a reply, and under its new id", async () => {
    const chat = await shown([own("a"), own("b"), message("c")], EDITING);
    chat.field.value = "draft";
    chat.reply(2);
    const sign = () => chat.one("path", chat.one(".cv-replying-sign")).getAttribute("d");
    const [arrow, title] = [sign(), chat.one(".cv-replying-title")];
    const [part] = title.childNodes;
    await chat.emit({ event: "typingChanged", isTyping: true, senderID: "ann" });
    assert.ok(title.childNodes[0] === part, "or a screen reader would tell it again");
    chat.edit(0);
    assert.equal(chat.bar(), "Editing message");
    assert.notEqual(sign(), arrow);
    chat.edit(1);
    assert.equal(chat.field.value, "text b");
    await chat.emit({ event: "messageIDConfirmed", localID: "b", serverID: "s" });
    await chat.write("new");
    assert.deepEqual([chat.edits(), chat.field.value, chat.bar()], [[["s", "new"]], "draft", ""]);
    chat.reply(2);
    assert.equal(chat.bar(), "Replying to Anntext c");
    assert.equal(chat.one(".cv-replying-cancel").title, "Cancel reply");
});

test("the text of a message is no slash command, and the draft is one again", async () => {
    const chat = await shown([own("a", { text: "/he" })], EDITING);
    await chat.emit({ event: "commandsAvailable", commands: [{ name: "help", description: "Helps" }] });
    const isShown = () => chat.one(".cv-commands").hidden !== true;
    chat.field.value = "/he";
    chat.field.fire("input");
    assert.equal(isShown(), true);
    chat.edit(0);
    assert.equal(isShown(), false);
    chat.one(".cv-replying-cancel").click();
    assert.equal(isShown(), true);
});

test("the others are told that the user types no more when editing ends", async () => {
    const chat = await shown([own("a")], { ...EDITING, capabilities: [...EDITING.capabilities, "typing"] });
    chat.edit(0);
    chat.field.value = "x";
    chat.field.fire("input");
    chat.one(".cv-replying-cancel").click();
    await settled();
    const typing = chat.transport.sent.filter(({ command }) => command === "setTyping").map(({ isTyping }) => isTyping);
    assert.deepEqual(typing, [true, false]);
});

// MARK: - The quote

test("the quote of a message that gets another id is the same button, and goes to it", async () => {
    const chat = await shown([own("a"), own("b", { replyTo: { itemID: "a", excerpt: "x" } })]);
    const [quote] = chat.all(".cv-quote");
    quote.focus();
    await chat.emit({ event: "messageIDConfirmed", localID: "a", serverID: "s1" });
    assert.ok(chat.all(".cv-quote")[0] === quote && document.activeElement === quote);
    quote.click();
    assert.ok(chat.box(0).classList.contains("cv-jumped"));
    chat.leave();
});

const reply = (id, replyTo, fields) => own(id, { replyTo, ...fields });

test("a reply shows its quote as text, also where the user cannot reply, and not when it is deleted", async () => {
    const quoted = { itemID: "a", excerpt: "<b>x</b> *y*", senderName: "Ann\u202E" };
    const items = [message("a"), reply("b", quoted), reply("c", { itemID: "a", excerpt: "z" }), reply("d", quoted, { deleted: true })];
    const chat = await shown(items, { properties: { features: {} } });
    const quotes = () => chat.all(".cv-quote");
    assert.deepEqual(quotes().map((node) => node.children.map(textOf)), [["Ann\u202E", "<b>x</b> *y*"], ["z"]]);
    assert.ok(quotes()[0].children.every(({ dir }) => dir === "auto"));
    assert.equal(quotes()[1].getAttribute("aria-label"), "In reply to z");
    const [first] = quotes();
    first.focus();
    await chat.emit({ event: "messageEdited", itemID: "b", newText: "new", editedAt: "2026-01-01T10:00:00Z" });
    assert.ok(quotes()[0] === first && document.activeElement === first, "or the keyboard would lose it");
    await chat.emit({ event: "messageDeleted", itemID: "b" });
    assert.deepEqual([quotes().length, textOf(chat.box(1).querySelectorAll(".cv-bubble")[0])], [1, "Message deleted"]);
    await chat.emit({ event: "messageReceived", message: items[1].message });
    assert.equal(quotes().length, 2, "the server has it after all");
});

/** Gives the scroll view a height of 100 and the first item this place in it. */
function measured(chat, { top, height }) {
    const scroller = chat.one(".cv-scroller");
    Object.assign(scroller, { clientHeight: 100, scrollHeight: 1000, scrollTop: 900 });
    scroller.getBoundingClientRect = () => ({ top: 50, bottom: 150 });
    chat.box(0).getBoundingClientRect = () => ({ top: 50 + top - scroller.scrollTop, bottom: 50 + top + height - scroller.scrollTop });
    return scroller;
}

test("a click on the quote goes to the original and marks it for a second", async () => {
    const chat = await shown([message("a"), reply("b", { itemID: "a", excerpt: "x" }), reply("c", { itemID: "gone", excerpt: "x" })]);
    const [toFirst, toNothing] = chat.all(".cv-quote");
    const marked = () => chat.all(".cv-jumped").length;
    let scroller = measured(chat, { top: 400, height: 20 });
    toNothing.click();
    assert.deepEqual([scroller.scrollTop, marked()], [900, 0]);
    toFirst.click();
    assert.deepEqual([scroller.scrollTop, marked()], [360, 1], "in the middle");
    assert.ok(chat.box(0).classList.contains("cv-jumped"));
    chat.scheduler.advance(999);
    assert.equal(marked(), 1);
    chat.scheduler.advance(1);
    assert.equal(marked(), 0);
    // It is not followed to the end any more.
    chat.one(".cv-scroller").fire("scroll");
    assert.deepEqual([scroller.scrollTop, chat.one(".cv-latest").classList.contains("cv-latest-shown")], [360, true]);
    scroller = measured(chat, { top: 400, height: 300 });
    toFirst.click();
    assert.equal(scroller.scrollTop, 388, "a long one from its beginning");
});

test("the mark goes from one original to the next", async () => {
    const items = [message("a"), message("b"), reply("c", { itemID: "a", excerpt: "x" }), reply("d", { itemID: "b", excerpt: "x" })];
    const chat = await shown(items);
    for (const [index, quote] of chat.all(".cv-quote").entries()) {
        quote.click();
        assert.deepEqual([0, 1].map((at) => chat.box(at).classList.contains("cv-jumped")), [index === 0, index === 1]);
    }
    chat.leave();
});
