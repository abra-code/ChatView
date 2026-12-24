// Tests for the address that relative addresses of the transports belong to (src/transports/PageAddress.js).

import { test } from "node:test";
import assert from "node:assert/strict";
import { pageAddress } from "../src/transports/PageAddress.js";

test("the page, else a worker's script, else the own computer", (context) => {
    const { document, location } = globalThis;
    context.after(() => Object.assign(globalThis, { document, location }));
    Object.assign(globalThis, { document: undefined, location: undefined });
    assert.equal(pageAddress(), "http://localhost/");
    globalThis.location = { href: "https://worker.example/chat/worker.js" };
    assert.equal(pageAddress(), "https://worker.example/chat/worker.js");
    globalThis.document = { baseURI: "https://page.example/chat/" };
    assert.equal(pageAddress(), "https://page.example/chat/");
});
