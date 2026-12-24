// Tests for what the host gives a web chat at run time (src/ChatChannels.js), and for what the agent is
// told of it (AgentContext.js). Many are those of ChatView's Swift tests.

import { test } from "node:test";
import assert from "node:assert/strict";
import { runInNewContext } from "node:vm";
import { TestTransport, make } from "./chat-harness.mjs";
import { registerTransport } from "../src/ChatTransportRegistry.js";

// Each transport the configurations below made, the latest last.
let made = [];
registerTransport("test", ({ settings }) => {
    if (settings.isIncomplete) throw new Error("no key");
    const transport = new TestTransport(...settings.capabilities ?? []);
    transport.settings = settings;
    made.push(transport);
    return transport;
});

const config = (name, more) => ({ protocol: "test", transport: { name, ...more } });
const message = (id, text = id, role = "agent") => ({ type: "message", message: { id, role, text } });
const marker = (id, more) => ({ type: "sessionEvent", sessionEvent: { id, kind: "resumed", ...more } });
const transcript = (items, more) => ({ version: 1, items, ...more });
const lines = (...items) => items.map((item) => JSON.stringify(item)).join("\n");
const bytes = (value) => new TextEncoder().encode(JSON.stringify(value));

const start = (id) => ({ event: "messageStart", itemID: id, role: "agent" });
const delta = (itemID, text) => ({ event: "messageDelta", itemID, text });
const end = (itemID, stopReason = "end_turn") => ({ event: "messageEnd", itemID, stopReason });
const thought = (itemID, text) => ({ event: "thoughtDelta", itemID, text });

/** A chat that has appeared, with these values in its channels. */
function started(values = { config: config("A") }, options) {
    made = [];
    const chat = make(options);
    chat.channels = chat.store.channels;
    chat.give = (name, value) => chat.channels.receive(name, value);
    chat.channels.start(values);
    chat.warnings = () => chat.logger.messages.filter(({ level }) => level === "warning").map(({ message: text }) => text);
    chat.ids = () => chat.store.items.map((item) => (item.message ?? item.sessionEvent ?? item).id);
    return chat;
}

const last = () => made.at(-1);

// MARK: - The configuration

test("without a configuration the chat waits for one, and starts with the first that is complete", () => {
    const { store, give } = started({});
    assert.equal(store.status.isConfigured, false);
    give("config", config("A", { isIncomplete: true }));
    assert.equal(store.status.isConfigured, false);
    give("config", config("A"));
    assert.deepEqual([store.status.isConfigured, made.length], [true, 1]);
    give("config", config("B", { isIncomplete: true }));
    assert.deepEqual([made.length, last().isStopped], [1, false], "an incomplete one does not end what runs");
});

test("a configuration is an object, its text or its bytes, and is local without a protocol", () => {
    for (const value of [{}, { transport: { echo: true } }, "{}", bytes({ protocol: "local" }), { protocol: null, transport: null }]) {
        const chat = started({ config: value });
        assert.deepEqual([chat.store.status.isConfigured, made.length, chat.warnings()], [true, 0, []], JSON.stringify(value));
        chat.channels.stop();
    }
});

test("the same configuration again changes nothing, in whatever order and form", () => {
    const { give } = started();
    give("config", config("A"));
    give("config", { transport: { name: "A" }, protocol: "test", other: 1 });
    give("config", JSON.stringify(config("A")));
    assert.equal(made.length, 1);
    give("config", config("B"));
    assert.deepEqual([made.length, made[0].isStopped], [2, true]);
});

test("the settings are a copy, so the host's own changes to its object are seen", () => {
    const { give, channels } = started({});
    const value = config("A");
    give("config", value);
    last().settings.name = "changed by the transport";
    give("config", value);
    assert.equal(made.length, 1);
    value.transport.name = "B";
    assert.equal(last().settings.name, "changed by the transport");
    give("config", value);
    assert.deepEqual([made.length, last().settings], [2, { name: "B" }]);
    last().settings.name = "changed again";
    channels.stop();
    channels.start();
    assert.deepEqual([made.length, last().settings], [3, { name: "B" }]);
});

test("settings are any JSON, also from another window, and a key without a value is as good as none", () => {
    const { give, warnings } = started({});
    const settings = { name: "A", list: [1, null, { deep: true }], none: null };
    give("config", { protocol: "test", transport: Object.assign(Object.create(null), settings, { later: undefined }) });
    assert.deepEqual([last().settings, warnings()], [settings, []]);
    give("config", { protocol: "test", transport: runInNewContext(`(${JSON.stringify(settings)})`) });
    assert.deepEqual([made.length, warnings()], [1, []]);
});

