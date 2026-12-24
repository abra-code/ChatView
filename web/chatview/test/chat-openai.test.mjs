// The openai-sse transport (src/transports/OpenAIChatTransport.js) against a small server on 127.0.0.1, and its parts.

import test, { after } from "node:test";
import assert from "node:assert/strict";
import { createServer } from "node:http";
import { once } from "node:events";
import { TestScheduler } from "./chat-scheduler.mjs";
import { makeLogger } from "./dom-stub.mjs";
import { ChatLineSplitter } from "../src/transports/ChatFetch.js";
import { decodeEvent } from "../src/ChatModel.js";
import { transportRegistry } from "../src/ChatTransportRegistry.js";
import { OpenAIChatTransport } from "../src/transports/OpenAIChatTransport.js";
import { errorInAnswer, eventData, firstModel, readableArguments, readChunk, refusalText, requestBody } from "../src/transports/OpenAIWire.js";
import { isPrivateAddress } from "../src/transports/PrivateAddress.js";

// MARK: - The server. `answer(request, response, body)` is what a test wants of it

const server = createServer(async (request, response) => {
    let text = "";
    for await (const piece of request) text += piece;
    const seen = { method: request.method, url: request.url, headers: request.headers, body: text === "" ? undefined : JSON.parse(text) };
    server.seen.push(seen);
    server.answer(seen, response);
});
server.seen = [];
server.listen(0, "127.0.0.1");
await once(server, "listening");
after(() => {
    server.closeAllConnections();
    server.close();
});
const BASE = `http://127.0.0.1:${server.address().port}/v1`;
const KEY = "sk-secret-0123456789";

const data = (value) => `data: ${typeof value === "string" ? value : JSON.stringify(value)}\n\n`;
const delta = (part, finish_reason = null) => data({ choices: [{ index: 0, delta: part, finish_reason }] });
const DONE = data("[DONE]");
const stream = (...pieces) => (_, response) => {
    response.writeHead(200, { "Content-Type": "text/event-stream" });
    for (const piece of pieces) response.write(piece);
    response.end();
};
const refuse = (status, body, headers = {}) => (_, response) => {
    response.writeHead(status, headers);
    response.end(body);
};

/** When the connection is closed. Fails when it stays open. */
const closing = (response) => once(response, "close", { signal: AbortSignal.timeout(5_000) });

/** A transport that has started, with what it tells. The model is given, so that it asks for no list. */
async function started(answer, settings = {}) {
    server.seen.length = 0;
    server.answer = answer;
    const logger = makeLogger();
    const scheduler = new TestScheduler();
    const transport = new OpenAIChatTransport({ settings: { baseURL: BASE, model: "m", ...settings } }, logger, scheduler);
    const events = [];
    const waiting = [];
    const chat = {
        transport, events, scheduler, logger,
        prompt: (text) => transport.send({ command: "prompt", text }),
        cancel: () => transport.send({ command: "cancel" }),
        names: () => events.map(({ event }) => event),
        texts: (name) => events.filter(({ event }) => event === name).map(({ text }) => text),
        errors: () => events.filter(({ event }) => event === "error").map(({ message }) => message),
        ends: () => events.filter(({ event }) => event === "messageEnd").map(({ itemID, stopReason }) => [itemID, stopReason]),
        /** When an event of this name has come. */
        async until(name) {
            if (!chat.names().includes(name)) await new Promise((resolve) => waiting.push([name, resolve]));
        },
        sent: () => server.seen.filter(({ method }) => method === "POST").at(-1).body.messages.map(({ role, content }) => `${role}: ${content}`),
    };
    await transport.start((event) => {
        assert.ok(decodeEvent(event), JSON.stringify(event));
        events.push(event);
        chat.onEvent?.(event);
        for (const [name, resolve] of waiting) if (name === event.event) resolve();
    });
    return chat;
}

// MARK: - The settings

