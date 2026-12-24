// Tests for the menu of a message, picture or file between people (src/view/ChatItemMenu.js) and for the
// reactions on its corner (src/view/ChatReactionBadge.js). What every menu does: chat-menu.test.mjs.

import { test, beforeEach, after } from "node:test";
import assert from "node:assert/strict";
import { installChatPage, openTranscript, settled, shownText as textOf } from "./chat-page.mjs";
import { click as press, key, send } from "./view-page.mjs";

let copied;
const ownNavigator = Object.getOwnPropertyDescriptor(globalThis, "navigator");
after(() => { Object.defineProperty(globalThis, "navigator", ownNavigator); });
beforeEach(() => {
    installChatPage();
    copied = [];
    const clipboard = { writeText: async (text) => { copied.push(text); } };
    Object.defineProperty(globalThis, "navigator", { configurable: true, value: { clipboard } });
});

const EMOJIS = ["\u{1F44D}", "\u2764\uFE0F", "\u{1F602}", "\u{1F62E}", "\u{1F622}", "\u{1F64F}"];
const LIKE = EMOJIS[0];
const message = (id, fields) => ({ type: "message", message: { id, role: "remote", text: `text ${id}`, ...fields } });
const own = (id, fields) => message(id, { role: "local", ...fields });
const picture = (id, fields) => ({ type: "image", id, role: "remote", image: { url: "https://a.example/p.png", alt: "A cat" }, ...fields });
const file = (id, fields) => ({ type: "file", file: { id, role: "remote", name: "a.txt", kind: "file", transferStatus: "completed", ...fields } });
const line = { type: "system", id: "s", text: "A line" };

async function shown(items, { features = { reactions: true, deletion: true }, capabilities = ["reactions", "deletion"], isCompact, ...properties } = {}) {
    const all = { appearance: { alignment: "dual" }, features, ...properties };
    const chat = await openTranscript({ properties: all, capabilities: ["messageIdentity", ...capabilities], isCompact, items });
    chat.boxes = () => chat.all(".cv-held");
    chat.box = (index) => chat.boxes().at(index);
    chat.menu = () => chat.all(".cv-menu")[0];
    chat.submenu = () => chat.all(".cv-menu")[1];
    chat.rowsOf = (panel) => panel.querySelectorAll("button");
    chat.entries = () => chat.menu()?.children.filter(({ tagName }) => tagName === "BUTTON").map(textOf);
    /** Clicks on an entry; "React" shows its submenu. */
    chat.choose = (title) => {
        const row = () => chat.all(".cv-menu").flatMap(chat.rowsOf).find((one) => textOf(one) === title);
        if (!row()) chat.choose("React");
        row().click();
    };
    chat.dialog = () => chat.all("dialog")[0];
    chat.isAsking = () => chat.dialog() !== undefined;
    chat.handle = () => chat.all(".cv-handle")[0];
    /** The items that are reached with Tab: that with the handle. */
    chat.stops = () => chat.boxes().flatMap((box, index) => (box.querySelectorAll(".cv-handle").length > 0 ? [index] : []));
    chat.focused = () => (document.activeElement === chat.handle() ? chat.stops()[0] : textOf(document.activeElement));
    /** What Tab goes through in the items. */
    chat.tabs = () => chat.boxes().flatMap((box, index) => (
        box.querySelectorAll("[tabindex], button").filter(({ tabIndex }) => (tabIndex ?? 0) === 0).map((node) => `${index} ${node.className}`)));
    /** Whether the key was taken. */
    chat.key = (name, more) => key(name, more).defaultPrevented;
    /** A right click, and whether the menu of the browser stays away. */
    chat.click = (node, more) => {
        send(node, "mousedown");
        return send(node, "contextmenu", { clientX: 30, clientY: 40, ...more }).defaultPrevented;
    };
    /** Answers the question, once a double click on the menu would be over. */
    chat.answer = (title) => {
        chat.scheduler.advance(1000);
        chat.dialog().querySelectorAll("button").find((button) => textOf(button) === title).click();
    };
    return chat;
}