test("settings that answer differently each time are checked as they are copied", () => {
    const answers = (...values) => ({ get key() { return values.length > 1 ? values.shift() : values[0]; } });
    const { give, warnings } = started({});
    give("config", { protocol: "test", transport: answers("text", new Date(0)) });
    assert.deepEqual([last().settings, warnings()], [{ key: "text" }, []]);
    give("config", { protocol: "test", transport: { list: [answers("text", new Map())] } });
    assert.deepEqual([last().settings, warnings()], [{ list: [{ key: "text" }] }, []]);
    give("config", { protocol: "test", transport: answers(new Date(0), "text") });
    assert.deepEqual([made.length, warnings().length], [2, 1]);
});

test("a setting with an unusual name is a setting like any other", () => {
    const { give } = started({});
    give("config", '{"protocol":"test","transport":{"__proto__":{"isIncomplete":true},"toJSON":"x"}}');
    assert.equal(made.length, 1);
    assert.deepEqual([Object.keys(last().settings), last().settings.isIncomplete], [["__proto__", "toJSON"], undefined]);
});

test("another configuration goes on with the conversation, and closes the answer it interrupts", () => {
    const { give, route, store, texts, entries } = started({ config: config("A"), content: transcript([message("u1", "q", "local")]) });
    route(start("m1"), delta("m1", "half"));
    give("config", config("B"));
    assert.deepEqual([texts(), entries.map(({ id }) => id), store.status.isStreaming], [["q", "half"], ["m1"], false]);
    assert.deepEqual([last().primed, last().reserved], [[["q", "half"]], [["u1", "m1"]]]);
});

test("a configuration given from inside a switch: the same one is no other, and a new one is the last", () => {
    for (const [inside, names] of [["B", ["A", "B"]], ["C", ["A", "B", "C"]]]) {
        const chat = started();
        chat.route(start("m1"), delta("m1", "half"));
        chat.onNext("entry", () => chat.give("config", config(inside)));
        chat.give("config", config("B"));
        assert.deepEqual(made.map(({ settings }) => settings.name), names);
        assert.deepEqual(made.map(({ isStopped }) => isStopped), names.map((_, index) => index < names.length - 1), "one that is not used is stopped too");
        assert.deepEqual([last().primed, chat.store.sessionNumber > 0], [[["half"]], true]);
        chat.give("config", config(inside));
        assert.equal(made.length, names.length);
    }
});

test("a host that gives another configuration at each entry of a switch comes to an end", () => {
    const chat = started();
    chat.route(...["t1", "t2", "t3"].map((id) => ({ event: "toolCall", toolCall: { id, title: "T", kind: "read", status: "pending", contentText: "" } })));
    let count = 0;
    chat.onEvent = ({ event }) => { if (event === "entry") chat.give("config", config(`n${count += 1}`)); };
    chat.give("config", config("B"));
    assert.ok(count >= 3 && count < 10, String(count));
    assert.deepEqual(made.filter(({ isStopped }) => !isStopped), [last()]);
});

test("a viewer has no transport, but shows what it is given", () => {
    const { store, ids, give } = started({ config: config("A"), content: transcript([message("a")]) }, { properties: { readOnly: true } });
    give("append", marker("s1"));
    assert.deepEqual([ids(), store.status.isConfigured, made.length], [["a", "s1"], false, 0]);
});

test("when the chat goes away and comes back, the conversation goes on with a new session", () => {
    const { channels, store, give, ids, texts, route } = started({ config: config("A"), content: transcript([message("a")]) });
    route(delta("m1", "half"));
    channels.stop();
    assert.deepEqual([store.status.isConfigured, last().isStopped, texts()], [false, true, ["a", "half"]]);
    give("append", marker("s1"));
    give("config", config("B"));
    assert.deepEqual([made.length, ids()], [1, ["a", "m1"]], "nobody listens meanwhile");
    channels.start({ config: config("A"), content: transcript([message("a")]) });
    assert.deepEqual([made.length, last().primed, ids()], [2, [["a", "half"]], ["a", "m1"]], "the transcript is not loaded again");
    channels.stop();
    channels.start({ config: config("B") });
    assert.deepEqual([made.length, last().settings.name], [3, "B"]);
    channels.stop();
    channels.start({ config: config("C", { isIncomplete: true }) });
    assert.deepEqual([made.length, last().settings.name], [4, "B"], "what it had, as the new one is not complete");
    channels.start();
    assert.equal(made.length, 4);
});

