// The view that a page makes (src/ChatView.js) and what gives it its content (src/ChatContent.js): the session, the host, its
// parts and its settings. What the parts do: the other chat tests.

import { afterEach, beforeEach, test } from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { TestTransport } from "./chat-harness.mjs";
import { installChatPage, makeLogger, shownText } from "./chat-page.mjs";
import { send } from "./view-page.mjs";
import { chatConfiguration, ChatContent, ChatView, ConsoleChatLogger, registerTransport } from "../src/ChatView.js";

let page;
let made; // the transports
let chats;
beforeEach(() => {
    page = installChatPage();
    [made, chats] = [[], []];
});
afterEach(() => { for (const chat of chats) chat.leave(); });

registerTransport("view-test", ({ settings }) => {
    const transport = new TestTransport(...settings.capabilities ?? []);
    made.push(transport);
    return transport;
});

const config = (more) => ({ protocol: "view-test", transport: { apiKey: "secret-key", ...more } });
const message = (id, text = id) => ({ type: "message", message: { id, role: "agent", text } });
const transcript = (...items) => ({ version: 1, items });
const answer = (id, text) => [
    { event: "messageStart", itemID: id, role: "agent" }, { event: "messageDelta", itemID: id, text },
    { event: "messageEnd", itemID: id, stopReason: "end_turn" },
];
const option = (...values) => ({
    event: "configOptionsChanged",
    configOptions: [{ id: "o", name: "O", currentValue: "a", options: values.map((value) => ({ value, name: value })) }],
});
// A session gives the store its events a moment later.
const delivered = () => new Promise(setImmediate);

/** A chat that is not in the page yet. `more` goes into the configuration. */
function build({ settings, values, more, ...host } = {}) {
    const logger = makeLogger();
    const events = [];
    const content = new ChatContent(values);
    const view = new ChatView({ ...chatConfiguration(settings, logger), ...more }, {
        logger, contentSource: content, hostEvents: (event) => events.push(event), ...host,
    });
    const { node } = view;
    const chat = {
        view, node, content, events, logger,
        all: (name) => node.querySelectorAll(name),
        rows: () => node.querySelectorAll(".cv-list")[0].children.filter(({ hidden }) => !hidden).map(shownText),
        // Node has no custom elements, so the test does what the browser would.
        enter() { document.body.append(node); node.chatPlaced(); },
        leave() { node.remove(); node.chatRemoved(); },
        async emit(...events) { for (const event of events) made.at(-1).emit(event); await delivered(); },
    };
    chats.push(chat);
    return chat;
}

/** A chat in the page, with its session. */
async function placed(options) {
    const chat = build(options);
    chat.enter();
    await delivered();
    return chat;
}

// MARK: - The session

test("the session begins in the page, with all that was given by then, and ends when the chat leaves", async () => {
    const chat = build({ values: { config: config() }, more: { emitsEntryEvents: true } });
    chat.content.set("content", transcript(message("a")));
    assert.deepEqual([made.length, chat.rows()], [0, []]);
    chat.enter();
    chat.content.set("append", message("b"));
    await null;
    assert.deepEqual([made.length, made[0].primed, chat.rows()], [1, [["a", "b"]], ["Agenta", "Agentb"]]);

    await chat.emit(...answer("c", "half").slice(0, 2));
    chat.leave();
    assert.equal(made[0].isStopped, true);
    const { json } = chat.events.findLast(({ event }) => event === "entry");
    assert.equal(JSON.parse(json).id, "c", "the host is told of the unfinished answer at once");
    chat.node.chatRemoved();
    chat.content.set("append", message("d")); // while it is away

    chat.enter();
    await null;
    assert.deepEqual([made.length, chat.rows()], [2, ["Agenta", "Agentb", "Agenthalf", "Agentd"]]);
});

test("a chat that is moved keeps its session, and one that leaves at once has none", async () => {
    let asked = 0;
    const observeChatConfig = (handler) => { asked += 1; handler(config()); };
    const chat = await placed({ contentSource: { observeChatConfig } });
    chat.enter();
    await delivered();
    assert.deepEqual([made.length, made[0].isStopped, asked], [1, false, 1]);
    const other = build({ values: { config: config() } });
    other.enter();
    other.leave();
    await delivered();
    assert.equal(made.length, 1);
});