// MARK: - What is in the menu

test("the menu has what is possible with an item", async () => {
    const items = [message("a"), own("b"), picture("c"), file("d", { role: "local" }), own("e", { deleted: true }), message("f", { text: "" })];
    const entriesOf = async (options) => {
        const chat = await shown(items, options);
        return chat.boxes().map((box) => {
            const isOurs = chat.click(box);
            const entries = chat.entries() ?? [];
            assert.equal(isOurs, entries.length > 0, "the browser's own comes where there is none");
            chat.view.removed();
            return entries.join(" ");
        });
    };
    assert.deepEqual(await entriesOf(), ["React Copy", "React Copy Delete", "React", "React", "", "React"]);
    assert.deepEqual(await entriesOf({ features: {} }), ["Copy", "Copy", "", "", "", ""]);
    assert.deepEqual(await entriesOf({ capabilities: ["deletion"] }), ["Copy", "Copy Delete", "", "", "", ""]);
    assert.deepEqual(await entriesOf({ readOnly: true }), ["Copy", "Copy", "", "", "", ""]);
    navigator.clipboard = undefined; // over plain http
    assert.deepEqual(await entriesOf(), ["React", "React Delete", "React", "React", "", "React"]);
    assert.deepEqual(await entriesOf({ features: {} }), ["", "", "", "", "", ""]);
});

test("a message is copied as it is by then", async () => {
    const chat = await shown([message("a", { text: "**One**" })]);
    chat.click(chat.box(0));
    chat.store.state.update(0, message("a", { text: "**One** two" }));
    await settled();
    chat.choose("Copy");
    assert.deepEqual([copied, chat.entries()], [["**One** two"], undefined]);
    navigator.clipboard.writeText = async () => { throw new TypeError("text a"); };
    chat.click(chat.box(0));
    chat.choose("Copy");
    await settled();
    assert.deepEqual(chat.logger.messages.map(({ message: text }) => text), ["Chat: the message was not copied (TypeError)"]);
});

test("a reaction is added from the submenu, and taken back when it is the user's", async () => {
    const chat = await shown([message("a", { reactions: [{ emoji: LIKE, count: 1, mine: true }] })]);
    chat.click(chat.box(0));
    chat.choose("React");
    assert.deepEqual(chat.rowsOf(chat.submenu()).map(textOf), EMOJIS);
    chat.choose(LIKE);
    chat.click(chat.box(0));
    chat.choose(EMOJIS[1]);
    assert.deepEqual(chat.transport.sent.map(({ itemID, emoji, add }) => [itemID, emoji, add]), [["a", LIKE, false], ["a", EMOJIS[1], true]]);
    assert.equal(chat.entries(), undefined);
});

test("a phone has the reactions in a row", async () => {
    const chat = await shown([picture("a")], { isCompact: true });
    chat.handle().focus();
    chat.key("Enter");
    const [row] = chat.menu().children;
    assert.deepEqual([chat.menu().children.length, row.getAttribute("aria-label"), row.children.map(textOf)], [1, "React", EMOJIS]);
    chat.key("ArrowRight");
    assert.equal(chat.focused(), EMOJIS[1]);
    document.activeElement.click();
    assert.deepEqual([chat.transport.sent[0].emoji, chat.entries(), chat.focused()], [EMOJIS[1], undefined, 0]);
});