test("a configuration given from inside the closing does not start a session", () => {
    const chat = started();
    chat.route(delta("m1", "half"));
    chat.onNext("entry", () => chat.give("config", config("B")));
    chat.channels.stop();
    assert.deepEqual([made.length, chat.store.hasSession], [1, false]);
    chat.channels.start({ config: config("B") });
    assert.equal(last().settings.name, "B");
});

// MARK: - A transcript

test("a transcript takes the place of what is there, and the agent is told of its messages", () => {
    const { store, give, route, ids, changes, entries } = started();
    route(
        { event: "plan", plan: [{ id: 0, content: "old", status: "pending" }] }, { event: "usage", usage: { used: 1, size: 2 } },
        { event: "historyPage", items: [], hasMore: false }, { event: "typingChanged", isTyping: true, senderID: "x" },
        { event: "connectionStateChanged", state: "connected" },
    );
    const { length } = entries;
    changes.length = 0;
    const items = [message("u1", "q", "local"), { type: "thought", message: { id: "t1", role: "agent", text: "hm" } }, message("a1", "r")];
    give("content", transcript(items, { title: "Trip", usage: { used: 5, size: 9 }, participants: [{ id: "me", name: "Me", isSelf: true }] }));
    assert.deepEqual(ids(), ["u1", "t1", "a1"]);
    assert.ok(changes.some(({ kind }) => kind === "replaced"));
    const { title, usage, plan, participants, hasEarlier, typingParticipants, connectionState } = store.status;
    assert.deepEqual({ title, usage, plan, participants, hasEarlier, typingParticipants, connectionState }, {
        title: "Trip", usage: { used: 5, size: 9 }, plan: [], participants: [{ id: "me", name: "Me", isSelf: true }], hasEarlier: true,
        typingParticipants: [], connectionState: "connected",
    });
    assert.deepEqual([last().primed.at(-1), last().reserved.at(-1)], [["q", "r"], ["u1", "t1", "a1"]]);
    assert.equal(entries.length, length, "the host has it");
    give("content", transcript([]));
    assert.deepEqual([ids(), last().primed.at(-1), store.status.title, store.status.usage], [[], [], undefined, undefined], "a new chat");
});

test("a transcript given before the transport is told to it once", () => {
    const { store } = started({ config: config("A"), content: JSON.stringify(transcript([message("a")])) });
    assert.deepEqual([last().primed, store.status.contextState], [[["a"]], "synced"]);
});

test("the same transcript again changes nothing, even when the chat has gone on, unless the directive is another", () => {
    const { give, ids, store } = started();
    const items = [message("a")];
    for (const value of [transcript(items), JSON.stringify(transcript(items)), bytes(transcript(items)), transcript(items, { prime: true, unknown: 1 })]) {
        give("content", value);
        store.send("more");
    }
    assert.deepEqual(ids(), ["a", "user-1", "user-2", "user-3", "user-4"]);
    give("content", transcript(items, { prime: false }));
    assert.deepEqual([ids(), last().primed.at(-1)], [["a"], []]);
    give("content", transcript(items));
    assert.deepEqual(last().primed.at(-1), ["a"]);
    const { length } = last().primed;
    give("content", transcript(items, { condense: {} }));
    assert.deepEqual([last().primed.length, last().condensed.at(-1)], [length + 1, {}]);
});

test("new ids begin after those of a transcript", () => {
    const { store, give, ids } = started();
    give("content", transcript([message("user-7", "q", "local"), { type: "error", id: "error-9", text: "x" }]));
    store.send("more");
    assert.equal(ids().at(-1), "user-10");
});

test("the document's own transcript is loaded once, and gives way to the host's", () => {
    const options = { properties: { content: transcript([message("a")]) } };
    const chat = started({ config: config("A") }, options);
    assert.deepEqual([chat.ids(), last().primed], [["a"], [["a"]]]);
    chat.store.send("more");
    chat.channels.stop();
    chat.channels.start({ config: config("A") });
    assert.deepEqual(chat.ids(), ["a", "user-1"]);
    assert.deepEqual(started({ content: transcript([message("b")]) }, options).ids(), ["b"]);
    const bad = started({}, { properties: { content: 5 } });
    assert.deepEqual([bad.ids(), bad.warnings().length], [[], 1]);
});

