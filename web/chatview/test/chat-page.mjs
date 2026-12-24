// The page for the tests of whole parts of a chat: that of view-page.mjs, with what the rows and the composer use beside it. A
// test sets the size and the place of a node: `clientHeight`, `scrollHeight` and `getBoundingClientRect`.

import { makeLogger } from "./dom-stub.mjs";
import { TestTransport, make } from "./chat-harness.mjs";
import { installPage, send } from "./view-page.mjs";
import { ChatEnabled } from "../src/ChatEnabled.js";
import { ChatTranscriptView } from "../src/view/ChatTranscriptView.js";

export { makeLogger };

/** The text of a node, also of what is hidden. */
export const textOf = (node) => node.textContent;
/** The text of a node without what is hidden. */
export const shownText = (node) => (node.nodeType === 3 ? node.data : node.hidden ? "" : node.childNodes.map(shownText).join(""));

/** Turns of the queue of promises, for what a view does a moment later. */
export const settled = async () => { for (let turn = 0; turn < 5; turn += 1) await null; };

/**
 * A new page. `images()` are all that were made, also those that are not in the page. `resized(node)` tells that the size of a
 * node has changed.
 */
export function installChatPage(size) {
    const page = installPage(size);
    const { document } = page;
    const created = [];
    const observers = new Set();
    extended(page.body);
    const { createElement } = document;
    document.createElement = (tag) => {
        const node = extended(createElement(tag));
        created.push(node);
        return node;
    };
    globalThis.getComputedStyle = () => ({ direction: "ltr", overflowY: "auto" });
    globalThis.ResizeObserver = class {
        nodes = new Set();
        constructor(tell) { this.tell = tell; observers.add(this); }
        observe(node) { this.nodes.add(node); }
        disconnect() { this.nodes.clear(); }
    };
    for (const name of ["CSS", "getSelection", "Highlight"]) delete globalThis[name];
    globalThis.StaticRange = class { constructor(ends) { Object.assign(this, ends); } };
    return {
        ...page,
        images: () => created.filter(({ localName }) => localName === "img"),
        resized: (node) => { for (const { nodes, tell } of observers) if (nodes.has(node)) tell([]); },
    };
}

/** What the parts of a chat share. */
export function makeContext({ logger = makeLogger(), isCompact = false, allowsLink } = {}) {
    return { logger, allowsLink, enabled: new ChatEnabled(), sizeClass: { isCompact } };
}

/** A transcript in the page, on a store with a transport that has these capabilities, or with none for `isConfigured` false. */
export async function openTranscript({
    properties, capabilities = [], isConfigured = true, attachEnabled, isCompact, allowsLink, items = [], participants,
} = {}) {
    const chat = make({ properties, attachEnabled });
    chat.store.channels.start(); // so that it takes what the host gives
    /** Gives the chat another transport. */
    chat.connect = (...names) => {
        chat.transport = new TestTransport(...names);
        chat.store.attach(chat.transport);
    };
    if (isConfigured) chat.connect(...capabilities);
    chat.ctx = makeContext({ logger: chat.logger, isCompact, allowsLink });
    chat.view = new ChatTranscriptView(chat.store, chat.ctx);
    chat.root = document.body.appendChild(chat.ctx.enabled.node);
    chat.root.append(chat.view.node);
    chat.view.placed();
    chat.scroller = chat.view.scroller;
    chat.all = (name, node = chat.root) => node.querySelectorAll(name);
    [chat.list] = chat.all(".cv-list");
    [chat.latest] = chat.all(".cv-latest");
    /** The rows that are shown. */
    chat.rows = () => chat.list.children.filter(({ hidden }) => !hidden);
    chat.texts = () => chat.rows().map(textOf);
    chat.load = (...list) => chat.store.channels.receive("content", { version: 1, items: list });
    if (participants) chat.store.state.set({ participants });
    for (const item of items) chat.store.state.append(item);
    await settled();
    return chat;
}

// MARK: - What a node has beside that of view-page.mjs