test("a hidden page keeps the session, and a chat that is gone listens to nothing", async () => {
    const before = page.count();
    const chat = await placed({ values: { config: config({ capabilities: ["readReceipts"] }) } });
    document.visibilityState = "hidden";
    send(undefined, "visibilitychange");
    assert.equal(made[0].isStopped, false);
    assert.ok(page.count() > before);
    chat.leave();
    assert.equal(page.count(), before);
});

test("the element is defined once and tells of coming and going, but not of a move", () => {
    const defined = new Map();
    globalThis.HTMLElement = class {};
    globalThis.customElements = {
        get: (name) => defined.get(name),
        define(name, kind) {
            assert.equal(defined.has(name), false);
            defined.set(name, kind);
        },
    };
    try {
        build();
        build();
        const node = new (defined.get("chat-view"))();
        node.connectedCallback(); // one that the page has written itself is no chat
        const told = [];
        Object.assign(node, { chatPlaced: () => told.push("placed"), chatRemoved: () => told.push("removed"), isConnected: true });
        node.connectedCallback();
        node.disconnectedCallback();
        node.isConnected = false;
        node.disconnectedCallback();
        assert.deepEqual(told, ["placed", "removed"]);
    } finally {
        delete globalThis.customElements;
        delete globalThis.HTMLElement;
    }
});

// MARK: - The host

test("a host may leave out everything, and give a content source with one channel", async () => {
    const chat = new ChatView();
    document.body.append(chat.node);
    chat.node.chatPlaced();
    await delivered();
    chat.node.chatRemoved();
    let ended = 0;
    const observeChatContent = (handler) => {
        handler(transcript(message("a")));
        return () => { ended += 1; };
    };
    const other = await placed({ contentSource: { observeChatContent } });
    assert.deepEqual(other.rows(), ["Agenta"]);
    other.leave();
    assert.equal(ended, 1);
});

test("each item that a content source appends while it is asked is shown", async () => {
    const contentSource = { observeChatAppend: (handler) => { for (const id of ["a", "b", "c"]) handler(message(id)); } };
    assert.deepEqual((await placed({ contentSource })).rows(), ["Agenta", "Agentb", "Agentc"]);
});

test("a content source that fails stops nothing else, and its message is not shown", async () => {
    const fail = () => { throw new RangeError("secret-key"); };
    const contentSource = {
        observeChatConfig: fail,
        observeChatContent: (handler) => { handler(transcript(message("a"))); return fail; },
        observeChatLead: () => undefined, // it returns nothing to end it
        observeChatSearch: () => { throw "secret-key"; }, // not an Error
    };
    const chat = await placed({ contentSource });
    assert.deepEqual(chat.rows(), ["Agenta"]);
    chat.leave();
    const errors = chat.logger.messages.filter(({ level }) => level === "error").map(({ message: text }) => text);
    assert.equal(errors.length, 3);
    for (const text of errors) assert.ok(/\((RangeError|string)\)/.test(text) && !text.includes("secret"), text);
});

test("a member of the host that is null is left out, and one of another kind is refused at once", async () => {
    const chat = new ChatView(chatConfiguration({}, makeLogger()), { logger: null, contentSource: null, hostEvents: null, allowsLink: null, remoteImageRule: null });
    document.body.append(chat.node);
    chat.node.chatPlaced();
    await delivered();
    chat.node.chatRemoved();
    const [warn, debug] = [console.warn, console.debug];
    console.warn = console.debug = () => {};
    try {
        assert.ok(new ChatView(undefined, null).node);
    } finally {
        Object.assign(console, { warn, debug });
    }
    const wrong = { logger: () => {}, contentSource: "local", hostEvents: { send() {} }, allowsLink: true, remoteImageRule: "automatic" };
    for (const [name, value] of Object.entries(wrong)) {
        assert.throws(() => new ChatView(chatConfiguration({}, makeLogger()), { [name]: value }), (error) => error instanceof TypeError && error.message.includes(name), name);
    }
});