test("what cannot be read in a transcript is shown in its place and reported", () => {
    const { ids, warnings } = started({ content: transcript([message("a"), { type: "later" }], { plan: 5 }) });
    assert.deepEqual(ids(), ["a", "unreadable-item-1"]);
    assert.match(warnings()[0], /1 unreadable item/);
    assert.match(warnings()[1], /plan/);
});

test("a transcript in the middle of a turn ends it: the text that waits is dropped, and the agent is stopped", () => {
    for (const prime of [true, false, "defer"]) {
        const chat = started();
        chat.store.send("question");
        chat.route(delta("m1", "half"), { event: "permissionRequest", request: { id: "p1", title: "A", options: [] } });
        chat.give("content", transcript([message("m1", "other")], { prime }));
        const { isStreaming, awaitingReply, pendingPermissions } = chat.store.status;
        assert.deepEqual([isStreaming, awaitingReply, pendingPermissions], [false, false, []], String(prime));
        assert.deepEqual(last().commands, ["prompt question", "cancel"], String(prime));
        chat.scheduler.advance(1_000);
        assert.deepEqual(chat.texts(), ["other"], String(prime));

        // The old turn ends now, which says nothing about what the agent knows of the new conversation.
        const { contextState } = chat.store.status;
        chat.route(end("gone", "cancelled"));
        assert.equal(chat.store.status.contextState, contextState, String(prime));
        chat.store.send("next");
        chat.route(delta("m2", "x"), end("m2", "cancelled"));
        assert.equal(chat.store.status.contextState, prime === false ? "fresh" : "pending", String(prime));
    }
});

test("after a turn that a transcript ended, the agent holds more than what it was told before", () => {
    const items = [message("a")];
    const chat = started({ config: config("A"), content: transcript(items) });
    chat.store.send("question");
    chat.give("content", transcript(items, { prime: "defer" }));
    assert.equal(chat.store.status.contextState, "pending");
    // A new session has no such turn, so the first that ends there counts.
    chat.store.send("again");
    chat.give("content", transcript(items));
    chat.give("config", config("B"));
    chat.store.send("next");
    chat.route(delta("m1", "x"), end("m1", "cancelled"));
    assert.equal(chat.store.status.contextState, "pending");
});

test("a request for older items is forgotten with the conversation it was for", () => {
    const chat = started({ config: config("A", { capabilities: ["paging"] }), content: transcript([message("a")]) });
    chat.store.people.setNearTop(true);
    chat.give("content", transcript([message("b")]));
    assert.equal(chat.store.status.isLoadingEarlier, false);
    chat.store.people.setNearTop(true);
    assert.deepEqual(last().sent.map(({ beforeItemID }) => beforeItemID), ["a", "b"]);
});

test("a read mark is sent again for another conversation, and not for an item that is gone", () => {
    const remote = (id) => ({ event: "messageReceived", message: { id, role: "remote", text: id } });
    const chat = started({ config: config("A", { capabilities: ["readReceipts"] }) });
    const marks = () => last().sent.map(({ upToItemID }) => upToItemID);
    chat.route(remote("a"));
    chat.scheduler.advance(2_000);
    chat.give("content", transcript([message("a", "a", "remote")], { title: "again" }));
    chat.store.people.setAtBottom(true);
    chat.scheduler.advance(2_000);
    assert.deepEqual(marks(), ["a", "a"]);
    chat.route(remote("b"));
    chat.give("content", transcript([]));
    chat.scheduler.advance(2_000);
    assert.deepEqual(marks(), ["a", "a"]);
});

test("a transcript given from inside an entry is not closed with what it takes the place of", () => {
    const chat = started();
    const call = (status, contentText) => ({ id: "t1", title: "T", kind: "read", status, contentText });
    chat.route(thought("h1", "hm"), { event: "toolCall", toolCall: call("pending", "") }, delta("m1", "half"));
    const complete = transcript([{ type: "toolCall", toolCall: call("completed", "output") }, message("m1", "whole")]);
    chat.onNext("entry", () => chat.give("content", complete));
    chat.give("config", config("B"));
    assert.deepEqual(chat.store.items, complete.items);
    assert.deepEqual(last().primed, [["whole"]]);

    // The transport is the same one here, and still ends the message it has begun.
    const other = started();
    other.route(thought("h1", "hm"));
    other.onNext("entry", () => other.give("content", transcript([message("r1")])));
    other.route(start("m2"), delta("m2", "late"), end("m2", "cancelled"));
    assert.deepEqual([other.texts(), other.store.status.isStreaming, other.store.status.contextState], [["r1", "late"], false, "synced"]);
});