// As in a browser: the nodes in a disabled <fieldset> are disabled as well.
const isDisabled = (node) => {
    for (let one = node; one; one = one.parentNode) if (one.disabled === true && (one === node || one.localName === "fieldset")) return true;
    return false;
};
const matches = (node, part) => {
    if (part === ":disabled") return isDisabled(node);
    const [, tag, name, attribute] = /^([\w-]*)(?:\.([\w-]+))?(?:\[([\w-]+)\])?$/.exec(part);
    return (!tag || node.localName === tag) && (!name || node.classList.contains(name)) && (!attribute || node.getAttribute(attribute) !== null);
};
const matchesAny = (node, selector) => selector.split(",").some((part) => matches(node, part.trim()));
const below = (node) => node.children.flatMap((child) => [child, ...below(child)]);

let extension;

function extended(node) {
    if (!extension) {
        const prototype = Object.getPrototypeOf(node);
        extension = Object.create(prototype, properties(prototype));
        Object.defineProperty(Object.getPrototypeOf(prototype), "parentElement", { configurable: true, get() { return this.parentNode; } });
    }
    return Object.setPrototypeOf(node, extension);
}

function properties(prototype) {
    const attribute = (name, read = (text) => text ?? "") => ({
        get() { return read(this.getAttribute(name)); }, set(value) { this.setAttribute(name, value); },
    });
    const flag = (name) => ({
        get() { return this.attributes.has(name); }, set(value) { if (value) this.setAttribute(name, ""); else this.removeAttribute(name); },
    });
    const kept = (name, initial) => ({ get() { return this[`own ${name}`] ?? initial; }, set(value) { this[`own ${name}`] = value; } });
    const sibling = (step) => ({ get() {
        const nodes = this.parentNode?.children ?? [];
        return nodes[nodes.indexOf(this) + step] ?? null;
    } });
    const method = (value) => ({ configurable: true, writable: true, value });
    // Lets a test set what a browser alone would know.
    const settable = (name, from = name) => {
        const { get, value } = Object.getOwnPropertyDescriptor(prototype, from);
        return { get: get ?? (() => value), set(own) { Object.defineProperty(this, name, { configurable: true, writable: true, value: own }); } };
    };
    return {
        ...Object.fromEntries(["clientHeight", "offsetHeight", "offsetTop", "offsetWidth", "getBoundingClientRect"].map((name) => [name, settable(name)])),
        ...Object.fromEntries(["title", "src", "alt", "placeholder"].map((name) => [name, attribute(name)])),
        tabIndex: attribute("tabindex", (text) => (text === null ? undefined : Number(text))),
        hidden: flag("hidden"),
        value: kept("value", ""), scrollTop: kept("scrollTop", 0), scrollLeft: kept("scrollLeft", 0),
        clientWidth: settable("clientWidth", "offsetWidth"), scrollWidth: settable("scrollWidth", "offsetWidth"),
        nextElementSibling: sibling(1), previousElementSibling: sibling(-1),
        style: { get() { return (this.ownStyle ??= new Style()); } },
        classList: { get() {
            const list = Object.getOwnPropertyDescriptor(prototype, "classList").get.call(this);
            const each = (name) => (...names) => { for (const one of names) list[name](one); };
            return { ...list, add: each("add"), remove: each("remove") };
        } },
        querySelectorAll: method(function (selector) { return below(this).filter((one) => matchesAny(one, selector)); }),
        querySelector: method(function (selector) { return this.querySelectorAll(selector)[0] ?? null; }),
        matches: method(function (selector) { return matchesAny(this, selector); }),
        closest: method(function (selector) {
            for (let one = this; one; one = one.parentNode) if (matchesAny(one, selector)) return one;
            return null;
        }),
        removeAttribute: method(function (name) { this.attributes.delete(name); }),
        insertBefore: method(function (child, next) {
            if (child === next) return child;
            if (next && next.parentNode !== this) throw new Error("insertBefore: the next one is somewhere else");
            child.remove();
            child.parentNode = this;
            this.childNodes.splice(next ? this.childNodes.indexOf(next) : this.childNodes.length, 0, child);
            return child;
        }),
        blur: method(function () { if (document.activeElement === this) document.activeElement = document.body; }),
        click: method(function () { if (!this.disabled) send(this, "click"); }),
        scrollIntoView: method(() => {}),
        setSelectionRange: method(function (...range) { this.selection = range; }),
        /** Sends an event and returns it. */
        fire: method(function (type, fields) { return send(this, type, fields); }),
    };
}

class Style {
    setProperty(name, value) { this[name] = value; }
    getPropertyValue(name) { return this[name] ?? ""; }
    removeProperty(name) { delete this[name]; }
}
