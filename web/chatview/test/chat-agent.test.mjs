// Tests for what an agent shows beside its messages in a chat: its thoughts, its plan, the status line and the
// slash commands (src/view/ChatRows.js, ChatPlanPanel.js, ChatStatusBar.js, ChatCommandMenu.js). How they look is checked in a browser.

import { test, beforeEach } from "node:test";
import assert from "node:assert/strict";
import { installChatPage, textOf } from "./chat-page.mjs";
import { openChat } from "./chat-whole.mjs";
import { key } from "./view-page.mjs";

let page;
beforeEach(() => { page = installChatPage(); });

const one = (node, name) => node.querySelectorAll(name)[0];

const chatWith = (properties) => openChat({ properties });

const header = (node) => one(node, ".cv-disclosure-header");
const title = (node) => textOf(one(node, ".cv-disclosure-title"));
const isOpen = (node) => header(node).getAttribute("aria-expanded") === "true" && one(node, ".cv-disclosure-body") !== undefined;

// MARK: - Thoughts

const thought = (itemID, text) => ({ event: "thoughtDelta", itemID, text });

async function transcript(surfaces) {
    const chat = await chatWith({ surfaces });
    return { ...chat, node: chat.view.node, thoughts: () => chat.all(".cv-thought") };
}

test("a thought is folded, and its caption says whether it goes on", async () => {
    const chat = await transcript({});
    chat.route(thought("a", "I **look**"));
    const [row] = chat.thoughts();
    assert.deepEqual([title(row), isOpen(row), header(row).tagName, header(row).type], ["Thinking\u2026", false, "BUTTON", "button"]);
    chat.route({ event: "messageStart", itemID: "m", role: "agent" });
    assert.equal(title(row), "Thoughts");
    assert.equal(textOf(row), "Thoughts", "nothing is drawn that is not seen");
    header(row).fire("click");
    assert.equal(isOpen(row), true);
    assert.equal(textOf(one(row, ".cv-richtext")), "I look", "as Markdown");
    header(row).fire("click");
    assert.equal(isOpen(row), false);
});

test("a thought that is open shows what comes, and one that is folded has it all once it is opened", async () => {
    const chat = await transcript({ thoughts: "inline" });
    chat.route(thought("a", ""));
    const [row] = chat.thoughts();
    assert.deepEqual([isOpen(row), textOf(one(row, ".cv-richtext"))], [true, "\u2026"], "something to see before the first word");
    chat.route(thought("a", "one"));
    chat.scheduler.advance(1000);
    assert.equal(textOf(one(row, ".cv-richtext")), "one");
    header(row).fire("click");
    chat.route(thought("a", " two"));
    chat.scheduler.advance(1000);
    assert.equal(chat.thoughts()[0], row, "the reader's choice stays");
    assert.equal(isOpen(row), false);
    header(row).fire("click");
    assert.equal(textOf(one(row, ".cv-richtext")), "one two");
});

// MARK: - The plan

const plan = (...steps) => ({ event: "plan", plan: steps.map(([content, status], id) => ({ id, content, status })) });

async function planPanel(surfaces) {
    const chat = await chatWith({ surfaces });
    const node = chat.one(".cv-plan");
    return { ...chat, node, rows: () => node.querySelectorAll(".cv-plan-entry") };
}

test("the plan is there once there is one, and says how many steps are done", async () => {
    const chat = await planPanel({});
    assert.equal(chat.node.hidden, true);
    chat.route(plan(["<b>Find</b>", "completed"], ["Edit", "in_progress"], ["Test", "pending"]));
    assert.deepEqual([chat.node.hidden, title(chat.node), isOpen(chat.node)], [false, "Plan (1/3)", true]);
    assert.deepEqual(chat.rows().map((row) => [textOf(row), one(row, ".cv-status").getAttribute("aria-label")]),
        [["<b>Find</b>", "Done"], ["Edit", "Running"], ["Test", "Waiting"]]);
    chat.route(plan());
    assert.equal(chat.node.hidden, true);
});