test("an address is needed, and one that cannot be used is refused without being named", () => {
    const refusal = (settings) => {
        try {
            new OpenAIChatTransport({ settings }, makeLogger());
        } catch (error) {
            return error.message;
        }
        return "";
    };
    for (const settings of [undefined, {}, { baseURL: "" }, { baseURL: 5 }]) assert.match(refusal(settings), /is required for protocol "openai-sse"/);
    for (const baseURL of ["secret.example/v1", "localhost:8080/v1", "http://", "ftp://secret/v1", "javascript:secret", "http://a b/",
        "//secret.example/v1", "/\\secret.example/v1", "/\t/secret.example/v1", "http://secret.example/\nv1"]) {
        assert.equal(refusal({ baseURL }), "transport.baseURL is not a valid URL; it has to look like http://127.0.0.1:8080/v1", baseURL);
    }
    for (const baseURL of ["http://secret@a.example/v1", "http://a:secret@a.example/v1", "http://:secret@a.example"]) {
        assert.match(refusal({ baseURL }), /^transport.baseURL has a user name or a password in it/);
        assert.doesNotMatch(refusal({ baseURL }), /secret|a\.example/);
    }
    for (const apiKey of ["secret secret", "secret\nx", "secret\u00E9"]) {
        assert.match(refusal({ baseURL: BASE, apiKey }), /^transport.apiKey has a character/);
        assert.doesNotMatch(refusal({ baseURL: BASE, apiKey }), /secret/);
    }
    assert.equal(refusal({ baseURL: "/v1" }), "", "a path on the server of the page");
});

test("a key over http to a public address is warned about, without the address and the key", () => {
    const warnings = (settings) => {
        const logger = makeLogger();
        new OpenAIChatTransport({ settings }, logger);
        return logger.messages.map(({ message }) => message);
    };
    const [warning, ...more] = warnings({ baseURL: "http://api.example.com/v1", apiKey: KEY });
    assert.match(warning, /the API key goes to a public address over http/);
    assert.doesNotMatch(warning, /secret|example|v1/);
    assert.deepEqual(more, []);
    for (const settings of [{ baseURL: "https://api.example.com/v1", apiKey: KEY }, { baseURL: "http://api.example.com/v1" },
        { baseURL: "http://192.168.1.2/v1", apiKey: KEY }, { baseURL: "http://api.example.com/v1", apiKey: " " }]) {
        assert.deepEqual(warnings(settings), []);
    }
});

test("private addresses, in every spelling the browser takes, and names that only look like one", () => {
    const isPrivate = (host) => isPrivateAddress(new URL(`http://${host}:80/v1`));
    for (const host of ["127.0.0.1", "127.0.0.1.", "localhost", "a.localhost", "LOCALHOST", "Mac.Local", "mac.local.", "10.0.0.5", "192.168.1.2", "172.16.0.1",
        "172.31.255.255", "169.254.1.1", "100.64.0.1", "100.99.0.1", "100.127.0.1", "[::1]", "[0:0:0:0:0:0:0:1]", "[fc00::1]", "[fdff::1]",
        "[FE80::1]", "[febf::1]", "[fd00:1:2:3:4:5:6::]", "127.1", "2130706433", "0x7f.0.0.1", "0177.0.0.1"]) {
        assert.equal(isPrivate(host), true, host);
    }
    for (const host of ["example.com", "8.8.8.8", "172.32.0.1", "172.15.0.1", "100.128.0.1", "100.63.0.1", "127.0.0.1.evil.com", "10.0.0.1.attacker.example",
        "10.example.com", "192.168.evil.com", "localhost.example.com", "notlocalhost", "local", "notlocal", "192.169.0.1", "11.0.0.1", "[::]",
        "[2001:db8::1]", "[fec0::1]", "[fe00::1]", "[fb00::1]", "[fc::1]", "[fe8::1]", "[::ffff:8.8.8.8]"]) {
        assert.equal(isPrivate(host), false, host);
    }
});

// MARK: - The model

