// The page for the tests of views: that of dom-stub.mjs, with the keyboard, events that go down and up, places in the window,
// and dialogs. There is no layout: a test gives a node its place with `at(node, left, top, width, height)`.

import { installDom } from "./dom-stub.mjs";

const PLACES = new WeakMap();

/** Puts a node at a place of the window. */
export function at(node, left, top, width, height) {
    PLACES.set(node, { left, top, right: left + width, bottom: top + height, width, height });
    return node;
}

/** All nodes below `root` with this class or tag, in the order of the page. */
export function all(root, name) {
    return root.children.flatMap((node) => [...(node.localName === name || node.classList.contains(name) ? [node] : []), ...all(node, name)]);
}

/** The name a reader sees. */
export const words = (nodes) => nodes.map((node) => node.textContent);

/**
 * Sends an event to a node, or to the page for one without a node: first the listeners of the page that ask for it on the way
 * down, then those of the node and what is around it, then those of the page. Returns the event.
 */
export function send(node, type, fields = {}) {
    const event = {
        type, target: node, defaultPrevented: false, isStopped: false, isEnded: false, clientX: 0, clientY: 0, buttons: 0, detail: 0,
        preventDefault() { this.defaultPrevented = true; },
        stopPropagation() { this.isStopped = true; },
        stopImmediatePropagation() { this.isStopped = this.isEnded = true; },
        ...fields,
    };
    const call = (listeners) => { for (const listener of [...(listeners ?? [])]) if (!event.isEnded) listener(event); };
    call(document.captured.get(type));
    for (let one = node; one && !event.isStopped; one = one.parentNode) call(one.listeners.get(type));
    if (!event.isStopped) call(document.bubbled.get(type));
    return event;
}

/** A key goes to what has the keyboard. */
export const key = (name, fields) => send(document.activeElement, "keydown", { key: name, ...fields });

/** A click as the browser makes it: its press first, with the mouse or the finger. */
export function click(node, { pointerType = "mouse" } = {}) {
    const more = { pointerType, detail: 1 };
    send(node, "pointerdown", { ...more, pointerId: 1, buttons: 1 });
    if (pointerType === "mouse") send(node, "mousedown", more);
    send(node, "pointerup", more);
    if (pointerType === "touch" && send(node, "touchend", more).defaultPrevented) return;
    send(node, "click", more);
}

/** Moves the mouse to the middle of a node, or to a point. */
export function moveTo(node, point) {
    const { left, right, top, bottom } = node.getBoundingClientRect();
    send(node, "pointermove", { pointerType: "mouse", clientX: point?.x ?? (left + right) / 2, clientY: point?.y ?? (top + bottom) / 2 });
}

/** Puts a new page in the place of the last one, with a window of this size. */
export function installPage({ width = 1000, height = 800 } = {}) {
    const { document } = installDom();
    const listenersOf = () => {
        const listeners = new Map();
        return {
            listeners,
            add(type, listener) { listeners.set(type, (listeners.get(type) ?? new Set()).add(listener)); },
            remove(type, listener) { listeners.get(type)?.delete(listener); },
        };
    };
    const [down, up, window] = [listenersOf(), listenersOf(), listenersOf()];
    const body = extended(document.createElement("body"));
    Object.assign(document, {
        body, activeElement: body, captured: down.listeners, bubbled: up.listeners, documentElement: { clientWidth: width, clientHeight: height },
        addEventListener: (type, listener, isDown) => (isDown ? down : up).add(type, listener),
        removeEventListener: (type, listener, isDown) => (isDown ? down : up).remove(type, listener),
        createElementNS: (_, tag) => document.createElement(tag),
    });
    globalThis.addEventListener = window.add;
    globalThis.removeEventListener = window.remove;
    globalThis.getComputedStyle = () => ({ direction: document.direction ?? "ltr" });
    /** How many listeners there are beside those of nodes. */
    const count = () => [down, up, window].flatMap(({ listeners }) => [...listeners.values()]).reduce((sum, { size }) => sum + size, 0);
    const tellWindow = (type) => { for (const listener of [...(window.listeners.get(type) ?? [])]) listener({ type }); };
    return { document, body, count, tellWindow };
}

/** As in a browser: the buttons and fields in a disabled <fieldset> are disabled as well, and nothing else is. */
export function isDisabled(node) {
    if (!["button", "textarea", "input", "fieldset"].includes(node.localName)) return false;
    for (let one = node; one; one = one.parentNode) if (one.disabled === true && (one === node || one.localName === "fieldset")) return true;
    return false;
}

/**
 * A chat in a shadow root: the page sees only the element around the root, and the root sees what has the keyboard. Returns
 * the root. For the time of the page, `document.activeElement = node` puts the keyboard on a node of the chat.
 */
export function inShadowRoot(chat, page) {
    const shadowHost = page.body.appendChild(document.createElement("div"));
    const inRoot = (node) => (node === page.body ? null : node);
    const root = { activeElement: inRoot(document.activeElement) };
    Object.defineProperty(document, "activeElement", {
        configurable: true, get: () => (root.activeElement ? shadowHost : page.body), set(node) { root.activeElement = inRoot(node); },
    });
    chat.getRootNode = () => root;
    return root;
}

// What a node of a page has beside that of dom-stub.mjs, for all nodes.
function extended(node) {
    const prototype = Object.getPrototypeOf(node);
    if (Object.hasOwn(prototype, "contains")) return node;
    const attribute = (name) => ({
        configurable: true, get() { return this.getAttribute(name) ?? ""; }, set(value) { this.setAttribute(name, value); },
    });
    const flag = (name) => ({
        configurable: true,
        get() { return this.attributes.has(name); },
        set(value) { if (value) this.setAttribute(name, ""); else this.attributes.delete(name); },
    });
    const size = (name) => ({ get() { return this.getBoundingClientRect()[name]; } });
    const isShown = (one) => document.body.contains(one);
    Object.defineProperties(prototype, {
        ...Object.fromEntries(["id", "href", "target", "rel", "type", "dir"].map((name) => [name, attribute(name)])),
        disabled: flag("disabled"),
        offsetWidth: size("width"), offsetHeight: size("height"), offsetTop: size("top"), clientHeight: size("height"),
        scrollHeight: { get() { return this.ownScrollHeight ?? this.clientHeight; }, set(value) { this.ownScrollHeight = value; } },
        isConnected: { get() { return isShown(this); } },
        style: { get() { return (this.ownStyle ??= {}); } },
        contains: { value(other) {
            for (let one = other; one; one = one.parentNode) if (one === this) return true;
            return false;
        } },
        getBoundingClientRect: { value() { return PLACES.get(this) ?? { left: 0, top: 0, right: 0, bottom: 0, width: 0, height: 0 }; } },
        focus: { value() { if (isShown(this) && !isDisabled(this)) document.activeElement = this; } },
        // As in a browser, the keyboard goes to the page with what is taken away.
        remove: { value() {
            if (isShown(this) && this.contains(document.activeElement)) document.activeElement = document.body;
            this.parentNode?.removeChild(this);
        } },
        showModal: { value() { this.isModal = true; } },
        close: { value() { this.isModal = false; send(this, "close"); } },
        classList: { get() {
            const names = () => this.className.split(" ").filter(Boolean);
            const set = (name, isThere) => { this.className = [...names().filter((one) => one !== name), ...(isThere ? [name] : [])].join(" "); };
            return { contains: (name) => names().includes(name), add: (name) => set(name, true), remove: (name) => set(name, false), toggle: set };
        } },
    });
    return node;
}