test("a new plan takes the place of the old one, and a step that is as it was keeps its row", async () => {
    const chat = await planPanel({});
    chat.route(plan(["Find", "in_progress"], ["Edit", "in_progress"], ["Test", "pending"]));
    const [, edit] = chat.rows();
    // Taken out of the page, even to be put back at once, its spinner would start anew.
    let parent = edit.parentNode;
    let detached = 0;
    Object.defineProperty(edit, "parentNode", { configurable: true, get: () => parent, set(value) { detached += value === null ? 1 : 0; parent = value; } });
    header(chat.node).fire("click");
    chat.route(plan(["Find", "completed"], ["Edit", "in_progress"]));
    assert.equal(detached, 0, "the running step stays in the page");
    assert.equal(isOpen(chat.node), false, "the reader's choice stays");
    header(chat.node).fire("click");
    assert.equal(chat.rows().length, 2);
    assert.equal(chat.rows()[1], edit);
    assert.equal(one(chat.rows()[0], ".cv-status").getAttribute("aria-label"), "Done");
    assert.equal(title(chat.node), "Plan (1/2)");
    chat.route(plan(["Find", "completed"]));
    assert.equal(chat.rows().length, 1);
});

test("a plan that scrolls can be scrolled by the keyboard, also once the chat has become lower", async () => {
    const chat = await planPanel({});
    chat.route(plan(["Find", "pending"]));
    const list = one(chat.node, ".cv-plan-list");
    assert.equal(list.tabIndex, undefined);
    Object.assign(list, { scrollHeight: 120, clientHeight: 80 });
    page.resized(list);
    assert.equal(list.tabIndex, 0);
});

test("the surface folds the plan or leaves it out", async () => {
    const folded = await planPanel({ plan: "collapsed" });
    folded.route(plan(["Find", "pending"]));
    assert.deepEqual([folded.node.hidden, isOpen(folded.node)], [false, false]);
    const hidden = await planPanel({ plan: "hidden" });
    hidden.route(plan(["Find", "pending"]));
    assert.equal(hidden.node.hidden, true);
});

// MARK: - The status line

const usage = (more) => ({ event: "usage", usage: { used: 2350, ...more } });
const choice = (value, name) => ({ value, name });
const MODEL = { id: "model", name: "Model", currentValue: "a", options: [choice("a", "Demo")] };
const MODE = { id: "mode", name: "Mode", currentValue: "ask", options: [choice("ask", "Ask"), choice("code", "<b>Code</b>")] };
const options = (...configOptions) => ({ event: "configOptionsChanged", configOptions });

async function statusBar(properties) {
    const chat = await chatWith(properties);
    const { node } = chat.statusBar;
    const trigger = () => one(node, ".cv-option-button");
    return {
        ...chat, node, trigger,
        options: () => one(node, ".cv-options").children,
        usage: () => one(node, ".cv-usage").textContent,
        context: one(node, ".cv-context"),
        /** The rows of the menu that is open. */
        rows: () => chat.all(".cv-menu-row"),
        choices: () => chat.all(".cv-menu-row").map((row) => [textOf(row), row.getAttribute("aria-checked")]),
        isOpen: () => chat.all(".cv-menu").length === 1,
        chosen: () => chat.transport.sent.filter(({ command }) => command === "setConfigOption").map(({ optionID, value }) => [optionID, value]),
    };
}

test("the status line is there once it has something to say", async () => {
    const chat = await statusBar();
    assert.equal(chat.node.hidden, true);
    chat.route(usage());
    assert.deepEqual([chat.node.hidden, chat.usage(), chat.context.textContent], [false, "2.4k tokens", "Context loaded"]);
    const other = await statusBar();
    other.store.state.set({ contextState: "pending" });
    assert.deepEqual([other.node.hidden, other.usage(), other.context.textContent], [false, "", "Context on next message"]);
    assert.match(other.context.title, /with your next message/);
});

test("the usage is short, with the cost in its currency", async () => {
    const chat = await statusBar();
    for (const [more, text] of [
        [{ used: 999, size: 0 }, "999 tokens"],
        [{ used: 1000, size: 200_000, costAmount: 0 }, "1.0k / 200.0k tokens"],
        [{ size: 200_000, costAmount: 0.0123, costCurrency: "USD" }, "2.4k / 200.0k tokens \u00B7 $0.0123"],
        [{ costAmount: 1.5, costCurrency: "EUR" }, "2.4k tokens \u00B7 1.5000 EUR"],
        [{ costAmount: 1.5 }, "2.4k tokens \u00B7 1.5000"],
    ]) {
        chat.route(usage(more));
        assert.equal(chat.usage(), text);
    }
});