test("the first model of the server is the one that is used and shown", async () => {
    const chat = await started((seen, response) => {
        if (seen.method === "GET") response.end(JSON.stringify({ data: [{ id: "first" }, { id: "second" }] }));
        else stream(delta({ content: "Hi" }), DONE)(seen, response);
    }, { model: "", baseURL: `${BASE}//?version=2`, apiKey: ` ${KEY}\n` });
    assert.deepEqual(chat.events, [{ event: "sessionReady", sessionID: "openai-sse", configOptions: [
        { id: "model", name: "Model", category: "model", currentValue: "first", options: [{ value: "first", name: "first" }] }] }]);
    await chat.prompt("Hello");
    assert.deepEqual(server.seen.map(({ method, url }) => `${method} ${url}`), ["GET /v1/models?version=2", "POST /v1/chat/completions?version=2"]);
    assert.deepEqual(server.seen.map(({ headers }) => [headers.authorization, headers.accept]), [
        [`Bearer ${KEY}`, "application/json"], [`Bearer ${KEY}`, "text/event-stream"]]);
    assert.equal(server.seen[1].body.model, "first");
});

test("without a list of models the server gets 'auto', and the log says why", async () => {
    for (const [answer, reason] of [[refuse(404, "no"), "HTTP 404"], [refuse(200, "{}"), "it lists none"], [refuse(200, "<html>"), "it lists none"],
        [refuse(302, "", { Location: "http://secret.example/" }), "the server redirects to another address, which is not followed"]]) {
        const chat = await started(answer, { model: "auto" });
        assert.equal(chat.events[0].configOptions[0].currentValue, "auto");
        assert.deepEqual(chat.logger.messages.map(({ message }) => message), [
            `openai-sse: could not get a model from the server (${reason}); sending 'auto' (local servers ignore the model field)`]);
    }
});

test("a prompt that comes before the model is known waits for it", async () => {
    let list;
    const chat = await started(stream(DONE));
    const transport = new OpenAIChatTransport({ settings: { baseURL: BASE } }, chat.logger, chat.scheduler);
    const listAsked = new Promise((resolve) => {
        server.answer = (_, response) => { list = response; resolve(); };
    });
    const events = [];
    const start = transport.start(({ event }) => events.push(event));
    const canceled = transport.send({ command: "prompt", text: "No" });
    transport.send({ command: "cancel" });
    const prompt = transport.send({ command: "prompt", text: "Hello" });
    await listAsked;
    assert.deepEqual(server.seen.map(({ method }) => method), ["GET"]);
    server.answer = stream(delta({ content: "Hi" }), DONE);
    list.end(JSON.stringify({ data: [{ id: "late" }] }));
    await Promise.all([start, canceled, prompt]);
    assert.deepEqual(server.seen.map(({ body }) => body?.model), [undefined, "late"], "and nothing is sent for one that was canceled");
    assert.deepEqual([...events].sort(), ["messageDelta", "messageEnd", "messageEnd", "messageStart", "sessionReady"]);
});

// MARK: - A turn

test("an answer comes piece by piece, with its thoughts and the usage", async () => {
    const chat = await started(stream(
        ": a comment\n\nevent: x\nid: 1\n", data("not json"), data([1]), delta({ role: "assistant", content: "" }), delta({ reasoning_content: "Hm" }), delta({ reasoning: "m" }),
        delta({ content: "Hel" }), delta({ content: "lo" }), delta({}, "length"), data({ choices: [], usage: { prompt_tokens: 3, completion_tokens: 4 } }), DONE,
        delta({ content: "after the end" }),
    ), { systemPrompt: "Be brief.", params: { temperature: 0.5, max_tokens: 0, stream: false, messages: [] } });
    await chat.prompt("Hello");
    assert.deepEqual(chat.events.slice(1), [
        { event: "thoughtDelta", itemID: "openai-thought-1", text: "Hm" },
        { event: "thoughtDelta", itemID: "openai-thought-1", text: "m" },
        { event: "messageStart", itemID: "openai-msg-1", role: "agent" },
        { event: "messageDelta", itemID: "openai-msg-1", text: "Hel" },
        { event: "messageDelta", itemID: "openai-msg-1", text: "lo" },
        { event: "usage", usage: { used: 7 } },
        { event: "messageEnd", itemID: "openai-msg-1", stopReason: "length" },
    ]);
    const [{ body, headers }] = server.seen;
    assert.deepEqual(body, { temperature: 0.5, model: "m", messages: [{ role: "system", content: "Be brief." }, { role: "user", content: "Hello" }],
        stream: true, stream_options: { include_usage: true } });
    assert.deepEqual([headers["content-type"], headers.authorization, headers.cookie, headers.referer], ["application/json", undefined, undefined, undefined]);
    await chat.prompt("More");
    assert.deepEqual(chat.sent(), ["system: Be brief.", "user: Hello", "assistant: Hello", "user: More"]);
    assert.deepEqual(chat.scheduler.waiting, []);
});

