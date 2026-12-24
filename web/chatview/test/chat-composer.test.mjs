// Tests for the composer (src/view/ChatComposerView.js): what sends and what does not, Stop,
// when it is disabled, and the line about the connection. How it looks is checked in a browser.

import { test, beforeEach } from "node:test";
import assert from "node:assert/strict";
import { installChatPage } from "./chat-page.mjs";
import { openChat } from "./chat-whole.mjs";

beforeEach(() => { installChatPage(); });

/** A chat in the page, and what its composer shows. */
async function placed(options) {
    const chat = await openChat(options);
    chat.isUsable = (control) => !control.disabled && chat.ctx.enabled.isEnabled; // a disabled <fieldset> disables what is in it
    chat.isEnabled = () => [chat.field, chat.send, chat.stop].map(chat.isUsable);
    chat.shown = () => [chat.send, chat.stop].filter((control) => !control.hidden).map(({ title }) => title);
    return chat;
}

const permission = { event: "permissionRequest", request: { id: "p", title: "May I?", options: [] } };
const start = { event: "messageStart", itemID: "m", role: "agent" };
const end = { event: "messageEnd", itemID: "m", stopReason: "end_turn" };

// MARK: - Attaching a file

test("the button for a file is there where the host can take one, and tells it at once", async () => {
    assert.equal((await placed()).attach, undefined);
    const chat = await placed({ attachEnabled: true });
    assert.ok(chat.attach.parentNode.children[0] === chat.attach, "before the field");
    assert.deepEqual([chat.attach.title, chat.attach.getAttribute("aria-label"), chat.attach.disabled], ["Attach", "Attach", false]);
    chat.attach.fire("click");
    assert.deepEqual([chat.events, chat.transport.commands], [["attach"], []]);
    await chat.emit(start);
    assert.equal(chat.attach.disabled, false, "during an answer, as on Apple");
    assert.equal((await placed({ attachEnabled: true, properties: { readOnly: true } })).attach, undefined);
});

test("the button for a file is disabled with the field, and gives the keyboard to the chat", async () => {
    for (const options of [{ isConfigured: false }, { properties: { input: { enabled: false } } }, { capabilities: ["reportsConnectionState"] }]) {
        assert.equal((await placed({ attachEnabled: true, ...options })).attach.disabled, true, JSON.stringify(options));
    }
    const chat = await placed({ attachEnabled: true });
    chat.attach.focus();
    await chat.emit(permission);
    assert.equal(chat.attach.disabled, true);
    await chat.emit({ event: "permissionResolved", requestID: "p" });
    assert.equal(chat.attach.disabled, false);
    assert.ok(document.activeElement === chat.field);
});

// MARK: - Sending

test("Return and the button send the text without the space around it, and clear the field", async () => {
    const chat = await placed();
    chat.type("  one\n\ntwo \n");
    assert.equal(chat.press("Enter"), true);
    assert.deepEqual([chat.prompts(), chat.field.value, chat.send.disabled], [["prompt one\n\ntwo"], "", true]);
    await chat.emit(start, end);
    chat.type("three");
    chat.send.fire("click");
    assert.deepEqual([chat.prompts().length, chat.field.value], [2, ""]);
});

test("a text of spaces only is not sent, and stays", async () => {
    const chat = await placed();
    chat.type(" \n ");
    assert.deepEqual([chat.press("Enter"), chat.send.disabled], [true, true]);
    chat.send.fire("click");
    assert.deepEqual([chat.prompts(), chat.field.value], [[], " \n "]);
});

test("Return that ends a composition never sends", async () => {
    for (const submitOn of ["return", "modifier-return"]) {
        const chat = await placed({ properties: { input: { submitOn } } });
        chat.type("nihao");
        for (const more of [{ isComposing: true }, { keyCode: 229 }, { isComposing: true, metaKey: true }, { keyCode: 229, ctrlKey: true }]) {
            assert.equal(chat.press("Enter", more), false);
        }
        assert.deepEqual([chat.prompts(), chat.field.value], [[], "nihao"]);
    }
});

test("which Return sends, and which goes to the next line", async (t) => {
    const sending = async (submitOn, screen) => {
        globalThis.matchMedia = (query) => ({ matches: screen === "touch" && query.includes("pointer: coarse"), addEventListener() {} });
        t.after(() => { delete globalThis.matchMedia; });
        const chat = await placed({ properties: { input: { submitOn } } });
        const keys = { plain: {}, shift: { shiftKey: true }, option: { altKey: true }, command: { metaKey: true }, control: { ctrlKey: true } };
        const sent = [];
        for (const [name, more] of Object.entries(keys)) {
            chat.type("x");
            const before = chat.prompts().length;
            const isTaken = chat.press("Enter", more);
            assert.equal(chat.prompts().length > before, isTaken, name);
            if (isTaken) sent.push(name);
            await chat.emit(end); // the next one is sent after the answer
        }
        return sent;
    };
    assert.deepEqual(await sending("return"), ["plain", "command", "control"]);
    assert.deepEqual(await sending("shift-return-newline"), ["plain", "command", "control"]);
    assert.deepEqual(await sending("modifier-return"), ["command", "control"]);
    assert.deepEqual(await sending("return", "touch"), ["command", "control"]);
});