test("a content source is not heard any more once the chat is gone, also when it goes at the first value", async () => {
    const handlers = [];
    const keep = (handler) => { handlers.push(handler); };
    const chat = await placed({ contentSource: { observeChatContent: keep } });
    chat.leave();
    handlers[0](transcript(message("late")));
    assert.deepEqual(chat.rows(), []);
    chat.enter();
    await delivered();
    handlers[0](transcript(message("from before")));
    assert.deepEqual(chat.rows(), []);
    handlers[1](transcript(message("new")));
    assert.deepEqual(chat.rows(), ["Agentnew"]);

    let ended = 0;
    const observe = () => () => { ended += 1; };
    const other = build({ contentSource: {
        observeChatConfig(handler) { handler(config()); other.leave(); return () => { ended += 1; }; },
        observeChatContent: observe, observeChatSearch: observe,
    } });
    other.enter();
    await delivered();
    assert.deepEqual([made.length, ended], [0, 1], "the channels after it are not asked");

    // At its second channel: what was begun ends once, and the channels after it are not asked.
    const ends = [];
    const asked = [];
    const late = build({ contentSource: {
        observeChatConfig(handler) { asked.push("config"); handler(config()); return () => ends.push("config"); },
        observeChatContent() { asked.push("content"); late.leave(); return () => ends.push("content"); },
        observeChatAppend() { asked.push("append"); return () => ends.push("append"); },
    } });
    late.enter();
    await delivered();
    assert.deepEqual([made.length, asked, ends], [0, ["config", "content"], ["config", "content"]]);
});

test("each event goes to the host, and entries only when it saves them", async () => {
    const events = [...answer("m", "Hi"), { event: "error", message: "no", recoverable: true },
        { event: "permissionRequest", request: { id: "p", title: "May I?", options: [] } }];
    const names = async (more) => {
        const chat = await placed({ values: { config: config() }, more });
        await chat.emit(...events);
        return chat.events.map(({ event, json }) => (json ? `${event} ${JSON.parse(json).type}` : event));
    };
    const plain = ["messageFinalized", "error", "toolApprovalRequested"];
    assert.deepEqual(await names(), plain);
    const saved = await names({ emitsEntryEvents: true });
    assert.deepEqual(saved.filter((name) => !name.startsWith("entry")), plain);
    assert.ok(saved.includes("entry message"));
});

test("the host decides about links, and may give a file", async () => {
    const asked = [];
    const allowsLink = (address) => { asked.push(address); return false; };
    const values = { content: transcript(message("a", "[web](https://a.example/)")), config: config() };
    const chat = await placed({ allowsLink, values, more: { attachEnabled: true } });
    assert.deepEqual([asked, chat.all("a").map((link) => link.getAttribute("href"))], [["https://a.example/"], [null]]);
    const [attach] = chat.all(".cv-attach");
    assert.equal(attach.hidden, false);
    attach.click();
    assert.deepEqual(chat.events, [{ event: "attach" }]);
    assert.equal((await placed({ values })).all(".cv-attach").filter(({ hidden }) => !hidden).length, 0);
});

test("the host's remoteImageRule reaches the pictures of both alignments, and one that throws loads nothing", async () => {
    const picture = { type: "image", id: "i", role: "agent", image: { url: "https://known.example/b.png", alt: "x" } };
    const values = { content: transcript(message("a", "![x](https://known.example/a.png)"), picture) };
    const loaded = async (settings, remoteImageRule) => {
        page = installChatPage();
        const chat = await placed({ settings, values, remoteImageRule });
        return [page.images().length, chat.all(".rt-image-held").length];
    };
    for (const alignment of ["single", "dual"]) {
        assert.deepEqual(await loaded({ appearance: { alignment }, remoteImages: "on-click" }, () => "automatic"), [2, 0], alignment);
        assert.deepEqual(await loaded({ appearance: { alignment } }, () => { throw new Error("secret text"); }), [0, 2], alignment);
    }
});

test("a search of the host is shown, before the chat is in the page and after", async () => {
    const chat = build({ values: { content: transcript(message("a", "one two")), search: "one" } });
    const [bar] = chat.all(".rt-find-bar");
    const field = () => bar.querySelectorAll("input")[0].value;
    chat.enter();
    await delivered();
    assert.deepEqual([bar.hidden, field()], [false, "one"]);
    chat.content.set("search", "two");
    assert.equal(field(), "two");
    chat.content.set("search", "");
    assert.equal(bar.hidden, true);
});

// MARK: - ChatContent