// MARK: - What the agent is told

test("prime false begins anew: nothing is told, then or later", () => {
    const { store, give, route } = started({ config: config("A"), content: transcript([message("a")], { prime: false }) });
    assert.deepEqual([last().primed, last().reserved, store.status.contextState], [[[]], [["a"]], "fresh"]);
    give("append", message("b"));
    store.send("question");
    route(delta("m1", "x"), end("m1", "cancelled"));
    store.send("again");
    assert.deepEqual([last().primed, store.status.contextState], [[[]], "fresh"]);
    give("content", transcript([], { prime: false }));
    assert.equal(store.status.contextState, "synced", "with nothing on screen there is no difference");
    give("content", transcript([message("a")]));
    give("content", transcript([message("b")], { prime: false }));
    give("content", transcript([message("a")], { prime: "defer" }));
    assert.equal(store.status.contextState, "pending", "it has forgotten the first");
});

test("a deferred transcript is told with the next message, and not when the agent has it already", () => {
    const { store, give, route } = started();
    const [a, b] = [[message("a")], [message("b")]];
    give("content", transcript(a));
    give("content", transcript(b, { prime: "defer" }));
    assert.deepEqual([last().primed, last().reserved.at(-1), store.status.contextState], [[[], ["a"]], ["b"], "pending"]);
    give("content", transcript(a, { prime: "defer" }));
    assert.equal(store.status.contextState, "synced", "back at the one it has");
    store.send("question");
    route(delta("m1", "answer"), end("m1"));
    assert.equal(last().primed.length, 2);
    // The turn has made the agent's conversation longer, so the short one is another now, and the long one is not.
    give("content", transcript([...a, message("user-1", "question", "local"), message("m1", "answer")], { prime: "defer" }));
    assert.equal(store.status.contextState, "synced");
    give("content", transcript(a, { prime: "defer" }));
    assert.equal(store.status.contextState, "pending");
    store.send("next");
    assert.deepEqual([last().primed.at(-1), last().commands.at(-1), store.status.contextState], [["a"], "prompt next", "synced"]);
});

test("after a deferred transcript a new transport is not told before the next message either", () => {
    const { store, give } = started({ config: config("A"), content: transcript([message("a")], { prime: "defer" }) });
    give("config", config("B"));
    assert.deepEqual([made.map(({ primed }) => primed), store.status.contextState], [[[], []], "pending"]);
    store.send("question");
    assert.deepEqual([last().primed, last().commands], [[["a"]], ["prompt question"]]);
});

test("a request for a summary goes with the conversation it came with, also when that is told again", () => {
    const read = (condense) => started({ config: config("A"), content: transcript([message("a")], { condense }) }) && last().condensed[0];
    assert.deepEqual(read({ keepRecentTurns: 6, maxDigestTokens: 900.5, backend: " session ", other: 1 }), { keepRecentTurns: 6, maxDigestTokens: 900, backend: "session" });
    assert.deepEqual([read({}), read(true), read({ backend: " ", keepRecentTurns: "6" })], [{}, {}, {}]);
    assert.deepEqual([read(undefined), read(false), read("yes"), read([])], [undefined, undefined, undefined, undefined]);

    const { store, give, route } = started({ config: config("A"), content: transcript([message("a")], { condense: { backend: "x" } }) });
    store.send("question");
    route(delta("m1", "x"), end("m1", "cancelled"));
    store.send("again");
    assert.deepEqual(last().condensed, [{ backend: "x" }, { backend: "x" }]);
    give("content", transcript([message("a")], { prime: "defer" }));
    give("content", transcript([message("a")]));
    assert.equal(last().condensed.at(-1), undefined);
    give("content", transcript([message("a")], { prime: "defer", condense: { backend: "y" } }));
    assert.equal(store.status.contextState, "pending", "the same messages, but a summary is asked for now");
});

test("a switch from inside a sent message honors the directive, and tells of the message once, as the prompt", () => {
    for (const [prime, primed, state] of [[true, [["hi"]], "synced"], ["defer", [["hi"]], "synced"], [false, [[]], "fresh"]]) {
        for (const event of ["send", "messageFinalized", "entry"]) {
            const chat = started({ config: config("A"), content: transcript([message("m0", "hi")], { prime }) });
            chat.onNext(event, () => chat.give("config", config("B")));
            chat.store.send("question");
            assert.deepEqual([last().primed, last().commands, chat.store.status.contextState], [primed, ["prompt question"], state], `${prime} ${event}`);
            assert.deepEqual(made[0].commands, [], `${prime} ${event}`);
        }
    }
});