test("an option with one choice is a text, and one with more a menu that shows what the agent has confirmed", async () => {
    const chat = await statusBar();
    chat.route(options(MODEL, MODE));
    const [model, mode] = chat.options();
    assert.deepEqual([textOf(model), model.querySelectorAll("button").length], ["Model: Demo", 0]);
    assert.equal(textOf(mode), "Mode: Ask");
    const trigger = chat.trigger();
    trigger.focus();
    trigger.fire("click");
    assert.deepEqual([chat.isOpen(), trigger.getAttribute("aria-expanded")], [true, "true"]);
    assert.deepEqual(chat.choices(), [["Ask", "true"], ["<b>Code</b>", "false"]]);
    chat.rows()[1].click();
    assert.deepEqual([chat.isOpen(), trigger.getAttribute("aria-expanded")], [false, "false"]);
    assert.ok(document.activeElement === trigger, "the keyboard goes back to the button");
    assert.deepEqual(chat.chosen(), [["mode", "code"]]);
    assert.equal(textOf(mode), "Mode: Ask", "nothing is shown before the agent confirms");
    chat.route(options(MODEL, { ...MODE, currentValue: "code" }));
    assert.ok(chat.trigger() === trigger, "the control stays");
    assert.equal(textOf(mode), "Mode: <b>Code</b>");
    trigger.fire("click");
    assert.deepEqual(chat.choices().map(([, isOn]) => isOn), ["false", "true"]);
    chat.route(options({ ...MODEL, currentValue: "x" }));
    assert.deepEqual(chat.options().map(textOf), ["Model: x"], "a value without a name");
    chat.route(options({ ...MODEL, options: MODE.options }));
    assert.equal(chat.options()[0].querySelectorAll("button").length, 1, "an option that has got more choices");
});

test("a menu that is open closes when its option changes, and when the chat is disabled or leaves the page", async () => {
    const chat = await statusBar();
    const trigger = () => chat.trigger();
    const more = { ...MODE, options: [choice("all", "Allow all"), ...MODE.options] };
    for (const [name, change] of [
        ["another choice is made", () => chat.route(options({ ...MODE, currentValue: "code" }))],
        ["there is one more", () => chat.route(options(more))],
        ["Escape", () => key("Escape")],
        ["disabled", () => { chat.ctx.enabled.isEnabled = false; }],
        ["gone", () => chat.route(options(MODEL))],
        ["away", () => chat.leave()],
    ]) {
        chat.ctx.enabled.isEnabled = true;
        chat.route(options(MODE));
        const button = trigger();
        button.fire("click");
        chat.route(options(MODE), usage());
        assert.equal(chat.isOpen(), true, "nothing about it has changed");
        change();
        assert.deepEqual([chat.isOpen(), button.getAttribute("aria-expanded")], [false, "false"], name);
    }
    assert.deepEqual(chat.chosen(), []);
});

test("the keyboard goes to the first choice of a menu that was opened with it, and not with the mouse", async () => {
    const chat = await statusBar();
    chat.route(options(MODE));
    const focusedAfter = (click) => {
        chat.trigger().fire("click", click);
        const { activeElement } = document;
        chat.statusBar.close();
        return activeElement.className.split(" ")[0];
    };
    assert.deepEqual([focusedAfter({ detail: 0 }), focusedAfter({ detail: 1 })], ["cv-menu-row", "cv-menu"]);
});