test("a ChatContent keeps the last value of each name, and refuses another name", () => {
    const content = new ChatContent({ lead: [1] });
    const told = [];
    const handler = (value) => told.push(value);
    const ends = [content.observeChatLead(handler), content.observeChatLead(handler)];
    content.set("lead", [2]);
    content.set("append", {});
    ends[0]();
    content.set("lead", null);
    ends[1]();
    content.set("lead", [3]);
    assert.deepEqual([told, content.get("lead")], [[[1], [1], [2], [2], null], [3]]);
    assert.throws(() => content.set("contents", 1), /no 'contents'/);
    assert.throws(() => new ChatContent({ transport: {} }), TypeError);
});

// MARK: - Its parts and settings

test("the parts are in their order, and a chat to read has none for writing and no session", async () => {
    const names = ({ node }) => node.children[0].children.map(({ className }) => className.split(" ").find((name) => name.startsWith("cv-")));
    const parts = ["cv-find", "cv-plan", "cv-transcript", "cv-permission", "cv-commands", "cv-composer", "cv-status-bar"];
    assert.deepEqual(names(build()), parts);
    const reader = await placed({ settings: { readOnly: true }, values: { config: config(), content: transcript(message("a")) } });
    assert.deepEqual(names(reader), parts.filter((name) => !["cv-commands", "cv-composer"].includes(name)));
    assert.deepEqual([made.length, reader.rows()], [0, ["Agenta"]]);
    assert.deepEqual(names(build({ settings: { showFindBar: false } })), parts.slice(1));
});

test("the configuration has to be one, and needs neither settings nor a logger", () => {
    assert.throws(() => new ChatView({ readOnly: true }), /chatConfiguration/);
    assert.equal(chatConfiguration().placeholder, "Message");
    const [warn, debug] = [console.warn, console.debug];
    const told = [];
    console.warn = (text) => told.push(["warn", text]);
    console.debug = (text) => told.push(["debug", text]);
    try {
        chatConfiguration({ remoteImages: false, surfaces: { plan: "inline" } });
        new ConsoleChatLogger().log("x", "verbose");
    } finally {
        Object.assign(console, { warn, debug });
    }
    assert.deepEqual(told.map(([method]) => method).sort(), ["debug", "debug", "warn"]);
});

test("a disabled chat takes no text and no key, and does again afterwards", async () => {
    const chat = await placed({ values: { config: config() } });
    const [field] = chat.all(".cv-field");
    const [bar] = chat.all(".rt-find-bar");
    const find = () => { for (const key of ["metaKey", "ctrlKey"]) send(field, "keydown", { key: "f", [key]: true }); }; // a Mac, and others
    chat.view.isEnabled = false;
    find();
    assert.deepEqual([chat.view.isEnabled, field.disabled, bar.hidden], [false, true, true]);
    chat.view.isEnabled = true;
    assert.deepEqual([chat.view.isEnabled, field.disabled], [true, false]);
    find();
    assert.equal(bar.hidden, false);
    const steps = () => [".rt-find-previous", ".rt-find-next"].map((name) => bar.querySelectorAll(name)[0].disabled);
    chat.content.set("content", transcript(message("a", "one two")));
    chat.content.set("search", "one");
    await new Promise((resolve) => setTimeout(resolve, 200)); // the find waits for the next letter
    assert.deepEqual(steps(), [false, false]);
    chat.view.isEnabled = false;
    assert.deepEqual(steps(), [true, true]);
});

test("without a choice of the page the size class follows the screen, while the chat is in the page", async () => {
    const listeners = new Set();
    const screen = { matches: false, addEventListener: (_, one) => listeners.add(one), removeEventListener: (_, one) => listeners.delete(one) };
    globalThis.matchMedia = (query) => (query.includes("480px") ? screen : { matches: false, addEventListener() {}, removeEventListener() {} });
    try {
        const chat = await placed();
        screen.matches = true;
        for (const listener of listeners) listener();
        assert.equal(chat.node.classList.contains("cv-compact"), true);
        chat.leave();
        assert.equal(listeners.size, 0);
    } finally {
        delete globalThis.matchMedia;
    }
});

test("the size class is a class of the node, for the chat and for RichText", () => {
    const { view, node } = build();
    const isCompact = () => ["cv-view", "cv-compact", "rt-size-compact"].map((name) => node.classList.contains(name));
    assert.deepEqual([view.sizeClass, isCompact()], [undefined, [true, false, false]]);
    view.sizeClass = "compact";
    assert.deepEqual([view.sizeClass, isCompact()], ["compact", [true, true, true]]);
});