test("a message is deleted only after a question, which goes when it cannot be done any more", async () => {
    const chat = await shown([own("a"), own("b")]);
    const ask = (index) => { chat.click(chat.box(index)); chat.choose("Delete"); };
    ask(0);
    assert.match(textOf(chat.dialog()), /^Delete this message\?/);
    let isSeenAround = false;
    chat.root.addEventListener("keydown", () => { isSeenAround = true; });
    chat.key("Escape");
    assert.deepEqual([isSeenAround, chat.isAsking()], [false, false], "the find bar around does not take the Escape of the question");
    ask(0);
    chat.answer("Cancel");
    assert.deepEqual([chat.isAsking(), chat.transport.sent], [false, []]);
    ask(0);
    chat.answer("Delete");
    assert.deepEqual([chat.isAsking(), chat.transport.sent], [false, [{ command: "deleteMessage", itemID: "a" }]]);
    for (const end of [
        () => chat.store.state.update(1, own("b", { deleted: true })), () => chat.store.state.set({ capabilities: {} }), () => chat.view.removed(),
        () => chat.store.state.replaceAll([own("a"), own("b")]),
    ]) {
        chat.store.state.set({ capabilities: { deletion: true } });
        chat.store.state.update(1, own("b"));
        await settled();
        ask(1);
        chat.store.state.append(message("c"));
        await settled();
        assert.ok(chat.dialog(), "another message changes nothing");
        end();
        await settled();
        assert.equal(chat.isAsking(), false);
    }
});

// MARK: - The mouse and the finger

test("the browser's own menu stays for a link and for a selected text", async () => {
    const chat = await shown([message("a", { text: "see [this](https://a.example/)" }), line]);
    const [link] = chat.box(0).querySelectorAll("a");
    assert.deepEqual([chat.click(link), chat.entries()], [false, undefined]);
    assert.equal(chat.click(chat.view.node.querySelectorAll(".cv-line")[0]), false, "a line has none");
    let isCleared = false;
    const selection = { isCollapsed: false, containsNode: (node) => node === chat.box(0), removeAllRanges() { isCleared = true; } };
    globalThis.getSelection = () => selection;
    assert.deepEqual([chat.click(chat.box(0)), chat.entries()], [false, undefined]);
    selection.containsNode = () => false; // the text is selected in another message
    assert.equal(chat.click(chat.box(0)), true);
    chat.view.removed();
    selection.containsNode = (node) => node === chat.box(0);
    isCleared = false;
    selection.isCollapsed = true;
    chat.box(0).fire("mousedown");
    selection.isCollapsed = false; // by the right click itself, on a Mac
    const { defaultPrevented } = chat.box(0).fire("contextmenu");
    assert.deepEqual([defaultPrevented, isCleared, chat.entries()], [true, true, ["React", "Copy"]]);
});

test("a long press opens the menu, and is no click", async () => {
    const chat = await shown([message("a", { text: "see [this](https://a.example/)" })]);
    const [link] = chat.box(0).querySelectorAll("a");
    const at = (clientX, clientY) => ({ touches: [{ clientX, clientY }] });
    const release = () => link.fire("touchend").defaultPrevented;
    // A second finger, somewhere on the page.
    const addFinger = () => send(document.body, "touchstart", { touches: [...at(50, 50).touches, ...at(90, 90).touches] });
    for (const [name, isOpen] of [["touchmove", false], ["touchcancel", false], ["touchend", false], ["wait", true]]) {
        link.fire("touchstart", at(50, 50));
        link.fire("touchmove", at(56, 42)); // 10 from there
        chat.scheduler.advance(499);
        if (name !== "wait") link.fire(name, at(50, 61));
        chat.scheduler.advance(1);
        assert.deepEqual([chat.entries() !== undefined, release()], [isOpen, isOpen], name);
    }
    assert.equal(chat.menu().contains(document.activeElement), false, "the keyboard of the screen stays");
    chat.view.removed();
    link.fire("touchstart", at(50, 50));
    chat.scheduler.advance(500);
    link.fire("touchmove", at(50, 99));
    addFinger();
    assert.equal(release(), true, "the finger may go anywhere once the menu is open");
    chat.view.removed();
    link.fire("touchstart", { touches: [...at(1, 1).touches, ...at(2, 2).touches] });
    chat.scheduler.advance(500);
    assert.equal(chat.entries(), undefined, "two fingers do something else");
    link.fire("touchstart", at(50, 50));
    link.fire("touchmove", { touches: [...at(50, 50).touches, ...at(90, 90).touches] }); // the second one beside the list
    chat.scheduler.advance(500);
    assert.equal(chat.entries(), undefined, "also when only the second one moves");
    link.fire("touchstart", at(50, 50));
    addFinger();
    chat.scheduler.advance(500);
    assert.equal(chat.entries(), undefined, "and when both keep still");
    // A browser that tells of the long press itself.
    link.fire("touchstart", at(50, 50));
    assert.equal(chat.click(link), true);
    const menu = chat.menu();
    chat.scheduler.advance(500);
    assert.ok(chat.menu() === menu);
    assert.deepEqual([chat.click(link), release()], [true, true]);
    assert.ok(chat.menu() === menu, "it is not opened twice");
    link.fire("touchstart", at(50, 50));
    chat.view.removed();
    chat.scheduler.advance(500);
    assert.equal(chat.entries(), undefined);
});