test("the draft stays in a chat that leaves the page and comes back later", async () => {
    const chat = await placed();
    chat.type("half a thought");
    chat.leave();
    assert.equal(chat.field.disabled, true, "nobody would answer");
    await chat.comeBack();
    chat.connect();
    assert.deepEqual([chat.field.value, chat.field.disabled], ["half a thought", false]);
});

test("the hidden copy that gives the field its height has the same text, and a last line that is empty", async () => {
    const chat = await placed();
    chat.type("one\n");
    assert.equal(chat.copy.textContent, "one\n ");
    chat.type("one\ntwo");
    chat.press("Enter");
    assert.equal(chat.copy.textContent, " ");
});

test("the other side is told of typing until the text is sent or cleared, or the field is left", async () => {
    const typing = (chat) => chat.transport.sent.filter(({ command }) => command === "setTyping").map(({ isTyping }) => isTyping);
    for (const stopping of [(chat) => chat.press("Enter"), (chat) => chat.type(""), (chat) => chat.field.fire("blur")]) {
        const chat = await placed({ capabilities: ["typing"] });
        chat.type("H");
        chat.type("Hi");
        assert.deepEqual(typing(chat), [true]);
        stopping(chat);
        assert.deepEqual(typing(chat), [true, false]);
        chat.type("again");
        assert.deepEqual(typing(chat), [true, false, true]);
    }
});

// MARK: - Stop

test("Stop takes the place of Send from the message to the end of the answer", async () => {
    const chat = await placed();
    assert.deepEqual(chat.shown(), ["Send"]);
    chat.type("x");
    chat.press("Enter");
    assert.deepEqual(chat.shown(), ["Stop"]);
    await chat.emit(start);
    chat.stop.fire("click");
    assert.deepEqual([chat.transport.commands.at(-1), chat.shown()], ["cancel", ["Stop"]]);
    await chat.emit(end);
    assert.deepEqual(chat.shown(), ["Send"]);
});

test("Command or Control with a period stops too, from anywhere in the chat, while there is an answer", async () => {
    const chat = await placed();
    assert.equal(chat.press(".", { metaKey: true, on: chat.root }), false);
    await chat.emit(start);
    assert.equal(chat.press(".", { on: chat.root }), false);
    assert.deepEqual([{ metaKey: true }, { ctrlKey: true }].map((key) => chat.press(".", { ...key, on: chat.root })), [true, true]);
    assert.deepEqual(chat.transport.commands, ["cancel", "cancel"]);
});

// MARK: - When it can be used

test("without a transport, or when the document says so, it is disabled, and with readOnly there is none", async () => {
    const isEnabled = async (given) => (await placed(given)).field.disabled === false;
    assert.deepEqual([await isEnabled(), await isEnabled({ isConfigured: false }), await isEnabled({ properties: { input: { enabled: false } } })], [true, false, false]);
    const chat = await placed({ properties: { readOnly: true } });
    assert.equal(chat.all(".cv-composer").length, 0);
});

test("while a permission waits nothing is sent, and the answer can still be stopped", async () => {
    const chat = await placed();
    chat.type("next");
    await chat.emit(start, permission);
    assert.deepEqual(chat.isEnabled(), [false, false, true]);
    chat.press("Enter");
    assert.deepEqual([chat.prompts(), chat.field.value], [[], "next"]);
    await chat.emit({ event: "permissionResolved", requestID: "p" });
    assert.deepEqual(chat.isEnabled(), [true, true, true]);
});

test("a transport that reports its connection has a line until it is there", async () => {
    const chat = await placed({ capabilities: ["reportsConnectionState"] });
    const seen = () => [chat.banner.textContent, !chat.field.disabled];
    assert.deepEqual(seen(), ["Connecting...", false]);
    for (const [state, expected] of [["connected", ["", true]], ["reconnecting", ["Reconnecting...", false]], ["offline", ["Offline", false]]]) {
        await chat.emit({ event: "connectionStateChanged", state });
        assert.deepEqual(seen(), expected);
    }
    assert.equal((await placed()).banner.textContent, "");
});