test("the keyboard in an option that moves stays there, and goes to the field for one that is gone or has become a text", async () => {
    const chat = await statusBar();
    chat.route(options(MODEL, MODE));
    const trigger = chat.trigger();
    const open = () => { trigger.focus(); trigger.fire("click"); };
    const isIn = (node) => document.activeElement === node;
    open();
    chat.route(options(MODE, MODEL));
    assert.ok(isIn(trigger) && chat.trigger() === trigger, "the same control");
    assert.deepEqual(chat.options().map(textOf), ["Mode: Ask", "Model: Demo"]);
    open();
    chat.route(options({ ...MODE, options: [choice("ask", "Ask")] }, MODEL));
    assert.deepEqual([isIn(chat.field), chat.isOpen()], [true, false]);
    chat.latest.focus();
    chat.route(options(MODE));
    chat.route(options(MODEL));
    assert.ok(isIn(chat.latest), "not when the keyboard is somewhere else");
    chat.route(options(MODE));
    chat.trigger().focus();
    chat.route(options());
    assert.ok(isIn(chat.field));
});

test("two options of one id keep their own controls", async () => {
    const chat = await statusBar();
    chat.route(options(MODE, { ...MODE, name: "Other" }));
    chat.route(options(MODE, { ...MODE, name: "Another" }));
    assert.deepEqual(chat.options().map(textOf), ["Mode: Ask", "Another: Ask"]);
});

test("a chat to read shows the usage and nothing of a context", async () => {
    const chat = await statusBar({ readOnly: true });
    chat.store.state.set({ usage: { used: 5 }, contextState: "fresh" });
    assert.deepEqual([chat.node.hidden, chat.usage(), chat.context.hidden], [false, "5 tokens", true]);
    chat.store.state.set({ usage: undefined });
    assert.equal(chat.node.hidden, true);
});

// MARK: - The slash commands

async function composer(properties) {
    const chat = await chatWith(properties);
    const { commandMenu } = chat.composer;
    return { ...chat, view: chat.composer, menu: commandMenu, rows: () => commandMenu.querySelectorAll(".cv-command") };
}
const commands = (...names) => ({ event: "commandsAvailable", commands: names.map((name) => ({ name, description: `Does <i>${name}</i>` })) });

test("a slash lists the commands, and each letter leaves fewer", async () => {
    const chat = await composer();
    chat.route(commands("init", "review", "compact", "context", "cost", "clear", "help"));
    assert.equal(chat.menu.hidden, true);
    chat.type("/");
    assert.equal(chat.menu.hidden, false);
    assert.deepEqual(chat.rows().map((row) => textOf(row.children[0])), ["/init", "/review", "/compact", "/context", "/cost"]);
    assert.equal(textOf(chat.rows()[0].children[1]), "Does <i>init</i>", "as text");
    assert.equal(chat.rows()[0].children[0].dir, "auto", "a slash before the name also in a page from right to left");
    assert.equal(textOf(one(chat.menu, ".cv-commands-more")), "2 more\u2026 keep typing to narrow");
    chat.type("/co");
    assert.deepEqual(chat.rows().map((row) => textOf(row.children[0])), ["/compact", "/context", "/cost"]);
    assert.equal(chat.menu.querySelectorAll(".cv-commands-more").length, 0);
    chat.type("/comp");
    assert.equal(chat.rows().length, 1);
    const [same] = chat.rows();
    chat.type("/compa");
    assert.equal(chat.rows()[0], same, "a row that stays is not drawn anew under the pointer");
    chat.type("/x");
    assert.equal(chat.menu.hidden, true);
    chat.type("a /co");
    assert.equal(chat.menu.hidden, true);
});

test("a command goes into the field and is sent as a message", async () => {
    const chat = await composer();
    chat.route(commands("review"));
    chat.type("/re");
    const [row] = chat.rows();
    assert.equal(row.fire("mousedown").defaultPrevented, true, "the field keeps the keyboard");
    row.fire("click");
    assert.deepEqual([chat.field.value, document.activeElement, chat.menu.hidden], ["/review ", chat.field, true]);
    assert.deepEqual(chat.transport.commands, []);
    chat.field.fire("keydown", { key: "Enter" });
    assert.deepEqual(chat.transport.commands, ["prompt /review"]);
});