test("the menu goes with a click beside it, and with what it is for", async () => {
    const chat = await shown([own("a"), message("b")]);
    const open = () => { chat.click(chat.box(0)); assert.ok(chat.entries()); };
    open();
    press(chat.all(".cv-layer")[0]);
    chat.scheduler.advance(1000);
    assert.deepEqual([chat.entries(), chat.all(".cv-layer").length], [undefined, 0]);
    open();
    chat.click(chat.box(1)); // as a script can
    assert.deepEqual([chat.all(".cv-menu").length, chat.entries()], [1, ["React", "Copy"]]);
    for (const [end, isLeft] of [
        [() => chat.store.state.append(message("c")), true], [() => chat.store.state.set({ capabilities: { reactions: true } }), false],
        [() => chat.store.state.remove(0), false],
    ]) {
        open();
        end();
        await settled();
        assert.equal(chat.entries() !== undefined, isLeft);
    }
    open();
    chat.store.state.replaceAll([own("a")]);
    assert.equal(chat.entries(), undefined);
});

test("what is open for a message stays when the server gives it another id, and is for that one", async () => {
    const confirmed = { event: "messageIDConfirmed", localID: "a", serverID: "s" };
    for (const isThere of [false, true]) {
        const start = async () => {
            const chat = await shown([own("a"), message("b"), ...(isThere ? [own("s")] : [])]);
            chat.click(chat.box(0));
            return chat;
        };
        const confirm = async (chat) => { chat.route(confirmed); await settled(); };
        const react = await start();
        const menu = react.menu();
        await confirm(react);
        assert.ok(react.menu() === menu);
        react.choose(LIKE);
        assert.equal(react.transport.sent[0].itemID, "s");

        const remove = await start();
        remove.choose("Delete");
        await confirm(remove);
        assert.equal(remove.isAsking(), true);
        remove.answer("Delete");
        assert.deepEqual(remove.transport.sent, [{ command: "deleteMessage", itemID: "s" }]);

        const copy = await start();
        await confirm(copy);
        copy.choose("Copy");
        assert.equal(copied.length, 1);
        copied.length = 0;

        const other = await start();
        other.click(other.box(isThere ? 2 : 1));
        await confirm(other);
        other.choose(LIKE);
        assert.equal(other.transport.sent[0].itemID, isThere ? "s" : "b");
    }
});