test("under a disabled view all of it is disabled, and its own rules hold again afterwards", async () => {
    const chat = await placed({ isEnabled: false });
    chat.type("x");
    assert.deepEqual(chat.isEnabled(), [false, false, false]);
    await chat.emit(start);
    assert.deepEqual(chat.isEnabled(), [false, false, false]);
    chat.ctx.enabled.isEnabled = true;
    assert.deepEqual(chat.isEnabled(), [true, true, true]);
    await chat.emit(permission);
    chat.ctx.enabled.isEnabled = false;
    chat.ctx.enabled.isEnabled = true;
    assert.deepEqual(chat.isEnabled(), [false, false, true]);
});

// MARK: - The keyboard

test("a field that was disabled while the user wrote has the keyboard again afterwards, if nothing else took it", async () => {
    const chat = await placed();
    const after = async (meanwhile) => {
        chat.field.focus();
        await chat.emit(permission);
        meanwhile();
        await chat.emit({ event: "permissionResolved", requestID: "p" });
        return document.activeElement;
    };
    assert.ok(await after(() => chat.field.blur()) === chat.field); // as a browser does
    const other = document.body.appendChild(document.createElement("input"));
    assert.ok(await after(() => other.focus()) === other);
    await chat.emit(permission);
    other.blur();
    await chat.emit({ event: "permissionResolved", requestID: "p" });
    assert.ok(document.activeElement === document.body, "it did not have it");
});

test("the keyboard goes from a button that disappears to the field", async () => {
    const chat = await placed();
    chat.type("x");
    chat.send.focus();
    chat.send.fire("click");
    assert.ok(document.activeElement === chat.field);
    chat.stop.focus();
    await chat.emit(start, end);
    assert.ok(document.activeElement === chat.field);
});

test("the keyboard waits on Stop while a permission does, and comes back to the field", async () => {
    const chat = await placed();
    chat.field.focus();
    await chat.emit(permission);
    assert.ok(document.activeElement === chat.stop);
    assert.equal(chat.press(".", { metaKey: true, on: document.activeElement }), true);
    await chat.emit({ event: "permissionResolved", requestID: "p" });
    assert.ok(document.activeElement === chat.field);
});

test("the space of the next word does not press the Stop that has just got the keyboard", async () => {
    const chat = await placed();
    const { route, scheduler, transport, field, stop } = chat;
    const press = () => { stop.fire("keydown", { key: " " }); stop.fire("click", { detail: 0 }); };
    field.focus();
    route(permission);
    for (let count = 0; count < 5; count += 1) {
        scheduler.advance(400);
        press();
    }
    assert.deepEqual(chat.transport.commands, []);
    stop.fire("click", { detail: 1 });
    assert.deepEqual(chat.transport.commands, ["cancel"], "a click counts at once");
    scheduler.advance(1_000);
    press();
    assert.deepEqual(chat.transport.commands, ["cancel", "cancel"]);
});

test("Command and Return send nothing during an answer, as the button is not there, and Return does", async () => {
    for (const [submitOn, key, count] of [["modifier-return", { metaKey: true }, 0], ["return", {}, 1]]) {
        const chat = await placed({ properties: { input: { submitOn } } });
        await chat.emit(start);
        chat.type("next");
        assert.equal(chat.press("Enter", key), true);
        assert.deepEqual([chat.prompts().length, chat.field.value], [count, count ? "" : "next"]);
        await chat.emit(end);
        chat.type("next");
        chat.press("Enter", key);
        assert.equal(chat.prompts().length, count + 1);
    }
});

test("a period that belongs to a composition stops nothing, and a key that is held stops once", async () => {
    const chat = await placed();
    await chat.emit(start);
    for (const more of [{ isComposing: true }, { keyCode: 229 }]) assert.equal(chat.press(".", { ctrlKey: true, ...more }), false);
    assert.deepEqual([false, true, true].map((repeat) => chat.press(".", { metaKey: true, repeat })), [true, true, true]);
    assert.deepEqual(chat.transport.commands, ["cancel"]);
});

test("the line about the connection is set only when it differs, and a field without a placeholder has a name", async () => {
    const chat = await placed({ capabilities: ["reportsConnectionState"], properties: { input: { placeholder: " " } } });
    assert.equal(chat.field.getAttribute("aria-label"), "Message");
    let [text, count] = [chat.banner.textContent, 0];
    Object.defineProperty(chat.banner, "textContent", { get: () => text, set: (value) => { text = value; count += 1; } });
    chat.type("x");
    await chat.emit({ event: "connectionStateChanged", state: "offline" }, { event: "usage", usage: { used: 1, size: 2 } });
    assert.deepEqual([text, count, chat.banner.hidden], ["Offline", 1, false]);
});
