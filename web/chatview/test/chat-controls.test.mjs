// Whether the chat can be used (src/ChatEnabled.js), its size class (src/ChatSizeClass.js), its links (src/ChatLink.js), the
// button of the cards (src/view/ChatButton.js) and the question (src/view/ChatQuestion.js).

import { beforeEach, test } from "node:test";
import assert from "node:assert/strict";
import { makeLogger } from "./dom-stub.mjs";
import { TestScheduler } from "./chat-scheduler.mjs";
import { all, at, click, inShadowRoot, installPage, key, send, words } from "./view-page.mjs";
import { allowedLinkSchemes } from "../../richtext/RichTextURLPolicy.js";
import { ChatEnabled } from "../src/ChatEnabled.js";
import { chatLink } from "../src/ChatLink.js";
import { ChatSizeClass } from "../src/ChatSizeClass.js";
import { chatButton } from "../src/view/ChatButton.js";
import { ChatQuestion } from "../src/view/ChatQuestion.js";

let page;
beforeEach(() => { page = installPage(); });

// MARK: - Enabled, and the size class

test("a chat that is disabled disables the fieldset around it, and tells of each change once", () => {
    const enabled = new ChatEnabled();
    const told = [];
    const stop = enabled.subscribe((isEnabled) => told.push(isEnabled));
    assert.deepEqual([enabled.isEnabled, enabled.node.tagName, enabled.node.disabled], [true, "FIELDSET", false]);
    enabled.isEnabled = true;
    enabled.isEnabled = false;
    enabled.isEnabled = false;
    assert.deepEqual([enabled.isEnabled, enabled.node.disabled, told], [false, true, [false]]);
    enabled.isEnabled = undefined; // a host that says nothing
    assert.deepEqual([enabled.isEnabled, enabled.node.disabled, told], [true, false, [false, true]]);
    stop();
    enabled.isEnabled = false;
    assert.equal(told.length, 2);
});

test("the size class is what the host says, or follows the screen while the chat is in the page", () => {
    const listeners = new Set();
    const screen = { matches: true, addEventListener: (_, one) => listeners.add(one), removeEventListener: (_, one) => listeners.delete(one) };
    globalThis.matchMedia = () => screen;
    try {
        const node = document.createElement("div");
        const size = new ChatSizeClass(node);
        const told = [];
        const stop = size.subscribe((isCompact) => told.push(isCompact));
        const turn = (matches) => { screen.matches = matches; for (const listener of listeners) listener(); };
        assert.deepEqual([size.isCompact, node.className], [true, "cv-compact rt-size-compact"], "from the first moment");
        size.start();
        size.start();
        assert.equal(listeners.size, 1);
        turn(false);
        assert.deepEqual([size.isCompact, node.className, told], [false, "rt-size-regular", [false]]);
        size.sizeClass = "regular";
        turn(true);
        assert.deepEqual([size.isCompact, size.sizeClass], [false, "regular"]);
        size.sizeClass = "compact";
        turn(false);
        assert.deepEqual([size.isCompact, told], [true, [false, true]]);
        size.sizeClass = "large";
        assert.deepEqual([size.isCompact, size.sizeClass], [false, undefined]);
        size.stop();
        assert.equal(listeners.size, 0);
        stop();
        screen.matches = true;
        size.start(); // back in the page, on another screen
        assert.deepEqual([size.isCompact, told], [true, [false, true, false]]);
    } finally {
        delete globalThis.matchMedia;
    }
    assert.equal(new ChatSizeClass(document.createElement("div")).isCompact, false, "without a screen it is regular");
});

// MARK: - Links and buttons

test("a link opens with the schemes of RichText only, beside the page", () => {
    const hrefOf = (address) => chatLink(address, {}, "x").getAttribute("href");
    for (const scheme of allowedLinkSchemes) assert.ok(hrefOf(`${scheme}:a@b.example`) ?? hrefOf(`${scheme}://a.example`), scheme);
    const refused = ["javascript:alert(1)", " JavaScript:alert(1)", "data:text/html,x", "file:///etc", "blob:https://a.example/1", "/a", "", null];
    for (const address of refused) {
        const link = chatLink(address, { allowsLink: () => true }, "x");
        assert.deepEqual([link.getAttribute("href"), link.textContent], [null, "x"], String(address));
    }
    const web = chatLink("https://a.example/b", {}, "x");
    assert.deepEqual([web.target, web.rel], ["_blank", "noopener noreferrer"]);
    assert.equal(chatLink("mailto:a@b.example", {}, "x").target, "", "a mail opens no empty page");
});

