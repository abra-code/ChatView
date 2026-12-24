// The connection of acp-remote to its bridge, and how it is made again (src/transports/AcpRemoteConnection.js and
// AcpRemoteLink.js), against a scripted server on 127.0.0.1.

import test, { after, afterEach, beforeEach } from "node:test";
import assert from "node:assert/strict";
import { startServer, until } from "./acp-remote-server.mjs";
import { TestScheduler } from "./chat-scheduler.mjs";
import { makeLogger } from "./dom-stub.mjs";
import { AcpRemoteError, bridgeAddress, isRefusedByBrowser } from "../src/transports/AcpRemoteConnection.js";
import { AcpRemoteLink, PageVisibility } from "../src/transports/AcpRemoteLink.js";

const server = await startServer();
after(() => server.stop());
beforeEach(() => server.clear());

const TOKEN = "token-0123456789";
const needsWebSocket = { skip: typeof WebSocket === "undefined" && "Node has no WebSocket before version 22" };
const settled = () => new Promise(setImmediate);

class TestPage {
    isShown = true;
    listener = null;
    onShown(action) {
        this.listener = action;
        return () => { this.listener = null; };
    }
    show(isShown) {
        this.isShown = isShown;
        if (isShown) this.listener?.();
    }
}

const links = [];
afterEach(() => { for (const link of links.splice(0)) link.stop(); });

function make(options = {}) {
    const chat = { scheduler: new TestScheduler(), logger: makeLogger(), page: new TestPage(), told: [], notified: [], lost: 0,
        isTurnRunning: false };
    chat.link = new AcpRemoteLink({
        url: new URL(`ws://127.0.0.1:${server.port}/acp`), token: TOKEN, handshakeTimeout: 15_000, scheduler: chat.scheduler,
        logger: chat.logger, page: chat.page,
        establish: (connection) => { chat.connection = connection; },
        isTurnRunning: () => chat.isTurnRunning,
        onNotification: (...given) => chat.notified.push(given),
        onRequest: (method, params) => (method === "known" ? { got: params } : undefined),
        onState: (state) => chat.told.push(state),
        onError: (message, recoverable) => chat.told.push([message, recoverable]),
        onLost: () => { chat.lost += 1; },
        ...options,
    });
    links.push(chat.link);
    chat.logs = () => chat.logger.messages.map(({ message }) => message);
    return chat;
}

/** Lets a client in, and returns it. */
async function letIn() {
    const client = await server.client();
    const { id } = await client.expect("initialize");
    client.send({ id, result: {} });
    return client;
}

async function connected(options) {
    const chat = make(options);
    const start = chat.link.start();
    chat.client = await letIn();
    await start;
    assert.deepEqual(chat.told.splice(0), ["connecting", "connected"]);
    return chat;
}

// MARK: - The address

test("the address is ws or wss, and one that cannot be used is refused without being named", () => {
    const refusal = (text) => {
        try {
            bridgeAddress(text);
        } catch (error) {
            return error.message;
        }
        return "";
    };
    for (const text of [undefined, 5, "", " "]) assert.match(refusal(text), /requires a 'url' setting/);
    for (const text of ["secret.example/acp", "https://secret.example", "ws://", "javascript:secret", "//secret.example/acp", "/\\secret.example",
        "/\t/secret.example"]) {
        assert.match(refusal(text), /^the url of acp-remote is not valid/, text);
        assert.doesNotMatch(refusal(text), /secret/);
    }
    for (const text of ["wss://secret@a.example/", "wss://a:secret@a.example/"]) assert.match(refusal(text),
        /^the url of acp-remote has a user name or a password/);
    for (const text of ["ws://secret.example/acp", "ws://8.8.8.8/acp", "ws://127.0.0.1.secret.example/acp"]) {
        assert.match(refusal(text), /^acp-remote does not use ws to a public address/, text);
        assert.doesNotMatch(refusal(text), /secret|8\.8/);
    }
    assert.deepEqual(["wss://a.example/acp?x=1#y", " ws://192.168.1.2:8737/acp ", "WS://localhost/acp",
        "/acp"].map((text) => bridgeAddress(text).href),
        ["wss://a.example/acp?x=1", "ws://192.168.1.2:8737/acp", "ws://localhost/acp", "ws://localhost/acp"]);
    globalThis.document = { baseURI: "https://page.example/chat/" };
    try {
        assert.equal(bridgeAddress("/acp").href, "wss://page.example/acp");
        const refused = ["ws://192.168.1.2/", "ws://mac.local/", "ws://127.0.0.1/", "ws://localhost/", "ws://[::1]/", "wss://a.example/"]
            .filter((text) => isRefusedByBrowser(new URL(text)));
        assert.deepEqual(refused, ["ws://192.168.1.2/", "ws://mac.local/"]);
        globalThis.document = { baseURI: "http://page.example/" };
        assert.equal(isRefusedByBrowser(new URL("ws://192.168.1.2/")), false);
        assert.match(refusal("/acp"), /public address/, "the page itself came over http");
    } finally {
        delete globalThis.document;
    }
});