test("the menu stands at the place of a click, and otherwise at the whole message on its side", async () => {
    const BOX = { left: 300, top: 100, right: 700, bottom: 160, width: 400, height: 60 };
    const placeOf = async (item, open, options) => {
        const chat = await shown([item], options);
        chat.box(0).getBoundingClientRect = () => BOX;
        // Each menu is 200 wide and 90 high.
        for (const [name, value] of [["offsetWidth", 200], ["offsetHeight", 90]]) {
            const { createElement } = document;
            document.createElement = (tag) => Object.defineProperty(createElement(tag), name, { value });
        }
        open(chat);
        const { left, top } = chat.menu().style;
        chat.view.removed();
        return [left, top].map(parseFloat);
    };
    const withMouse = (chat) => chat.click(chat.box(0));
    const withKey = (chat) => { chat.handle().focus(); chat.key("Enter"); };
    const withFinger = (chat) => {
        chat.box(0).fire("touchstart", { touches: [{ clientX: 30, clientY: 40 }] });
        chat.click(chat.box(0));
    };
    const [x, y] = await placeOf(own("a"), withMouse);
    assert.ok(Math.abs(x - 30) < 10 && Math.abs(y - 40) < 10, "where the click was");
    for (const open of [withKey, withFinger]) {
        const [[own1, below], [other]] = [await placeOf(own("a"), open), await placeOf(message("a"), open)];
        assert.ok(below >= BOX.bottom, "below the box");
        assert.deepEqual([own1, other], [BOX.right - 200, BOX.left]);
    }
    const [compact] = await placeOf(own("a"), withMouse, { isCompact: true });
    assert.equal(compact, BOX.right - 200);
});

// MARK: - The keyboard

test("one item is reached with Tab, the arrows go to the others, and Return opens the menu", async () => {
    const first = message("a", { senderName: "Ann", text: "text [a](https://a.example/)" });
    const chat = await shown([first, line, own("b"), own("c", { deleted: true }), picture("d")]);
    assert.deepEqual(chat.stops(), [3]);
    chat.handle().focus();
    assert.equal(chat.key("ArrowDown"), false, "the view scrolls at the end");
    assert.equal(chat.key("ArrowUp"), true);
    assert.deepEqual([chat.focused(), chat.stops()], [1, [1]], "a deleted one has no menu");
    chat.key("ArrowUp");
    assert.deepEqual([chat.focused(), document.activeElement.getAttribute("aria-label")], [0, "Ann: text [a](https://a.example/)"]);
    assert.deepEqual([chat.key("ArrowUp"), chat.key("a"), chat.key("Enter", { metaKey: true }), chat.entries()], [false, false, false, undefined]);
    chat.store.state.append(message("e"));
    await settled();
    assert.deepEqual([chat.focused(), chat.stops()], [0, [0]], "it stays while it has the keyboard");
    for (const [key, more] of [["Enter"], [" "], ["ContextMenu"], ["F10", { shiftKey: true }]]) {
        assert.equal(chat.key(key, more), true);
        assert.equal(chat.focused(), "React");
        chat.key("Escape");
        assert.deepEqual([chat.focused(), chat.entries()], [0, undefined], key);
    }
    const [link] = chat.box(0).querySelectorAll("a");
    const taken = ["Enter", "ArrowDown"].map((name) => send(link, "keydown", { key: name }).defaultPrevented);
    assert.deepEqual([taken, chat.entries()], [[false, false], undefined], "a link has its own keys");
    document.activeElement.blur();
    chat.store.state.append(message("f"));
    await settled();
    assert.deepEqual(chat.stops(), [5]);
});

// The find bar listens on the chat, around the list, and takes an Escape that nothing has taken before the page sees it.
test("Escape closes the submenu, then the menu, and nothing around them", async () => {
    const chat = await shown([own("a")]);
    const seenAround = [];
    chat.root.addEventListener("keydown", (event) => { if (event.key === "Escape" && !event.defaultPrevented) seenAround.push(event.key); });
    chat.handle().focus();
    chat.key("Enter");
    chat.key("ArrowRight");
    assert.equal(chat.focused(), LIKE);
    chat.key("Escape");
    assert.deepEqual([chat.submenu(), chat.focused()], [undefined, "React"]);
    chat.key("Escape");
    assert.deepEqual([chat.entries(), chat.focused(), seenAround], [undefined, 0, []]);
});

test("the keyboard goes to another message when its own is deleted", async () => {
    const chat = await shown([own("a"), own("b")]);
    chat.handle().focus();
    chat.store.state.update(1, own("b", { deleted: true }));
    await settled();
    assert.deepEqual([chat.focused(), chat.stops()], [0, [0]]);
});