test("lines and characters cut between pieces are put together", async () => {
    const bytes = Buffer.from(delta({ content: "gr\u00FC\u00DFe \u{1F44B}\u2028." }).replaceAll("\n", "\r\n") + DONE);
    const chat = await started(async (_, response) => {
        response.writeHead(200);
        for (const byte of bytes) {
            response.write(Buffer.from([byte]));
            await new Promise(setImmediate);
        }
        response.end();
    });
    await chat.prompt("Hello");
    assert.deepEqual(chat.texts("messageDelta"), ["gr\u00FC\u00DFe \u{1F44B}\u2028."]);
});

test("a piece is shown when it is there, and Stop ends the request and keeps what has come", async () => {
    let isClosed;
    const chat = await started((_, response) => {
        isClosed = closing(response);
        response.write(delta({ content: "Half" }));
    });
    const turn = chat.prompt("Hello");
    await chat.until("messageDelta");
    chat.cancel();
    assert.deepEqual(chat.ends(), [["openai-msg-1", "cancelled"]], "at once");
    await turn;
    await isClosed;
    chat.cancel();
    assert.deepEqual([chat.ends().length, chat.errors(), chat.scheduler.waiting], [1, [], []]);
    server.answer = stream(delta({ content: "Whole" }), DONE);
    await chat.prompt("Again");
    assert.deepEqual(chat.sent(), ["user: Hello", "assistant: Half", "user: Again"]);
});

test("Stop between two lines that came together ends the answer there", async () => {
    const both = delta({ content: "a" }) + delta({ content: "b" });
    for (const [last, answer] of [["a", both + DONE], ["b", both + DONE], ["b", both.trim()]]) {
        const chat = await started(stream(answer));
        chat.onEvent = ({ text }) => { if (text === last) chat.cancel(); };
        await chat.prompt("Hello");
        assert.equal(chat.texts("messageDelta").at(-1), last);
        assert.deepEqual([chat.ends(), chat.errors()], [[["openai-msg-1", "cancelled"]], []]);
    }
});

test("an answer is over when it says so, and the connection with it", async () => {
    let isClosed;
    const chat = await started((_, response) => {
        isClosed = closing(response);
        response.write(delta({ content: "Hi" }) + DONE);
    });
    await chat.prompt("Hello");
    assert.deepEqual(chat.ends(), [["openai-msg-1", "stop"]]);
    await isClosed;
});

test("a prompt during an answer ends that one first", async () => {
    const chat = await started((_, response) => response.write(delta({ content: "One" })));
    const first = chat.prompt("1");
    await chat.until("messageDelta");
    server.answer = stream(delta({ content: "Two" }), DONE);
    await Promise.all([first, chat.prompt("2")]);
    assert.deepEqual(chat.ends(), [["openai-msg-1", "cancelled"], ["openai-msg-2", "stop"]]);
    assert.deepEqual(chat.sent(), ["user: 1", "assistant: One", "user: 2"]);
});

test("another transcript in the middle of an answer hears nothing more of it", async () => {
    const chat = await started((_, response) => response.write(delta({ content: "Old" })));
    const turn = chat.prompt("1");
    await chat.until("messageDelta");
    const count = chat.events.length;
    chat.transport.primeHistory([{ role: "local", text: "a" }, { role: "agent", text: "b" }, { role: "agent", text: "" }, { role: "system", text: "c" }, { role: "remote", text: "d" }]);
    chat.transport.reserveIDs(["openai-msg-4", "openai-thought-7", "openai-tool-9", "user-12", "openai-msg-x"]);
    chat.transport.reserveIDs(["openai-msg-2"]);
    await turn;
    assert.equal(chat.events.length, count);
    server.answer = stream(delta({ content: "New" }), DONE);
    await chat.prompt("e");
    assert.deepEqual(chat.sent(), ["user: a", "assistant: b", "system: c", "user: d", "user: e"]);
    assert.deepEqual(chat.ends(), [["openai-msg-8", "stop"]]);
});