test("a page over https does not try what no browser lets it", () => {
    globalThis.document = { baseURI: "https://page.example/" };
    try {
        const chat = make({ url: new URL("ws://192.168.1.2/acp") });
        chat.link.start();
        assert.deepEqual(chat.told, [["A page that came over https can use the agent bridge over wss only", false], "offline"]);
        assert.deepEqual(chat.scheduler.waiting, []);
    } finally {
        delete globalThis.document;
    }
});

test("the page is shown unless it says it is hidden", () => {
    const page = new PageVisibility();
    assert.equal(page.isShown, true);
    page.onShown(() => {})();
    const listeners = new Set();
    globalThis.document = {
        visibilityState: "hidden",
        addEventListener: (_, listener) => listeners.add(listener),
        removeEventListener: (_, listener) => listeners.delete(listener),
    };
    try {
        let count = 0;
        const stop = page.onShown(() => { count += 1; });
        const change = (state) => { document.visibilityState = state; for (const listener of listeners) listener(); };
        assert.equal(page.isShown, false);
        change("hidden");
        change("visible");
        assert.equal(count, 1);
        stop();
        assert.equal(listeners.size, 0);
    } finally {
        delete globalThis.document;
    }
});

// MARK: - Messages

test("the token goes in the first message and not in the address or a header", needsWebSocket, async () => {
    const chat = make();
    const start = chat.link.start();
    const client = await server.client();
    const { params, id } = await client.expect("initialize");
    assert.deepEqual([params.bridgeToken, params.protocolVersion, client.path], [TOKEN, 1, "/acp"]);
    assert.doesNotMatch(JSON.stringify(client.headers), /token-/);
    client.send({ id, result: { agentInfo: {} } });
    await start;
});

test("each request gets its own answer, in whatever order they come", needsWebSocket, async () => {
    const { connection, client, logger } = await connected();
    const answers = Promise.allSettled([connection.request("a", { x: 1 }), connection.request("b", {}), connection.request("c", {})]);
    const [a, b, c] = [await client.expect("a"), await client.expect("b"), await client.expect("c")];
    assert.deepEqual(a.params, { x: 1 });
    client.send({ id: c.id, result: { of: "c" } }, { id: b.id, error: { code: -32002, message: `no ${TOKEN}` } }, { id: a.id }, { id: 99,
        result: {} });
    const [first, second, third] = await answers;
    assert.deepEqual([first.value, third.value], [{}, { of: "c" }]);
    assert.ok(second.reason instanceof AcpRemoteError);
    assert.deepEqual([second.reason.message, second.reason.code], ["no ...", -32002]);
    assert.ok(logger.warned("an answer to no request"));
});

test("the text of an error is not longer than people read, and is without the token", needsWebSocket, async () => {
    const { client, connection } = await connected();
    const answer = assert.rejects(connection.request("one", {}), { message: `... ${"x".repeat(8192 - TOKEN.length - 1)}` });
    client.send({ id: (await client.expect("one")).id, error: { code: 5, message: `${TOKEN} ${"x".repeat(9_000)}` } });
    await answer;
});

test("a request that fails here is answered with an error, and the log has nothing of it", needsWebSocket, async () => {
    const chat = await connected({ onRequest: () => { throw new TypeError("secret text"); } });
    chat.client.send({ id: 7, method: "known", params: {} });
    assert.deepEqual(await chat.client.next(), { jsonrpc: "2.0", id: 7, error: { code: -32603, message: "internal error" } });
    assert.ok(chat.logs().includes("acp-remote: a request of the bridge failed here (TypeError)"));
    assert.ok(!chat.logs().some((text) => text.includes("secret")));
});

test("the bridge asks and tells too, and what cannot be read is dropped", needsWebSocket, async () => {
    const { client, notified, logger } = await connected();
    client.sendText("{", "[1]");
    client.send({ method: "told", params: { a: 1 } }, { id: "x", method: "known", params: { b: 2 } }, { id: 0, method: "other" });
    client.sendBinary([1, 2]);
    assert.deepEqual(await client.next(), { jsonrpc: "2.0", id: "x", result: { got: { b: 2 } } });
    assert.deepEqual(await client.next(), { jsonrpc: "2.0", id: 0, error: { code: -32601, message: "method not found" } });
    assert.deepEqual(notified, [["told", { a: 1 }]]);
    assert.equal(logger.warningCount(), 2);
});