test("a message from inside a switch waits for the new transport, which is told of a deferred transcript first", () => {
    for (const [prime, primed] of [[true, [["hi", "half"]]], ["defer", [["hi", "half"]]], [false, [[]]]]) {
        const chat = started({ config: config("A"), content: transcript([message("m0", "hi")], { prime }) });
        const { length } = last().primed;
        chat.route(delta("m1", "half"));
        chat.onNext("entry", () => chat.store.send("question"));
        chat.give("config", config("B"));
        assert.deepEqual([made[0].primed.length, made[0].commands], [length, []], String(prime));
        assert.deepEqual([last().primed, last().commands], [primed, ["prompt question"]], String(prime));
    }
});

test("a transcript from inside a sent message: neither is the message told twice", () => {
    for (const prime of [true, "defer"]) {
        const chat = started();
        chat.onNext("entry", () => chat.give("content", transcript([message("m0", "hi"), message("user-1", "question", "local")], { prime })));
        chat.store.send("question");
        assert.deepEqual([last().primed.at(-1), last().commands, chat.store.status.awaitingReply], [["hi"], ["prompt question"], true], String(prime));
    }
    const chat = started();
    chat.onNext("entry", () => chat.give("content", transcript([message("user-1", "another", "local")])));
    chat.store.send("question");
    assert.deepEqual(last().primed.at(-1), ["another"], "another conversation has its own user-1");
});

test("a message sent as the chat closes fails, and not one of a transcript loaded meanwhile under its id", () => {
    const saved = transcript([{ type: "message", message: { id: "user-1", role: "local", text: "old", status: "sending" } }]);
    const chat = started({ config: config("A", { capabilities: ["readReceipts"] }) });
    chat.onNext("entry", () => {
        chat.give("content", saved);
        chat.channels.stop();
    });
    chat.store.send("question");
    assert.deepEqual(chat.store.items, saved.items);
    assert.deepEqual(chat.entries.map(({ data }) => data.message.text), ["question"], "the host has no other text under the id");
});

// MARK: - Items to add

test("an appended item comes at the end, once, and the host is told nothing", () => {
    const { store, give, ids, entries, route } = started({ config: config("A"), content: transcript([message("a")]) });
    give("append", marker("s1"));
    give("append", JSON.stringify(marker("s1", { modelLabel: "corrected" })));
    give("append", message("a", "again"));
    assert.deepEqual([ids(), entries, last().reserved.at(-1)], [["a", "s1"], [], ["s1"]]);
    assert.deepEqual([last().primed.length, store.status.contextState], [1, "synced"], "a line about the session is not for the agent");
    give("append", bytes(message("user-4", "", "local")));
    give("append", message("r1", "from another person", "remote"));
    assert.equal(store.status.contextState, "synced", "nor is an empty message, or one of other people");
    store.send("question");
    assert.equal(ids().at(-1), "user-5");
    give("content", transcript([]));
    give("append", marker("s1"));
    assert.deepEqual(ids(), ["s1"], "it can come again in another conversation");
    give("append", message("local-1"));
    route({ event: "messageIDConfirmed", localID: "local-1", serverID: "srv-1" });
    give("append", message("local-1"));
    assert.deepEqual(ids(), ["s1", "srv-1"], "nor does it come again when it has another id now");
});

test("an appended message is told to the agent before the next one, also when it came during a turn", () => {
    const { store, give, route } = started();
    give("append", message("n1", "note"));
    assert.equal(store.status.contextState, "pending");
    store.send("question");
    assert.deepEqual([last().primed.at(-1), store.status.contextState], [["note"], "synced"]);
    route(start("m1"));
    give("append", message("n2", "meanwhile"));
    route(end("m1"));
    assert.equal(store.status.contextState, "pending");
    store.send("next");
    assert.deepEqual(last().primed.at(-1), ["note", "question", "", "meanwhile"]);
    route(end("m2"));
    const { length } = last().primed;
    give("append", message("n3", "taken back"));
    route({ event: "messageDeleted", itemID: "n3" });
    store.send("last");
    assert.deepEqual([last().primed.length, store.status.contextState], [length, "synced"], "nothing is left to tell");
});