test("stop ends the request and tells nothing more", async () => {
    let isClosed;
    const chat = await started((_, response) => {
        isClosed = closing(response);
        response.write(delta({ content: "Half" }));
    });
    const turn = chat.prompt("Hello");
    await chat.until("messageDelta");
    const count = chat.events.length;
    chat.transport.stop();
    await Promise.all([turn, isClosed]);
    await chat.prompt("After");
    assert.deepEqual([chat.events.length, server.seen.length, chat.scheduler.waiting], [count, 1, []]);
});

test("stop also ends the question for the models, without a warning", async () => {
    const chat = await started(stream(DONE));
    const transport = new OpenAIChatTransport({ settings: { baseURL: BASE } }, chat.logger, chat.scheduler);
    let isClosed;
    const asked = new Promise((resolve) => {
        server.answer = (_, response) => { isClosed = closing(response); resolve(); };
    });
    const start = transport.start(() => {});
    await asked;
    transport.stop();
    await Promise.all([start, isClosed]);
    assert.deepEqual(chat.logger.messages, []);
});

test("the calls of tools are shown as done, with a notice", async () => {
    const call = (index, part) => delta({ tool_calls: [{ index, ...part }] });
    const chat = await started(stream(
        call(1, { function: { arguments: "{\"b\":" } }), call(0, { id: "c0", function: { name: "search", arguments: "" } }),
        call(1, { id: "", function: { arguments: "[1],\"a\":2}" } }), delta({}, "tool_calls"), DONE));
    await chat.prompt("Hello");
    const calls = chat.events.filter(({ event }) => event === "toolCall").map(({ toolCall }) => toolCall);
    assert.deepEqual(calls, [
        { id: "c0", title: "search", kind: "other", status: "completed", contentText: "" },
        { id: "openai-tool-1", title: "Tool call", kind: "other", status: "completed", contentText: "", rawInput: "{\n  \"a\": 2,\n  \"b\": [\n    1\n  ]\n}" },
    ]);
    assert.match(chat.texts("system")[0], /does not execute them/);
    assert.deepEqual([chat.names().at(-1), chat.ends()], ["messageEnd", [["openai-msg-1", "tool_calls"]]]);
});

// MARK: - What goes wrong

test("what the server refuses is said in its words, without the key, and the question is taken back", async () => {
    const chat = await started(refuse(401, JSON.stringify({ error: { message: `Incorrect API key: ${KEY}.` } })), { apiKey: KEY });
    await chat.prompt("Hello");
    assert.deepEqual(chat.errors(), ["openai-sse HTTP 401: Incorrect API key: ...."]);
    assert.deepEqual(chat.ends(), [["openai-msg-1", "error"]]);
    server.answer = refuse(500, "\u00E9".repeat(5000));
    await chat.prompt("Hello");
    assert.equal(chat.errors()[1], `openai-sse HTTP 500: ${"\u00E9".repeat(4096)}`, "the first 8 KB");
    server.answer = refuse(503, `x${"\u00E9".repeat(5000)}`);
    await chat.prompt("Hello");
    assert.equal(chat.errors()[2], `openai-sse HTTP 503: x${"\u00E9".repeat(4095)}`, "without half a character");
    server.answer = stream(delta({ content: "Hi" }), DONE);
    await chat.prompt("Again");
    assert.deepEqual(chat.sent(), ["user: Again"]);
});