test("the keyboard goes to the transcript when its message goes while the menu or the question is open", async () => {
    const isGone = [(chat) => chat.store.state.remove(0), (chat) => chat.load(), (chat) => chat.load(message("other"))];
    for (const go of isGone) {
        for (const isAsking of [false, true]) {
            if (isAsking && go === isGone[0]) continue;
            const chat = await shown([own("a")]);
            chat.handle().focus();
            chat.key("Enter");
            if (isAsking) chat.choose("Delete");
            go(chat);
            await settled();
            assert.deepEqual([chat.menu(), chat.isAsking()], [undefined, false]);
            assert.ok(document.activeElement === chat.scroller);
        }
    }
});

test("the keyboard stays with a message whose copy of the server takes its place", async () => {
    for (const isThere of [false, true]) {
        const chat = await shown([own("x"), ...(isThere ? [own("s")] : []), own("a"), message("b")]);
        chat.handle().focus();
        chat.key("ArrowUp");
        chat.route({ event: "messageIDConfirmed", localID: "a", serverID: "s" });
        await settled();
        assert.deepEqual([chat.focused(), chat.stops()], [1, [1]], String(isThere));
        chat.route({ event: "messageIDConfirmed", localID: "b", serverID: "x" });
        await settled();
        assert.deepEqual([chat.focused(), chat.stops()], [1, [1]], "another one changes nothing");
    }
});

test("the reactions and the quote of an item are reached with Tab only where the handle is", async () => {
    const reactions = [{ emoji: LIKE, count: 1, mine: false }];
    const replyTo = { itemID: "a", excerpt: "x" };
    const chat = await shown([message("a", { reactions }), message("b", { reactions, replyTo }), message("c")]);
    assert.deepEqual(chat.tabs(), ["2 cv-handle"]);
    chat.handle().focus();
    chat.key("ArrowUp");
    assert.deepEqual(chat.tabs(), ["1 cv-handle", "1 cv-reaction", "1 cv-quote"]);
    chat.key("ArrowUp");
    assert.deepEqual(chat.tabs(), ["0 cv-handle", "0 cv-reaction"]);
    chat.store.state.update(0, message("a", { reactions: [...reactions, { emoji: EMOJIS[1], count: 1, mine: false }] }));
    await settled();
    assert.equal(chat.tabs().length, 3, "one that is new is reached too");

    const [quote] = chat.box(1).querySelectorAll(".cv-quote");
    quote.focus(); // with a click
    quote.fire("focusin");
    assert.deepEqual([chat.stops(), document.activeElement === quote], [[1], true]);
    chat.store.state.append(message("d"));
    await settled();
    assert.deepEqual(chat.stops(), [1], "it stays while the keyboard is in the item");
    const other = await shown([message("a", { text: "[a](https://a.example/)" }), message("b")]);
    const [link] = other.box(0).querySelectorAll("a");
    link.focus();
    link.fire("focusin");
    assert.deepEqual(other.stops(), [1], "a link is reached anyway");
});

test("a quote is reached where no menu is possible, and the handle is no button there", async () => {
    navigator.clipboard = undefined;
    const replyTo = { itemID: "a", excerpt: "x" };
    const items = [own("a", { replyTo }), message("b"), own("c", { replyTo }), own("d", { replyTo, deleted: true })];
    const chat = await shown(items, { features: {} });
    assert.deepEqual(chat.tabs(), ["2 cv-handle", "2 cv-quote"]);
    assert.deepEqual(["role", "aria-haspopup"].map((name) => chat.handle().getAttribute(name)), ["group", null]);
    chat.handle().focus();
    assert.equal(chat.key("Enter"), false);
    chat.key("ArrowUp");
    assert.deepEqual(chat.stops(), [0]);
    chat.ctx.enabled.isEnabled = false;
    assert.deepEqual(chat.stops(), []);

    navigator.clipboard = { writeText() {} };
    const mixed = await shown([own("a", { text: "", replyTo }), message("b")], { features: {} });
    mixed.handle().focus();
    const popup = () => mixed.handle().getAttribute("aria-haspopup");
    assert.equal(popup(), "menu");
    mixed.key("ArrowUp");
    assert.deepEqual([popup(), mixed.focused()], [null, 0]);
    mixed.key("ArrowDown");
    assert.deepEqual([popup(), mixed.focused()], ["menu", 1]);
});