test("Return sends, and the keyboard goes to the field when the option it was in is gone", async () => {
    const chat = await placed({ values: { config: config() } });
    const [field] = chat.all(".cv-field");
    field.focus();
    field.value = "Hello";
    send(field, "input");
    send(field, "keydown", { key: "Enter" });
    assert.deepEqual(made[0].commands, ["prompt Hello"]);
    await chat.emit(...answer("m", "Hi"), option("a", "b"));
    chat.all(".cv-option-button")[0].focus();
    await chat.emit({ event: "configOptionsChanged", configOptions: [] });
    assert.ok(document.activeElement === field);
});

test("a menu that is open closes when the chat leaves", async () => {
    const chat = await placed({ values: { config: config() } });
    const before = page.count();
    await chat.emit(option("a", "b"));
    const [trigger] = chat.all(".cv-option-button");
    trigger.click();
    send(undefined, "keyup"); // of the key that has opened it
    assert.deepEqual([trigger.getAttribute("aria-expanded"), chat.all(".cv-menu").length], ["true", 1]);
    chat.leave();
    assert.deepEqual([trigger.getAttribute("aria-expanded"), chat.all(".cv-menu").length], ["false", 0]);
    assert.ok(page.count() < before);
});

test("Reply and Edit in the menu of a message reach the composer, and the menu closes when the chat leaves", async () => {
    const settings = { appearance: { alignment: "dual" }, features: { replies: true, editing: true } };
    const own = { type: "message", message: { id: "a", role: "local", text: "Lunch?" } };
    const values = { config: config({ capabilities: ["replies", "editing", "messageIdentity"] }), content: transcript(own) };
    const chat = await placed({ settings, values });
    const open = () => send(chat.all(".cv-held")[0], "contextmenu", { clientX: 5, clientY: 5 });
    const choose = (title) => {
        open();
        chat.all(".cv-menu-row").find((row) => shownText(row) === title).click();
    };
    const [field] = chat.all(".cv-field");
    choose("Reply");
    assert.match(shownText(chat.all(".cv-composer")[0]), /Reply/);
    choose("Edit");
    assert.equal(field.value, "Lunch?");
    open();
    assert.equal(chat.all(".cv-menu").length, 1);
    chat.leave();
    assert.equal(chat.all(".cv-menu").length, 0);
});

// MARK: - What the page needs

test("a chat without its stylesheet says so once in the page, after a while", async (t) => {
    t.mock.timers.enable({ apis: ["setTimeout"] });
    let size = "13px";
    globalThis.getComputedStyle = () => ({ direction: "ltr", getPropertyValue: () => size });
    const enter = async () => {
        const chat = build();
        chat.enter();
        await null;
        return chat;
    };
    const styled = await enter();
    t.mock.timers.tick(3000);
    size = "";
    const gone = await enter();
    gone.leave();
    // Out of the page again while its content source is asked, where nothing is styled.
    const taken = build({ contentSource: { observeChatConfig() { taken.leave(); } } });
    taken.enter();
    await null;
    const [first, second] = [await enter(), await enter()];
    t.mock.timers.tick(2999);
    const counts = () => [styled, gone, taken, first, second].map(({ logger }) => logger.warningCount());
    assert.deepEqual(counts(), [0, 0, 0, 0, 0]);
    t.mock.timers.tick(1);
    assert.deepEqual(counts(), [0, 0, 0, 1, 0]);
    assert.ok(first.logger.warned("chatview.css"));
});

test("README.md names every variable that a page can set, every channel and every event", () => {
    const read = (path) => readFileSync(new URL(path, import.meta.url), "utf8");
    const readme = read("../README.md");
    const variables = new Set([...read("../src/chatview.css").matchAll(/var\((--cv-(?!i-)[a-z-]+)/g)].map(([, name]) => name));
    const events = [...read("../src/ChatHostEvents.js").matchAll(/^\/\/ {3}"(\w+)"/gm)].map(([, name]) => name);
    assert.ok(variables.size > 10 && events.length === 8);
    for (const name of [...variables, ...events, "config", "content", "append", "lead", "search"]) assert.ok(readme.includes(`\`${name}\``), name);
    const named = [...readme.matchAll(/^\| `(--cv-[a-z-]+)`/gm)].map(([, name]) => name);
    assert.deepEqual(named.filter((name) => !variables.has(name)), []);
});