test("a key that the server repeats in another form, or that the limit cuts, is taken out too", async () => {
    const key = "sk-ab/cd+ef=0123456789";
    const refusals = [];
    for (const body of [JSON.stringify({ detail: `bad key ${key}` }), JSON.stringify({ detail: `bad key ${key}` }).replaceAll("/", "\\/"),
        `bad key ${encodeURIComponent(key)}`, `bad key ${encodeURIComponent(key).toLowerCase()}`, `${"x".repeat(8192 - 12)}${key}`,
        `${"x".repeat(8192 - 3)}${key}`, "Too many requests"]) {
        const chat = await started(refuse(401, body), { apiKey: key });
        await chat.prompt("Hello");
        refusals.push(chat.errors()[0].replace(/x{100,}/, "x"));
    }
    assert.deepEqual(refusals, ["openai-sse HTTP 401: {\"detail\":\"bad key ...\"}", "openai-sse HTTP 401: {\"detail\":\"bad key ...\"}",
        "openai-sse HTTP 401: bad key ...", "openai-sse HTTP 401: bad key ...", "openai-sse HTTP 401: x...", "openai-sse HTTP 401: xsk-",
        "openai-sse HTTP 401: Too many requests"]);
});

test("an error in the middle of an answer ends it there, and the text that has come is kept", async () => {
    let isClosed;
    const pieces = [delta({ content: "Half" }), data({ error: null, choices: [{ delta: { content: "." } }] }),
        delta({ tool_calls: [{ index: 0, function: { name: "x" } }] }), data({ error: { message: `no ${KEY}`, code: 500 }, choices: [{ delta: { content: "not shown" } }] }),
        DONE, delta({ content: "nor this" })];
    const chat = await started((_, response) => {
        isClosed = closing(response);
        response.write(pieces.join("")); // and the answer does not end: the transport closes it
    }, { apiKey: KEY });
    await chat.prompt("Hello");
    await isClosed;
    assert.deepEqual(chat.texts("messageDelta"), ["Half", "."]);
    assert.deepEqual(chat.errors(), ["openai-sse: the server ended the answer with an error: no ..."]);
    assert.deepEqual([chat.names().slice(-2), chat.ends()], [["error", "messageEnd"], [["openai-msg-1", "error"]]]);
    server.answer = stream(delta({ reasoning: "Hm" }), data({ error: "too long" }), DONE);
    await chat.prompt("Again");
    assert.equal(chat.errors()[1], "openai-sse: the server ended the answer with an error: too long");
    server.answer = stream(delta({ content: "Hi" }), DONE);
    await chat.prompt("Then");
    assert.deepEqual(chat.sent(), ["user: Hello", "assistant: Half.", "user: Then"], "a question without any answer is taken back");
});

test("a refusal shows nothing of what follows the ? in the address", async () => {
    const query = "?version=2&code=s%2Fcret+word%21&t=short";
    for (const said of [`no /v1/chat/completions${query}`, "code=s%2Fcret+word%21", "s%2Fcret+word%21", "s/cret word!", "s\\/cret word!", "s%2Fcret%20word!",
        "s%2fcret+word%21", "s%2fcret%20word!", "version=2"]) {
        const chat = await started(refuse(404, said), { baseURL: BASE + query });
        await chat.prompt("Hello");
        assert.doesNotMatch(chat.errors()[0], /cr|version|word/, said);
        assert.match(chat.errors()[0], /^openai-sse HTTP 404: .*\.\.\.$/);
    }
    const chat = await started(refuse(404, "longvalue42"), { baseURL: `${BASE}?a=longvalue&b=longvalue42` });
    await chat.prompt("Hello");
    assert.deepEqual(chat.errors(), ["openai-sse HTTP 404: ..."], "and nothing is left of one that begins like another");
    const cut = await started(refuse(404, `${"x".repeat(8192 - 8)}zzzzabcdQQ`), { baseURL: `${BASE}?t=zzzzabcdQQ`, apiKey: "abcdEFGHIJKLMNOP" });
    await cut.prompt("Hello");
    server.answer = stream(data({ error: `${"x".repeat(8192 - 8)}zzzzabcdQQ` }));
    await cut.prompt("Hello");
    assert.deepEqual(cut.errors().map((text) => text.replace(/x{100,}/, "x")),
        ["openai-sse HTTP 404: x...", "openai-sse: the server ended the answer with an error: x..."], "the longest beginning is taken out, also when another begins as it ends");
    const whole = await started(refuse(400, "Missing required parameter api-version"), { baseURL: `${BASE}?api-version=2024-10-21` });
    await whole.prompt("Hello");
    assert.deepEqual(whole.errors(), ["openai-sse HTTP 400: Missing required parameter api-version"], "a text that is not cut keeps its last word");
    const long = `${"x".repeat(8192 - 12)} api-version`;
    server.answer = stream(data({ error: long }));
    await whole.prompt("Hello");
    assert.equal(whole.errors().at(-1), `openai-sse: the server ended the answer with an error: ${long}`, "nor is one that just fits");
    server.answer = stream(data({ error: "y".repeat(9000) }));
    await whole.prompt("Hello");
    assert.equal(whole.errors().at(-1).match(/y+$/)[0].length, 8192);
    const spaced = await started(refuse(404, "s%2Fcret+word"), { baseURL: `${BASE}?code=s%2Fcret%20word` });
    await spaced.prompt("Hello");
    assert.deepEqual(spaced.errors(), ["openai-sse HTTP 404: ..."], "a space written as + by a server that was given %20");
});

