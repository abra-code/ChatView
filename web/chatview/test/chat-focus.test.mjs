// Tests for what has the keyboard as a chat sees it, also in a shadow root (src/view/ChatFocus.js).

import { test, afterEach } from "node:test";
import assert from "node:assert/strict";
import { focusedIn } from "../src/view/ChatFocus.js";

const ownDocument = Object.getOwnPropertyDescriptor(globalThis, "document");
afterEach(() => {
    if (ownDocument) Object.defineProperty(globalThis, "document", ownDocument);
    else delete globalThis.document;
});

// A page with a body and an element that holds a shadow root, as a browser has them: the document knows only the element around
// a root, and the root knows what has the keyboard in it, or null.
function page() {
    const body = { name: "body" };
    const document = { activeElement: body };
    document.getRootNode = () => document;
    Object.defineProperty(globalThis, "document", { configurable: true, value: document });
    const host = { name: "host", getRootNode: () => document };
    const shadow = { activeElement: null };
    const inShadow = (name) => ({ name, getRootNode: () => shadow });
    const inPage = (name) => ({ name, getRootNode: () => document });
    return { body, document, host, shadow, inShadow, inPage };
}

test("in a shadow root it is the element in there, not the one around the root", () => {
    const { document, host, shadow, inShadow } = page();
    const [field, button] = [inShadow("field"), inShadow("button")];
    shadow.activeElement = button;
    document.activeElement = host;
    assert.equal(focusedIn(field), button);
});

test("in a shadow root with the keyboard elsewhere in the page it is that element, which is not in the chat", () => {
    const { document, inShadow, inPage, body } = page();
    const field = inShadow("field");
    const outside = inPage("search");
    document.activeElement = outside;
    assert.equal(focusedIn(field), outside);
    document.activeElement = body;
    assert.equal(focusedIn(field), body, "nothing has it");
});

test("outside of a shadow root, and in a node that is not in the page, it is what the document says", () => {
    const { document, inPage } = page();
    const [field, button] = [inPage("field"), inPage("button")];
    document.activeElement = button;
    assert.equal(focusedIn(field), button);
    const loose = { name: "loose" };
    loose.getRootNode = () => loose;
    assert.equal(focusedIn(loose), button);
    assert.equal(focusedIn({ name: "old" }), button, "a node without getRootNode");
});