test("the handle, the menu and the reactions have names, and a screen reader opens the menu with a click", async () => {
    const chat = await shown([own("a", { reactions: [{ emoji: LIKE, count: 1, mine: false }] })]);
    const attributes = (node, ...names) => names.map((name) => node.getAttribute(name));
    assert.deepEqual(attributes(chat.handle(), "role", "aria-haspopup", "aria-label"), ["button", "menu", "You: text a"]);
    assert.deepEqual(attributes(chat.box(0).querySelectorAll(".cv-reactions")[0], "role", "aria-label"), ["group", "Reactions"]);
    assert.deepEqual(attributes(chat.box(0), "role", "aria-haspopup"), [null, null]);
    chat.handle().click();
    assert.deepEqual(attributes(chat.menu(), "role", "aria-label"), ["menu", "Actions"]);
    assert.equal(chat.focused(), "React");
});

test("the keyboard comes back to the message from its menu, whatever has come meanwhile", async () => {
    const chat = await shown([own("a"), own("b")]);
    chat.handle().focus();
    chat.key("ArrowUp");
    for (const isAsking of [false, true]) {
        chat.key("Enter");
        if (isAsking) chat.choose("Delete");
        chat.store.state.append(message(`new ${isAsking}`));
        await settled();
        assert.deepEqual(chat.stops(), [0]);
        chat.key("Escape");
        assert.equal(chat.focused(), 0);
    }
    // Opened with the mouse from somewhere else, it keeps nothing.
    document.activeElement.blur();
    chat.click(chat.box(0));
    chat.store.state.append(message("last"));
    await settled();
    assert.deepEqual(chat.stops(), [chat.boxes().length - 1]);
    chat.view.removed();
    // The server has sent the message itself, and the copy of the chat goes.
    const other = await shown([own("a"), own("s"), message("z")]);
    other.handle().focus();
    other.key("ArrowUp");
    other.key("ArrowUp");
    other.key("Enter");
    other.route({ event: "messageIDConfirmed", localID: "a", serverID: "s" });
    await settled();
    other.key("Escape");
    assert.equal(other.focused(), 0);
});

test("a disabled chat has no menu, and has it again", async () => {
    const chat = await shown([message("a")]);
    chat.click(chat.box(0));
    chat.ctx.enabled.isEnabled = false;
    assert.deepEqual([chat.entries(), chat.stops(), chat.click(chat.box(0))], [undefined, [], false], "one that is open closes");
    chat.ctx.enabled.isEnabled = true;
    assert.deepEqual(chat.stops(), [0]);
});

test("a question that closes leaves the keyboard in the conversation when what had it is gone", async () => {
    const chat = await shown([own("a"), own("b")]);
    chat.click(chat.box(0));
    chat.choose("Delete");
    assert.equal(chat.isAsking(), true);
    chat.ctx.enabled.isEnabled = false;
    assert.deepEqual([chat.isAsking(), document.activeElement === chat.scroller], [false, true]);

    const other = await shown([own("a")]);
    other.handle().focus();
    other.key("Enter");
    other.choose("Delete");
    assert.equal(textOf(document.activeElement), "Cancel");
    other.handle().remove(); // what had the keyboard before
    other.key("Escape");
    assert.ok(document.activeElement === other.scroller);
});