test("a message over 16 MB is not sent, and one that comes ends the connection", needsWebSocket, async () => {
    const chat = await connected();
    const LIMIT = 16 * 1024 * 1024;
    for (const text of ["x".repeat(LIMIT), "\u20AC".repeat(LIMIT / 3)]) {
        await assert.rejects(chat.connection.request("a", { text }), ({ message, code }) => /longer than 16 MB/.test(message) && code !== undefined);
    }
    assert.deepEqual([chat.connection.isClosed, chat.client.unread], [false, []]);
    const around = JSON.stringify({ method: "told", params: { text: "" } }).length;
    chat.client.sendText(JSON.stringify({ method: "told", params: { text: "x".repeat(LIMIT - around) } }));
    await until(() => chat.notified.length === 1, "a message of just 16 MB");
    chat.client.sendText(JSON.stringify({ method: "told", params: { text: "x".repeat(LIMIT - around + 1) } }));
    await chat.client.closed;
    await until(() => chat.lost === 1);
    assert.deepEqual([chat.notified.length, chat.logs()], [1, ["acp-remote: The agent bridge has sent a message longer than 16 MB"]]);
});

test("what waits for an answer fails when the connection ends, and so does what is asked after", needsWebSocket, async () => {
    const { connection, client } = await connected();
    const request = connection.request("a", {});
    await client.expect("a");
    client.drop();
    for (const failing of [request, connection.request("b", {})]) {
        await assert.rejects(failing, ({ message, code }) => message === "The connection to the agent bridge was closed" && code === undefined);
    }
    connection.notify("c", {});
});

// MARK: - Whether somebody is there

test("a connection where nothing comes back is closed, and any message is a sign of life", needsWebSocket, async () => {
    const chat = await connected();
    chat.scheduler.advance(30_000);
    const { id } = await chat.client.expect("bridge/ping");
    chat.client.send({ id, error: { code: -32601, message: "unknown method" } });
    await until(() => !chat.scheduler.waiting.includes("acp-silence"));
    chat.scheduler.advance(30_000);
    await chat.client.expect("bridge/ping");
    chat.client.send({ method: "told" });
    await until(() => !chat.scheduler.waiting.includes("acp-silence"));
    chat.scheduler.advance(30_000);
    await chat.client.expect("bridge/ping");
    chat.scheduler.advance(29_999);
    assert.equal(chat.lost, 0);
    chat.scheduler.advance(1);
    assert.deepEqual([chat.lost, chat.told, chat.logs()], [1, ["reconnecting"], ["acp-remote: The agent bridge does not answer any more"]]);
    await chat.client.closed;
});

// MARK: - Connecting again

test("a lost connection is made again, with a wait that grows", needsWebSocket, async () => {
    const chat = await connected();
    server.isRefusing = true;
    chat.client.drop();
    await until(() => chat.lost === 1);
    assert.deepEqual(chat.told.splice(0), ["reconnecting"]);
    for (const wait of [500, 1000, 2000, 4000, 8000, 16_000, 30_000, 30_000]) {
        const { count } = server;
        chat.scheduler.advance(wait * 0.79);
        assert.equal(server.count, count);
        chat.scheduler.advance(wait * 0.42);
        await until(() => server.count === count + 1 && chat.scheduler.waiting.includes("acp-reconnect"), `the try after ${wait} ms`);
    }
    assert.deepEqual(chat.told, [], "the chat shows already that there is none");
    assert.equal(chat.logger.warningCount(), 1, "and the log says it once");
    server.isRefusing = false;
    chat.scheduler.advance(36_000);
    const client = await letIn();
    await until(() => chat.told.includes("connected"));
    client.drop();
    await until(() => chat.lost === 2);
    chat.scheduler.advance(23_000);
    const { count } = server;
    await settled();
    assert.equal(server.count, count, "one that is lost at once is another failed try");
    chat.scheduler.advance(13_000);
    const steady = await letIn();
    await until(() => chat.told.filter((state) => state === "connected").length === 2);
    chat.scheduler.advance(30_000);
    steady.drop();
    await until(() => chat.lost === 3);
    chat.scheduler.advance(600);
    await letIn();
});