test("a redirect is not followed, and the message says so without the address", async () => {
    for (const status of [301, 302, 303, 307, 308]) {
        const chat = await started(refuse(status, "", { Location: "/secret" }), { apiKey: KEY });
        await chat.prompt("Hello");
        assert.deepEqual(chat.errors(), ["openai-sse request failed: the server redirects to another address, which is not followed"]);
        assert.deepEqual(server.seen.map(({ url }) => url), ["/v1/chat/completions"]);
    }
    let isClosed;
    const chat = await started((_, response) => {
        isClosed = closing(response);
        response.writeHead(302, { Location: "/secret" });
        response.write("a body that does not end");
    });
    await chat.prompt("Hello");
    assert.deepEqual(chat.errors(), ["openai-sse request failed: the server redirects to another address, which is not followed"]);
    await isClosed;
});

test("a connection that breaks keeps the part that has come", async () => {
    const chat = await started((_, response) => response.write(delta({ content: "Half" }), () => response.destroy()));
    await chat.prompt("Hello");
    assert.deepEqual(chat.errors(), ["openai-sse request failed: the connection ended before the answer was complete"]);
    assert.deepEqual(chat.ends(), [["openai-msg-1", "error"]]);
    server.answer = stream(DONE);
    await chat.prompt("Again");
    assert.deepEqual(chat.sent(), ["user: Hello", "assistant: Half", "user: Again"]);
});

test("a server that is not there: the reasons a page can have, without the address", async () => {
    const closed = createServer().listen(0, "127.0.0.1");
    await once(closed, "listening");
    const { port } = closed.address();
    await new Promise((resolve) => closed.close(resolve));
    const reasons = async (page) => {
        globalThis.document = { baseURI: page };
        try {
            const chat = await started(stream(DONE), { baseURL: `http://127.0.0.1:${port}/v1`, apiKey: KEY });
            await chat.prompt("Hello");
            return chat.errors()[0].replace("openai-sse request failed: ", "").split(", or ");
        } finally {
            delete globalThis.document;
        }
    };
    const [NOT_THERE, CORS, POLICY, MIXED] = await reasons("https://app.example/");
    assert.equal(NOT_THERE, "the server cannot be reached");
    assert.match(CORS, /\(CORS\)$/);
    assert.match(POLICY, /\(connect-src\)$/);
    assert.match(MIXED, /https use a server on http$/);
    assert.deepEqual(await reasons("http://app.example/"), [NOT_THERE, CORS, POLICY]);
    assert.deepEqual(await reasons(`http://127.0.0.1:${port}/chat/`), [NOT_THERE]);
});