test("a chat that becomes disabled leaves the keyboard in the conversation when the handle had it, or what it opened", async () => {
    for (const steps of [[], ["menu"], ["menu", "question"]]) {
        const chat = await shown([own("a")]);
        chat.handle().focus();
        if (steps.includes("menu")) chat.key("Enter");
        if (steps.includes("question")) chat.choose("Delete");
        chat.ctx.enabled.isEnabled = false;
        assert.ok(document.activeElement === chat.scroller, steps.join() || "the handle");
    }
});

test("a long press selects no text where there is a menu", async () => {
    const classesOf = async (options) => {
        const [list] = (await shown([message("a")], options)).view.node.querySelectorAll(".cv-list");
        return ["cv-menu-messages", "cv-menu-files"].map((name) => list.classList.contains(name));
    };
    assert.deepEqual([await classesOf(), await classesOf({ features: {} })], [[true, true], [true, false]]);
    navigator.clipboard = undefined;
    assert.deepEqual([await classesOf(), await classesOf({ features: {} })], [[true, true], [false, false]]);
    for (const name of ["editing", "deletion"]) {
        assert.deepEqual(await classesOf({ features: { [name]: true }, capabilities: [name] }), [true, false], name);
    }
});

// MARK: - The reactions

test("reactions are on a message, picture and file, with how many there are, and a click toggles one", async () => {
    const reactions = [{ emoji: LIKE, count: 2, mine: true }, { emoji: "x\u202E", count: 1, mine: false }, { emoji: LIKE, count: 9, mine: false },
        ...[" ", "\u200B", "\u202E", "\uFE0F", "\u2800", "\u3164", "\u0301", "\u0007"].map((emoji) => ({ emoji, count: 1, mine: false }))];
    const chat = await shown([message("a", { reactions }), picture("b", { reactions }), file("c", { reactions }), message("d")]);
    const chipsOf = (index) => chat.box(index).querySelectorAll(".cv-reaction");
    for (const index of [0, 1, 2]) {
        const seen = chipsOf(index).map((chip) => [textOf(chip), chip.getAttribute("aria-pressed")]);
        assert.deepEqual(seen, [[`${LIKE}2`, "true"], ["x\u202E", "false"]]);
    }
    const [badge] = chat.box(3).querySelectorAll(".cv-reactions");
    assert.equal(badge.hidden, true);
    chipsOf(1)[0].click();
    chipsOf(2)[1].click();
    assert.deepEqual(chat.transport.sent.map(({ itemID, add }) => [itemID, add]), [["b", false], ["c", true]]);

    const [, second] = chipsOf(0);
    second.focus();
    const changed = [{ emoji: "x\u202E", count: 3, mine: true }, { emoji: LIKE, count: 1, mine: false }];
    chat.route({ event: "reactionsChanged", itemID: "a", reactions: changed });
    assert.ok(chipsOf(0)[0] === second && document.activeElement === second, "or the keyboard would lose it");
    assert.deepEqual(chipsOf(0).map(textOf), ["x\u202E3", LIKE]);
    second.parentNode.insertBefore = () => assert.fail("an element that is moved loses the keyboard");
    chat.route({ event: "reactionsChanged", itemID: "a", reactions: changed });
    assert.equal(chipsOf(0).length, 2);
    chat.route({ event: "reactionsChanged", itemID: "a", reactions: [] });
    assert.deepEqual([chipsOf(0).length, document.activeElement === chat.view.scroller], [0, true]);
});

test("reactions are shown only where the user can react, and not on a deleted message", async () => {
    const reactions = [{ emoji: LIKE, count: 1, mine: false }];
    const countOf = (chat) => chat.view.node.querySelectorAll(".cv-reaction").length;
    const items = [message("a", { reactions }), message("b", { reactions, deleted: true })];
    const chat = await shown(items);
    assert.equal(countOf(chat), 1);
    chat.store.state.set({ capabilities: {} });
    assert.equal(countOf(chat), 0);
    chat.store.state.set({ capabilities: { reactions: true } });
    assert.equal(countOf(chat), 1);
    assert.deepEqual([countOf(await shown(items, { features: {} })), countOf(await shown(items, { readOnly: true }))], [0, 0]);
});