test("the commands that come later are listed, and none while a permission waits", async () => {
    const chat = await composer();
    chat.type("/");
    assert.equal(chat.menu.hidden, true);
    chat.route(commands("review"));
    assert.equal(chat.rows().length, 1);
    chat.route({ event: "toolCall", toolCall: { id: "t", title: "T", kind: "execute", status: "pending", contentText: "" } },
        { event: "permissionRequest", request: { id: "p", toolCallID: "t", title: "May I?", options: [{ id: "y", name: "Yes", kind: "allow_once" }] } });
    assert.equal(chat.menu.hidden, true);
    chat.store.respondToPermission("p", "y");
    assert.equal(chat.menu.hidden, false);
    chat.route(commands());
    assert.equal(chat.menu.hidden, true);
});

test("the list keeps still while an input method composes, and a click on it writes nothing", async () => {
    const chat = await composer();
    chat.route(commands("review", "reset"));
    chat.type("/");
    chat.field.fire("compositionstart");
    chat.type("/res");
    assert.equal(chat.rows().length, 2);
    chat.route(commands("review"));
    assert.equal(chat.rows().length, 2);
    chat.rows()[0].fire("click");
    assert.equal(chat.field.value, "/res");
    chat.field.fire("compositionend");
    assert.equal(chat.menu.hidden, true, "what the text and the agent say now");
    chat.type("/re");
    chat.field.fire("compositionstart");
    chat.store.state.set({ pendingPermissions: [{ id: "p", title: "", options: [] }] });
    assert.equal(chat.menu.hidden, true, "a field that is disabled takes no command");
    chat.store.state.set({ pendingPermissions: [] });
    chat.rows()[0].fire("click");
    assert.equal(chat.field.value, "/review ", "and has forgotten the input method");
});

test("the keyboard of something that is gone goes to the field, or to Stop, or waits for the field", async () => {
    const chat = await composer();
    chat.view.takeFocus();
    assert.ok(document.activeElement === chat.field);
    chat.field.blur();
    chat.store.state.set({ pendingPermissions: [{ id: "p", title: "", options: [] }] });
    chat.view.takeFocus();
    assert.ok(document.activeElement !== chat.field);
    chat.store.state.set({ pendingPermissions: [] });
    assert.ok(document.activeElement === chat.field);
    chat.field.blur();
    chat.store.state.set({ isStreaming: true, pendingPermissions: [{ id: "p", title: "", options: [] }] });
    chat.view.takeFocus();
    assert.ok(document.activeElement === chat.stop);
    chat.stop.fire("click", { detail: 0 });
    assert.deepEqual(chat.transport.commands, [], "a key that was meant for something else does not stop the answer");
});

// MARK: - Direction

test("the texts of others run as their first letter says, and code from left to right", async () => {
    const chat = await transcript({});
    chat.route({ event: "toolCall", toolCall: { id: "t", title: "T", kind: "execute", status: "pending", contentText: "", rawInput: "ls", rawOutput: "a",
        diff: { path: "a.txt", oldText: "a", newText: "b" } } }, { event: "system", text: "S" }, { event: "error", message: "E", recoverable: true });
    const dirs = (name) => chat.node.querySelectorAll(name).map(({ dir }) => dir);
    one(chat.node, ".cv-tool-header").fire("click");
    assert.deepEqual(dirs(".cv-tool-title"), ["auto"]);
    assert.deepEqual([dirs(".cv-tool-code"), dirs(".cv-tool-path"), dirs(".cv-diff")], [["ltr", "ltr"], ["ltr"], ["ltr"]]);
    assert.deepEqual(chat.node.querySelectorAll(".cv-caption").map((row) => row.children.at(-1).dir), ["auto", "auto"]);
    chat.route({ event: "messageStart", itemID: "m", role: "agent" });
    assert.deepEqual(dirs(".cv-role"), ["auto"], "the name of who wrote it");
    const panel = await planPanel({});
    panel.route(plan(["Find", "pending"]));
    assert.equal(one(panel.node, ".cv-plan-text").dir, "auto");
    const bar = await statusBar();
    bar.route(options(MODEL, MODE));
    assert.deepEqual(bar.options().map((node) => node.querySelectorAll("bdi").map(textOf)), [["Model", "Demo"], ["Mode", "Ask"]]);
    const field = await composer();
    field.route(commands("review"));
    field.type("/");
    assert.deepEqual(field.rows()[0].children.map(({ dir }) => dir), ["auto", "auto"]);
});