test("a server that says nothing for two minutes has failed, and one that is slow has not", async () => {
    const chat = await started((_, response) => { chat.response = response; response.write(delta({ content: "1" })); });
    const turn = chat.prompt("Hello");
    await chat.until("messageDelta");
    while (chat.scheduler.waiting.length === 0) await new Promise(setImmediate);
    chat.scheduler.advance(119_000);
    chat.response.write(delta({ reasoning: "2" }));
    await chat.until("thoughtDelta");
    while (chat.scheduler.waiting.length === 0) await new Promise(setImmediate);
    chat.scheduler.advance(119_000);
    assert.deepEqual(chat.errors(), []);
    chat.scheduler.advance(1_000);
    await turn;
    assert.deepEqual(chat.errors(), ["openai-sse request failed: the server has sent nothing for 120 seconds"]);
});

// MARK: - The parts

test("a line ends at LF, CR LF or CR and nowhere else, and has a limit", () => {
    const splitter = new ChatLineSplitter(5);
    const add = (text) => splitter.add(new TextEncoder().encode(text));
    assert.deepEqual([add("a\r"), add("\nb\rc\n\n"), add("d\u2028\u2029"), add("\u0085"), add("\n")], [["a"], ["b", "c"], [], [], ["d\u2028\u2029\u0085"]]);
    assert.deepEqual([add("12345"), splitter.finish()], [[], ["12345"]]);
    add("123");
    assert.throws(() => add("456"), /the answer has a line longer than/);
    const cut = new ChatLineSplitter();
    cut.add(new Uint8Array([0x61, 0xC3]));
    assert.deepEqual([cut.finish(), new ChatLineSplitter().finish()], [["a\uFFFD"], []]);
});

test("what a server sends in another form than expected is taken as absent", () => {
    assert.deepEqual(["data:x", "data: \t x \t", "data", " data: x", "event: data:"].map(eventData), ["x", "x", null, null, null]);
    const nothing = { content: undefined, reasoning: undefined, toolCalls: [], finishReason: undefined, usage: undefined };
    for (const chunk of [{}, { choices: {} }, { choices: [null] }, { choices: [{ delta: "x", finish_reason: 1 }] }, { usage: null }, { usage: { total_tokens: "5" } },
        { choices: [{ delta: { content: 5, reasoning: {}, tool_calls: [null, "x"] } }] }, { usage: { completion_tokens: 5 } }]) {
        assert.deepEqual(readChunk(chunk), nothing, JSON.stringify(chunk));
    }
    assert.deepEqual(readChunk({ usage: { total_tokens: 9, prompt_tokens: 1 } }).usage, { used: 9 });
    assert.deepEqual(readChunk({ choices: [{ delta: { tool_calls: [{ function: null }] } }] }).toolCalls, [{ index: 0, id: undefined, name: undefined, argumentsText: undefined }]);
    assert.deepEqual(["", "[]", "{\"data\":[{}, {\"id\":\"b\"}]}"].map(firstModel), [undefined, undefined, "b"]);
    assert.deepEqual([" ", "{\"a", "{\"n\":12345678901234567890}", "3"].map(readableArguments), [undefined, "{\"a", "{\"n\":12345678901234567890}", "3"]);
    assert.deepEqual([refusalText(500, " \n"), refusalText(500, "{\"error\":\"x\"}")], ["openai-sse HTTP 500", "openai-sse HTTP 500: {\"error\":\"x\"}"]);
    const error = (value) => errorInAnswer({ error: value });
    assert.deepEqual([undefined, null, false, "", "  ", 5, []].map(error), Array(7).fill(null));
    assert.deepEqual([" x ", { message: "m", code: 1 }, { message: "", code: 1 }, { message: " " }, { code: 1 }].map(error),
        ["x", "m", "{\"message\":\"\",\"code\":1}", "{\"message\":\" \"}", "{\"code\":1}"]);
    assert.equal(JSON.parse(requestBody("m", [], { max_tokens: 5 })).max_tokens, 5);
});

test("the module registers itself", () => {
    assert.equal(transportRegistry.isRegistered("openai-sse"), true);
    assert.ok(transportRegistry.make("openai-sse", { baseURL: BASE }, makeLogger()) instanceof OpenAIChatTransport);
    assert.equal(transportRegistry.make("openai-sse", {}, makeLogger()), null, "it waits for an address");
});