test("the host can refuse a link, and one that fails refuses", () => {
    const asked = [];
    const logger = makeLogger();
    const open = (allowsLink) => chatLink("https://a.example?key=1", { allowsLink, logger }, "x").getAttribute("href") !== null;
    assert.equal(open((address) => { asked.push(address); return true; }), true);
    assert.deepEqual(asked, ["https://a.example/?key=1"]);
    assert.deepEqual([() => false, () => undefined, () => "yes", async () => true].map(open), [false, false, false, false]);
    assert.equal(open(() => { throw new RangeError("https://a.example?key=1"); }), false);
    const seen = logger.messages.map(({ message, level }) => [level, message.includes("RangeError"), message.includes("key")]);
    assert.deepEqual(seen, [["warning", true, false]]);
});

test("a link in a chat that is disabled does not open, with any button", () => {
    const enabled = new ChatEnabled();
    const link = chatLink("https://a.example", { enabled }, "x");
    const isStopped = () => ["click", "auxclick"].map((type) => send(link, type).defaultPrevented);
    assert.deepEqual(isStopped(), [false, false]);
    enabled.isEnabled = false;
    assert.deepEqual(isStopped(), [true, true]);
    enabled.isEnabled = true;
    assert.deepEqual(isStopped(), [false, false]);
});

test("a button of a card", () => {
    let count = 0;
    const button = chatButton("<b>Allow</b>", "prominent", () => { count += 1; });
    send(button, "click");
    assert.deepEqual([count, button.type, button.textContent, button.children[0].dir], [1, "button", "<b>Allow</b>", "auto"]);
    assert.ok(button.classList.contains("cv-button-prominent"));
    assert.throws(() => chatButton("x", "big", () => {}));
});

// MARK: - The question

function ask({ isCompact = false } = {}) {
    const enabled = new ChatEnabled();
    const chat = page.body.appendChild(enabled.node);
    const before = chat.appendChild(document.createElement("button"));
    before.focus();
    const told = [];
    const seenAround = [];
    chat.addEventListener("keydown", (event) => seenAround.push(event.key));
    const scheduler = new TestScheduler();
    const question = new ChatQuestion({
        enabled, title: "Delete this message?", action: "Delete", isCompact, scheduler,
        onAction: () => told.push("action"), onClose: ({ isFocusLost }) => told.push(isFocusLost ? "closed, lost" : "closed"),
    });
    const [dialog] = all(chat, "dialog");
    const button = (title) => all(dialog, "button").find((one) => one.textContent === title);
    return { enabled, chat, before, told, seenAround, scheduler, question, dialog, button, isAsking: () => all(chat, "dialog").length > 0 };
}

test("a question names what will be done, and the keyboard is on Cancel", () => {
    const { dialog, button } = ask();
    assert.deepEqual([dialog.isModal, dialog.getAttribute("role")], [true, "alertdialog"]);
    const [heading] = all(dialog, "h2");
    assert.deepEqual([heading.textContent, dialog.getAttribute("aria-labelledby")], ["Delete this message?", heading.id]);
    assert.deepEqual(words(all(dialog, "button")), ["Cancel", "Delete"]);
    assert.ok(button("Delete").classList.contains("cv-button-destructive"));
    assert.ok(document.activeElement === button("Cancel"));
    assert.deepEqual(words(all(ask({ isCompact: true }).dialog, "button")), ["Delete", "Cancel"], "on an iPhone Cancel comes after");
});

test("Delete deletes, once the click that opened the question is over", () => {
    const { button, told, scheduler, isAsking, before } = ask();
    click(button("Delete")); // the second one of a double click on the menu
    click(button("Cancel"));
    assert.deepEqual([told, isAsking()], [[], true]);
    scheduler.advance(350);
    click(button("Delete"));
    assert.deepEqual([told, isAsking()], [["closed", "action"], false]);
    assert.ok(document.activeElement === before);
});

test("Escape and Cancel cancel, and nothing around sees the Escape", () => {
    const escaped = ask();
    assert.equal(key("Escape").defaultPrevented, true);
    assert.deepEqual([escaped.told, escaped.isAsking(), escaped.seenAround], [["closed"], false, []]);
    assert.ok(document.activeElement === escaped.before);
    assert.equal(key("Escape", { repeat: true }).defaultPrevented, true, "a held one closes nothing more");
    assert.deepEqual(escaped.seenAround, []);
    send(document.activeElement, "keyup", { key: "Escape" });
    assert.equal(key("Escape").defaultPrevented, false);
    assert.equal(page.count(), 0);

    const canceled = ask();
    send(canceled.button("Cancel"), "click"); // of the keyboard, which needs no time
    assert.deepEqual(canceled.told, ["closed"]);
});