test("a bridge that is not there at first is said once, and tried again", needsWebSocket, async () => {
    const chat = make();
    server.isRefusing = true;
    await chat.link.start();
    const message = "The agent bridge cannot be reached, or the content policy of the page does not allow it (connect-src)";
    assert.deepEqual(chat.told.splice(0), ["connecting", [message, true], "reconnecting"]);
    chat.scheduler.advance(600);
    await until(() => server.count === 2 && chat.scheduler.waiting.includes("acp-reconnect"));
    assert.deepEqual(chat.told, []);
    server.isRefusing = false;
    chat.scheduler.advance(1_200);
    await letIn();
    await until(() => chat.told.includes("connected"));
    assert.doesNotMatch(chat.logs().join(), /127|token-/);
});

test("in the background it tries again only while a turn runs, and at once when the page is shown", needsWebSocket, async () => {
    const chat = await connected();
    chat.page.show(false);
    chat.client.drop();
    await until(() => chat.lost === 1);
    chat.scheduler.advance(600_000);
    await settled();
    assert.deepEqual([server.count, chat.scheduler.waiting], [1, []]);
    chat.page.show(true);
    const second = await letIn();
    await until(() => chat.told.includes("connected"));
    chat.page.show(true);
    await second.expect("bridge/ping");
    chat.page.show(false);
    chat.isTurnRunning = true;
    second.drop();
    await until(() => chat.lost === 2);
    chat.scheduler.advance(600); // the first wait again
    await letIn();
    await until(() => chat.told.filter((state) => state === "connected").length === 2);
});

test("a page that is shown while a connection is being made makes no second one", needsWebSocket, async () => {
    const chat = make();
    chat.link.start();
    const client = await server.client();
    chat.page.show(true);
    await settled();
    assert.equal(server.count, 1);
    client.drop();
});

test("a refused token ends it, at first and later", needsWebSocket, async () => {
    const refuse = async () => {
        const client = await server.client();
        await client.expect("initialize");
        client.send({ id: null, error: { code: -32000, message: "authentication failed" } });
        await client.closed;
    };
    const chat = make();
    await Promise.all([chat.link.start(), refuse()]);
    const refused = [["The agent bridge has refused the token", false], "offline"];
    assert.deepEqual(chat.told, ["connecting", ...refused]);
    const later = await connected();
    later.client.drop();
    await until(() => later.lost === 1);
    later.scheduler.advance(600);
    await refuse();
    await until(() => later.told.includes("offline"));
    assert.deepEqual(later.told, ["reconnecting", ...refused]);
    for (const { page, scheduler } of [chat, later]) {
        assert.deepEqual([page.listener, scheduler.waiting], [null, []]);
    }
});

test("a session that is not there ends it, and another failure does not", needsWebSocket, async () => {
    for (const code of [-32001, -32002, -32000]) {
        const chat = make({ establish: () => { throw new AcpRemoteError("no such session", code); } });
        await Promise.all([chat.link.start(), letIn()]);
        assert.deepEqual(chat.told, ["connecting", ["no such session", false], "offline"]);
    }
    const chat = make({ establish: () => { throw new AcpRemoteError("the agent did not start", -32003); } });
    await Promise.all([chat.link.start(), letIn()]);
    assert.deepEqual(chat.told, ["connecting", ["the agent did not start", true], "reconnecting"]);
});

test("a bridge that does not answer the first message is given up after a time, and the next is tried", needsWebSocket, async () => {
    const chat = make();
    const start = chat.link.start();
    const client = await server.client();
    await client.expect("initialize");
    let isDecided = false;
    chat.link.whenDecided().then(() => { isDecided = true; });
    chat.scheduler.advance(14_999);
    await settled();
    assert.equal(isDecided, false);
    chat.scheduler.advance(1);
    await start;
    await settled();
    assert.deepEqual([chat.told[1], isDecided], [["The agent bridge did not respond within 15 seconds", true], true]);
    chat.scheduler.advance(600);
    await letIn();
    await until(() => chat.told.includes("connected"));
    chat.scheduler.advance(20_000);
    assert.equal(chat.lost, 0, "the time counts for the handshake only");
    const patient = make({ handshakeTimeout: 0 });
    patient.link.start();
    await server.client();
    assert.deepEqual(patient.scheduler.waiting, []);
});

test("stop closes the connection, in use or being made, and nothing is told or tried after", needsWebSocket, async () => {
    const chat = await connected();
    chat.link.stop();
    await chat.client.closed;
    const early = make();
    const start = early.link.start();
    const client = await server.client();
    early.link.stop();
    await Promise.all([start, client.closed]);
    const waiting = await connected();
    waiting.client.drop();
    await until(() => waiting.lost === 1);
    waiting.link.stop();
    for (const { told, scheduler, page } of [chat, early, waiting]) {
        assert.deepEqual([told.filter((one) => !["connecting", "reconnecting"].includes(one)), scheduler.waiting, page.listener], [[], [], null]);
    }
});