test("a message appended from inside a sent one is told with the next, since it stands below that one", () => {
    const chat = started();
    chat.onNext("entry", () => chat.give("append", message("n1", "note")));
    chat.store.send("question");
    assert.deepEqual([last().primed, last().commands, chat.store.status.contextState], [[[]], ["prompt question"], "pending"]);
});

test("an appended message counts as read when it is seen", () => {
    const { give, scheduler } = started({ config: config("A", { capabilities: ["readReceipts"] }) });
    give("append", message("a", "a", "remote"));
    scheduler.advance(2_000);
    assert.deepEqual(last().sent, [{ command: "markRead", upToItemID: "a" }]);
});

// MARK: - Items that wait for the next message

test("waiting items are placed in front of the next message and are in its entry, with the time of that moment", () => {
    const { store, give, ids, entries, changes, scheduler } = started();
    const dated = marker("s2", { timestamp: "2026-01-01T00:00:00Z" });
    const notice = { type: "system", id: "system-6", text: "no time" };
    give("lead", lines(marker("s1"), dated, notice));
    assert.deepEqual([ids(), changes.filter(({ kind }) => kind === "added")], [[], []]);
    scheduler.advance(90_000);
    store.send("question");
    const placed = [marker("s1", { timestamp: "2026-07-10T15:01:30Z" }), dated, notice];
    assert.deepEqual(store.items.slice(0, 3), placed);
    assert.deepEqual([ids(), last().reserved.slice(1)], [["s1", "s2", "system-6", "user-7"], [["s1"], ["s2"], ["system-6"]]]);
    assert.deepEqual(entries.map(({ id, lead }) => [id, lead]), [["user-7", placed]]);
    store.send("next");
    assert.equal(Object.hasOwn(entries[1], "lead"), false);
});

test("a message and what waits for it share one moment, which is not earlier than a time that waits", () => {
    const { store, give, scheduler } = started();
    const { now } = scheduler;
    scheduler.now = () => { scheduler.advance(1_000); return now.call(scheduler); }; // time goes on between two looks at the clock
    const times = () => store.items.slice(-3).map(({ message, sessionEvent }) => (message ?? sessionEvent).timestamp);
    give("lead", lines(marker("s1"), marker("s2", { timestamp: "2026-07-10T15:20:00Z" })));
    store.send("a");
    assert.deepEqual(times(), Array(3).fill("2026-07-10T15:20:00Z"));
    scheduler.setClock(1_783_695_600_000 + 7_200_000);
    give("lead", lines(marker("s3"), marker("s4")));
    store.send("b");
    assert.deepEqual(times(), Array(3).fill("2026-07-10T17:00:01Z"));
});

test("the channel has the whole list, and an empty value withdraws it", () => {
    for (const [value, expected] of [
        [[marker("s2"), JSON.stringify(marker("s3"))], ["s2", "s3"]], [marker("s2"), ["s2"]], [bytes(marker("s2")), ["s2"]],
        [`${lines(marker("s2"))}\n\n \n`, ["s2"]], [undefined, []], [null, []], ["", []], [" \n", []], [[], []], [new Uint8Array(), []],
        // Nothing that can be read is no list.
        ["{", ["s1"]], [[5], ["s1"]], [5, ["s1"]], [new Uint8Array([0xff]), ["s1"]],
    ]) {
        const { store, give, ids } = started();
        give("lead", marker("s1"));
        give("lead", value);
        store.send("q");
        assert.deepEqual(ids().slice(0, -1), expected, String(value));
    }
});

test("a line that cannot be read costs only itself, and a separator inside a text does not split it", () => {
    const { store, give, ids, warnings } = started();
    give("lead", `${lines(marker("s1", { modelLabel: "a\u2028b" }))}\n{"type":"later"}\n${lines(marker("s2"))}`);
    store.send("q");
    assert.deepEqual(ids(), ["s1", "s2", "user-1"]);
    assert.deepEqual([warnings().length, /lead channel: 1 value/.test(warnings()[0])], [1, true]);
});