test("Tab goes between the two buttons, and a key shows the Cancel of an iPhone", () => {
    for (const isCompact of [false, true]) {
        const { dialog, button, question, seenAround } = ask({ isCompact });
        assert.equal(dialog.classList.contains("cv-question-keys"), false);
        for (const [title, shiftKey] of [["Delete", false], ["Cancel", false], ["Delete", true], ["Cancel", true]]) {
            assert.equal(key("Tab", { shiftKey }).defaultPrevented, true);
            assert.ok(document.activeElement === button(title), title);
        }
        assert.deepEqual([dialog.classList.contains("cv-question-keys"), seenAround], [true, []]);
        assert.equal(key("Tab", { ctrlKey: true }).defaultPrevented, false, "that one is for the tabs of the browser");
        question.close();
    }
});

test("a held Return does not answer", () => {
    const { isAsking } = ask();
    assert.equal(key("Enter", { repeat: true }).defaultPrevented, true);
    assert.equal(isAsking(), true);
    send(document.activeElement, "keyup", { key: "Enter" });
    assert.equal(key("Enter").defaultPrevented, false, "a new one is the button's");
});

test("a tap beside the card cancels, and a click beside the alert does nothing", () => {
    // The browser gives the dialog a press beside it and one on its own padding alike.
    const tap = (dialog, clientX, clientY) => {
        send(dialog, "pointerdown", { clientX, clientY, pointerType: "touch" });
        send(dialog, "click", { clientX, clientY, detail: 1 });
    };
    const alert = ask();
    at(alert.dialog, 100, 300, 260, 110);
    alert.scheduler.advance(1000);
    tap(alert.dialog, 20, 20);
    assert.equal(alert.isAsking(), true);
    alert.question.close();
    const card = ask({ isCompact: true });
    at(card.dialog, 100, 300, 240, 110);
    tap(card.dialog, 20, 20);
    assert.equal(card.isAsking(), true, "not yet");
    card.scheduler.advance(1000);
    send(all(card.dialog, "h2")[0], "pointerdown");
    send(card.dialog, "click");
    assert.equal(card.isAsking(), true, "a press that began on the card");
    tap(card.dialog, 104, 350);
    assert.equal(card.isAsking(), true, "a tap on the padding of the card");
    tap(card.dialog, 20, 20);
    assert.deepEqual([card.isAsking(), card.told], [false, ["closed"]]);
});

test("the press that was meant for the menu does not take the keyboard from Cancel", () => {
    const { button, scheduler } = ask();
    const isKept = (title) => send(button(title), "mousedown", { detail: 1 }).defaultPrevented;
    assert.deepEqual([isKept("Delete"), isKept("Cancel")], [true, true]);
    scheduler.advance(350);
    assert.deepEqual([isKept("Delete"), isKept("Cancel")], [false, false], "a press of its own is the button's");
});

test("in a shadow root the question knows what has the keyboard, and gives it back", () => {
    const enabled = new ChatEnabled();
    const chat = page.body.appendChild(enabled.node);
    const before = chat.appendChild(document.createElement("button"));
    before.focus();
    const root = inShadowRoot(chat, page);
    const question = new ChatQuestion({ enabled, title: "Delete?", action: "Delete", scheduler: new TestScheduler(), onAction() {} });
    const [cancel, go] = all(chat, "button").slice(1);
    assert.ok(root.activeElement === cancel);
    send(root.activeElement, "keydown", { key: "Tab" }); // a key goes to what has the keyboard in the shadow root
    assert.ok(root.activeElement === go, "Tab goes to the other button");
    question.close();
    assert.ok(root.activeElement === before);
});

test("a question is taken back, by the chat or by the browser, and tells of it once", () => {
    const first = ask();
    first.question.close();
    first.question.close();
    assert.deepEqual([first.told, first.isAsking()], [["closed"], false]);
    const second = ask();
    second.before.remove();
    second.dialog.close();
    assert.deepEqual([second.told, second.isAsking()], [["closed, lost"], false]);
    assert.ok(document.activeElement === page.body);
    const third = ask();
    third.enabled.isEnabled = false;
    assert.deepEqual([third.told, third.isAsking()], [["closed, lost"], false], "the button before is disabled too");
    third.enabled.isEnabled = true;
    third.enabled.isEnabled = false;
    assert.equal(third.told.length, 1);
});

test("the question lets no event of the pointer or the keys out", () => {
    const { chat, dialog, button } = ask();
    const seen = [];
    const types = ["pointerdown", "pointermove", "pointerup", "pointercancel", "mousedown", "mousemove", "mouseup", "click", "auxclick", "dblclick",
        "contextmenu", "touchstart", "touchmove", "touchend", "touchcancel", "wheel", "keydown", "keypress", "keyup"];
    for (const type of types) {
        chat.addEventListener(type, () => seen.push(type));
        for (const node of [dialog, button("Delete")]) assert.equal(send(node, type, { detail: 1, key: "a" }).isStopped, true, type);
    }
    assert.deepEqual(seen, []);
});