test("an item is placed once, however long the channel holds it, and not when the transcript has it", () => {
    const { store, give, ids } = started();
    give("lead", marker("s1"));
    give("content", transcript([message("a")]));
    store.send("one");
    assert.deepEqual(ids(), ["a", "s1", "user-1"], "another transcript does not withdraw it");
    give("content", transcript([message("d"), message("user-1")]));
    store.send("one more"); // the channel was not written again
    assert.deepEqual(ids(), ["d", "user-1", "user-2"]);
    give("lead", marker("s1"));
    store.send("two");
    give("content", transcript([message("b")]));
    give("lead", marker("s1"));
    store.send("three");
    assert.deepEqual(ids(), ["b", "user-4"]);
    give("content", transcript([marker("s4")]));
    give("lead", marker("s4"));
    give("content", transcript([message("b"), message("user-4")]));
    store.send("five");
    assert.deepEqual(ids(), ["b", "user-4", "user-5"], "the transcript had it when it was given");
    give("lead", [marker("s2"), marker("s3"), marker("s3")]);
    give("append", marker("s2"));
    store.send("six");
    assert.deepEqual(ids(), ["b", "user-4", "user-5", "s2", "s3", "user-6"]);
});

test("a waiting message is told to the agent before the one it is placed in front of", () => {
    const { store, give } = started();
    give("lead", message("n1", "note"));
    store.send("question");
    assert.deepEqual([last().primed, last().commands], [[[], ["note"]], ["prompt question"]]);
    give("content", transcript([message("a")], { prime: false }));
    give("lead", message("n2", "note"));
    store.send("question");
    assert.deepEqual([last().primed.at(-1), store.status.contextState], [[], "fresh"]);
});

// MARK: - Values that cannot be read

test("a value that cannot be read is ignored with one warning, whatever it is, and never throws", () => {
    const circular = { protocol: "test" };
    circular.transport = circular;
    const failing = { get items() { throw new Error("no"); }, get type() { throw new Error("no"); }, get protocol() { throw new Error("no"); } };
    const values = [
        5, true, [], [[]], "{", "[]", "5", "\"{}\"", Symbol("x"), () => {}, 5n, new Date(0), Promise.resolve({}), new Map(), new Uint8Array([0xff]), failing,
        new Proxy({}, { getOwnPropertyDescriptor() { throw new Error("no"); }, get() { throw new Error("no"); } }),
    ];
    const bad = {
        config: [...values, circular, { protocol: 5 }, { transport: "x" }, { transport: { n: 5n } },
            ...[new Map([["key", "x"]]), new Date(0), { toJSON: () => ({ key: "x" }) }, new (class { key = "x"; })(), () => {}, NaN].flatMap((part) => [
                { transport: part }, { transport: { list: [part] } },
            ])],
        content: [...values, { items: 5 }, { version: "x" }],
        append: [...values, {}, { type: "later" }, { type: "message" }],
        lead: values.filter((value) => !(Array.isArray(value) && value.length === 0)),
    };
    for (const [name, given] of Object.entries(bad)) {
        for (const [index, value] of given.entries()) {
            const { give, ids, warnings } = started({ config: config("A"), content: transcript([message("a")]) });
            give(name, value);
            give(name, value);
            assert.deepEqual([ids(), made.length, last().isStopped], [["a"], 1, false], `${name} ${index}`);
            assert.equal(warnings().length, 1, `${name} ${index}`);
            assert.match(warnings()[0], new RegExp(`^Chat ${name} channel: `));
        }
    }
});

test("a value that throws when it is only looked at is ignored too", () => {
    const { proxy, revoke } = Proxy.revocable({}, {});
    revoke();
    for (const name of ["config", "content", "append", "lead"]) {
        const { give, ids, warnings } = started({ config: config("A"), content: transcript([message("a")]) });
        give(name, proxy);
        give(name, proxy);
        assert.deepEqual([ids(), made.length, last().isStopped, warnings().length], [["a"], 1, false, 1], name);
    }
});

test("an empty value says nothing", () => {
    for (const value of [undefined, null, "", " \n", new Uint8Array(), new ArrayBuffer(0)]) {
        const { give, ids, warnings, store } = started({ config: config("A"), content: transcript([message("a")]) });
        for (const name of ["config", "content", "append", "lead", "other"]) give(name, value);
        assert.deepEqual([ids(), made.length, store.hasSession, warnings()], [["a"], 1, true, []]);
    }
});

test("the warning comes again for another value, or when a good one was there between", () => {
    const { give, warnings } = started();
    for (const value of ["{", "{", "[", "{", marker("s1"), "{", "", "{"]) give("append", value);
    assert.equal(warnings().length, 5);
    for (const byte of [0xfe, 0xfe, 0xff]) give("content", new Uint8Array([byte]));
    assert.equal(warnings().length, 7);
});
