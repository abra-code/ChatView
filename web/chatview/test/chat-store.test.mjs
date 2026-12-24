// Tests for the store of the web's chat (src: ChatStore.js and its parts): the turns of an agent, what
// the view and the host are told, and a host that acts from inside what it is told. Many are those of ChatView's Swift tests.

import { test } from "node:test";
import assert from "node:assert/strict";
import { TestTransport, assertScenario, make } from "./chat-harness.mjs";
import { LocalChatTransport } from "../src/LocalChatTransport.js";

const settled = () => new Promise((resolve) => setImmediate(resolve));

const start = (itemID, role = "agent") => ({ event: "messageStart", itemID, role });
const delta = (itemID, text) => ({ event: "messageDelta", itemID, text });
const end = (itemID, stopReason) => ({ event: "messageEnd", itemID, stopReason });
const thought = (itemID, text) => ({ event: "thoughtDelta", itemID, text });
const call = (id, fields) => ({ event: "toolCall", toolCall: { id, title: "Read", kind: "read", status: "pending", contentText: "", ...fields } });
const update = (id, fields) => ({ event: "toolCallUpdate", update: { id, ...fields } });
const request = (id) => ({ event: "permissionRequest", request: { id, title: "Allow?", options: [{ id: "yes", name: "Yes", kind: "allow_once" }] } });

// MARK: - The fixtures

for (const name of ["01-segmented-turn", "02-implicit-open", "03-thought-close", "04-plan-usage", "05-error-path", "06-permission"]) {
    test(`scenario ${name}`, () => assertScenario(name));
}

// MARK: - Turns

test("pieces of text reach the item together, at most 20 times a second", () => {
    const { store, route, scheduler, changes, texts } = make();
    route(start("m1"));
    changes.length = 0;
    for (let i = 0; i < 100; i += 1) {
        route(delta("m1", "x"));
        scheduler.advance(10);
    }
    assert.ok(changes.length <= 20, `${changes.length}`);
    assert.ok(changes.every(({ kind, index }) => kind === "updated" && index === 0));
    scheduler.advance(50);
    assert.deepEqual(texts(), ["x".repeat(100)]);
    assert.equal(store.items[0].message.isStreaming, true);
});

test("the end of a message brings its last piece at once", () => {
    const { store, route, scheduler, entries } = make();
    route(start("m1"), delta("m1", "Hello"));
    scheduler.advance(50);
    route(delta("m1", " there"), end("m1", "end_turn"));
    assert.deepEqual(store.items, [{ type: "message", message: { id: "m1", role: "agent", text: "Hello there" } }]);
    assert.deepEqual(entries.map(({ data }) => data.message.text), ["Hello there"]);
    scheduler.advance(1000);
    assert.equal(store.items[0].message.text, "Hello there");
});

test("an emoji in two pieces arrives whole, and half of one is not saved", () => {
    const { route, texts } = make();
    route(delta("a", "\uD83D"), delta("a", "\uDE00"), end("a"), delta("b", "x\uD83D"), end("b"));
    assert.deepEqual(texts(), ["\u{1F600}", "x\uFFFD"]);
});

test("a thought closes when the next item begins", () => {
    for (const next of [start("m1"), call("t1"), request("p1"), end("m1", "end_turn")]) {
        const { store, route, entryTypes } = make();
        route(thought("th", "let me "), thought("th", "think"));
        assert.equal(store.status.isStreaming, true);
        assert.deepEqual(entryTypes(), []);
        route(next);
        assert.deepEqual(store.items[0], { type: "thought", message: { id: "th", role: "agent", text: "let me think" } });
        assert.deepEqual(entryTypes(), ["thought th"]);
    }
});

test("late text of a thought is dropped once its turn is over, during the next turn too", () => {
    const { store, route } = make();
    route(thought("a", "x"), start("m1"), end("m1", "end_turn"), thought("a", " late"));
    assert.equal(store.status.isStreaming, false);
    route(start("m2"), thought("a", " later"));
    assert.deepEqual(store.items[0], { type: "thought", message: { id: "a", role: "agent", text: "x" } });
    route(thought("b", "1"), call("t1"), thought("b", "2"), end("m2", "end_turn"));
    assert.equal(store.items.find(({ message }) => message?.id === "b").message.text, "12", "one of the turn goes on");
    route(thought("c", "1"), call("t2"));
    store.restore({ items: store.items.filter(({ message }) => message?.id === "c") }, {});
    route(start("m3"), thought("c", "2"));
    assert.deepEqual(store.items[0].message, { id: "c", role: "agent", text: "1" }, "nor in a conversation that was loaded meanwhile");
});

test("a messageEnd that names a thought does not send it twice", () => {
    const { store, route, entryTypes } = make();
    route(thought("a", "x"), end("a", "end_turn"));
    assert.deepEqual([entryTypes(), store.status.isStreaming], [["thought a"], false]);
});

test("a tool call changes in place and is sent again after its end", () => {
    const { store, route, entries } = make();
    route(call("t1", { rawInput: "{}" }), update("t1", { status: "in_progress" }));
    assert.equal(entries.length, 0);
    route(update("t1", { status: "completed" }), update("t1", { contentText: "done" }), update("unknown", { status: "failed" }));
    assert.deepEqual(store.items, [{
        type: "toolCall", toolCall: { id: "t1", title: "Read", kind: "read", status: "completed", contentText: "done", rawInput: "{}" },
    }]);
    assert.deepEqual(entries.map(({ data }) => data.toolCall.contentText), ["", "done"]);
});

test("permission requests wait in line until answered, resolved elsewhere, or the turn ends", async () => {
    const { store, route, events } = make();
    const transport = new TestTransport();
    store.attach(transport);
    const ids = () => store.status.pendingPermissions.map(({ id }) => id);
    route(request("p1"), request("p2"), request("p3"));
    assert.deepEqual(events, ["toolApprovalRequested", "toolApprovalRequested", "toolApprovalRequested"]);
    store.respondToPermission("p1", "yes");
    assert.deepEqual(ids(), ["p2", "p3"]);
    assert.deepEqual(transport.commands, ["permissionResponse"]);
    route({ event: "permissionResolved", requestID: "p2" }, { event: "permissionResolved", requestID: "unknown" });
    assert.deepEqual(ids(), ["p3"]);
    route(end("m1"));
    assert.deepEqual(ids(), ["p3"], "only the message is over");
    route(end("m1", "end_turn"));
    assert.deepEqual(ids(), []);
});

test("a turn is awaited from the message until its end or an error", () => {
    const { store, route } = make();
    store.attach(new TestTransport());
    const flags = () => [store.status.awaitingReply, store.status.isStreaming];
    store.send("hi");
    assert.deepEqual(flags(), [true, false]);
    route(start("u", "local"));
    assert.deepEqual(flags(), [true, false]);
    route(start("m1"));
    assert.deepEqual(flags(), [true, true]);
    route(end("m1", "end_turn"));
    assert.deepEqual(flags(), [false, false]);
    store.send("hi");
    route({ event: "error", message: "no server", recoverable: true });
    assert.deepEqual(flags(), [false, false]);
});

test("hidden surfaces add nothing, but a hidden tool call still ends a thought", () => {
    const hidden = make({ properties: { surfaces: { thoughts: "hidden", toolCalls: "hidden", plan: "hidden" } } });
    hidden.route(thought("th", "x"), call("t1"), update("t1", { status: "completed" }), { event: "plan", plan: [{ id: 0, content: "a", status: "pending" }] });
    assert.deepEqual([hidden.store.items, hidden.store.status.plan, hidden.entries], [[], [], []]);
    const { route, entryTypes } = make({ properties: { surfaces: { toolCalls: "hidden" } } });
    route(thought("th", "x"), call("t1", { status: "completed" }));
    assert.deepEqual(entryTypes(), ["thought th"]);
});

test("the values beside the transcript are replaced whole, and a new mode is found by its category or id", () => {
    const { store, route } = make();
    const options = (id, category) => [{ id: "model", name: "Model", currentValue: "a", options: [] }, { id, category, name: "Mode", currentValue: "build", options: [] }];
    const commands = (...names) => ({ event: "commandsAvailable", commands: names.map((name) => ({ name, description: "" })) });
    route(commands("a", "b"), commands("c"), { event: "currentModeChanged", modeID: "plan" });
    assert.deepEqual(store.status.availableCommands.map(({ name }) => name), ["c"]);
    for (const [id, category] of [["mode", undefined], ["x", "mode"]]) {
        route({ event: "sessionReady", sessionID: "s", configOptions: options(id, category) });
        const before = store.status.configOptions;
        route({ event: "currentModeChanged", modeID: "plan" });
        assert.deepEqual(store.status.configOptions.map(({ currentValue }) => currentValue), ["a", "plan"]);
        assert.equal(before[1].currentValue, "build", "not changed in place");
    }
});

test("a transient notice is shown once in a row, and not sent to the host", () => {
    const { route, texts, entryTypes } = make();
    const transient = { event: "transientSystem", text: "whole" };
    route(transient, transient, { event: "system", text: "saved" }, transient);
    assert.deepEqual(texts(), ["whole", "saved", "whole"]);
    assert.deepEqual(entryTypes(), ["system system-2"]);
});

// MARK: - The view

test("each change of the items and of the status is told once, after it happened", () => {
    const { store, route } = make();
    const told = [];
    const unsubscribe = store.subscribe((change) => told.push([change.kind, change.index ?? change.name, store.items.length]));
    route(start("m1"));
    const before = store.items[0];
    route(end("m1", "end_turn"), end("m1", "end_turn"));
    assert.deepEqual(told, [["added", 0, 1], ["status", "isStreaming", 1], ["updated", 0, 1], ["status", "isStreaming", 1], ["updated", 0, 1]]);
    assert.notEqual(store.items[0], before);
    assert.equal(before.message.isStreaming, true, "an item is not changed in place");
    unsubscribe();
    route(start("m2"));
    assert.equal(told.length, 5);
});

test("the changes are enough to follow the items", () => {
    const { store, route, scheduler } = make();
    const rows = [];
    store.subscribe(({ kind, index, count }) => {
        if (kind === "added") rows.splice(index, 0, ...store.items.slice(index, index + count));
        if (kind === "updated") rows[index] = store.items[index];
    });
    store.send("hi");
    route(thought("th", "x"), call("t1"), update("t1", { status: "completed" }), start("m1"), delta("m1", "a"));
    scheduler.advance(50);
    route(delta("m1", "b"), end("m1", "end_turn"));
    assert.equal(rows.length, 4);
    rows.forEach((row, index) => assert.equal(row, store.items[index]));
});

test("a listener that throws stops neither the store nor the others", () => {
    const { store, route, changes, logger } = make();
    store.subscribe(() => { throw new Error("view"); });
    const others = [];
    store.subscribe((change) => others.push(change));
    route(start("m1"), end("m1"));
    assert.deepEqual(others, changes);
    assert.ok(logger.messages.some(({ level, message }) => level === "error" && /view/.test(message)));
});

// MARK: - The host

test("an entry has sorted keys, a number without gaps, and an id where there is one", () => {
    const json = [];
    const chat = make();
    chat.onEvent = (event) => event.json && json.push(event.json);
    chat.store.send("a/b");
    chat.route(
        { event: "usage", usage: { used: 1, size: 2 } }, call("t", { status: "failed", diff: { path: "p", newText: "n", oldText: "o" } }),
        { event: "resumeCheckpoint", sessionID: "s", afterSeq: 7 },
    );
    assert.deepEqual(json, [
        '{"data":{"message":{"id":"user-1","role":"local","text":"a/b","timestamp":"2026-07-10T15:00:00Z"},"type":"message"},"id":"user-1","sequence":1,"type":"message"}',
        '{"data":{"size":2,"used":1},"sequence":2,"type":"usage"}',
        '{"data":{"toolCall":{"contentText":"","diff":{"newText":"n","oldText":"o","path":"p"},"id":"t","kind":"read","status":"failed",'
            + '"title":"Read"},"type":"toolCall"},"id":"t","sequence":3,"type":"toolCall"}',
        '{"afterSeq":7,"sessionId":"s"}',
    ]);
});

test("a host that does not save gets no entry and no checkpoint", () => {
    const { store, route, events } = make({ emitsEntryEvents: false });
    store.send("a");
    route({ event: "system", text: "x" }, { event: "resumeCheckpoint", sessionID: "s", afterSeq: 1 });
    assert.deepEqual(events, ["send", "messageFinalized"]);
});

test("a host that throws does not break the store", () => {
    const chat = make();
    chat.onEvent = () => { throw new Error("host"); };
    const transport = new TestTransport();
    chat.store.attach(transport);
    chat.store.send("hi");
    chat.route(thought("th", "x"), start("m1"), delta("m1", "a"), end("m1", "end_turn"));
    assert.deepEqual(transport.commands, ["prompt hi"]);
    assert.deepEqual(chat.texts(), ["hi", "x", "a"]);
    assert.equal(chat.store.status.isStreaming, false);
    assert.deepEqual(chat.entries.map(({ sequence }) => sequence), [1, 2, 3]);
});

// MARK: - The transport

test("the agent script runs from the message to the end of its turn", async () => {
    const { store, onNext, entryTypes, scheduler } = make();
    onNext("toolApprovalRequested", () => store.respondToPermission("agent-1-permission", "allow-once"));
    store.attach(new LocalChatTransport({ settings: { reply: "agentic", chunkMs: 0 } }));
    store.send("tweak it");
    await settled();
    assert.deepEqual(store.items.map(({ type }) => type), ["message", "thought", "toolCall", "toolCall", "message"]);
    assert.deepEqual([store.status.isStreaming, store.status.awaitingReply, store.status.usage.used], [false, false, 2350]);
    assert.deepEqual(entryTypes().filter((name) => !name.startsWith("plan") && !name.startsWith("usage")), [
        "message user-1", "thought agent-1-thought", "toolCall agent-1-tool-search", "toolCall agent-1-tool-edit", "message agent-1",
    ]);
    store.close();
    assert.deepEqual(scheduler.waiting, []);
});

test("a new transport is given the messages and every id", () => {
    const { store, route } = make();
    store.send("hi");
    route(thought("th", "x"), start("m1"), delta("m1", "yes"), end("m1", "end_turn"));
    const transport = new TestTransport();
    store.attach(transport);
    assert.deepEqual([transport.primed, transport.reserved], [[["hi", "yes"]], [["user-1", "th", "m1"]]]);
    assert.equal(store.status.isConfigured, true);
});

test("after a turn that did not end well the agent is told again, before the next message", () => {
    for (const [reason, times] of [["cancelled", 2], ["error", 2], ["end_turn", 1]]) {
        const { store, route } = make();
        const transport = new TestTransport();
        store.attach(transport);
        store.send("a");
        route(start("m1"), delta("m1", "half"), end("m1", reason));
        assert.equal(store.status.contextState, times === 2 ? "pending" : "synced");
        store.send("b");
        store.send("c");
        assert.deepEqual(transport.primed.slice(1), times === 2 ? [["a", "half"]] : []);
        assert.equal(store.status.contextState, "synced");
    }
});

test("a switch in the middle of an answer keeps and saves what there is, in order, and the new agent knows it", async () => {
    const { store, route, entryTypes, texts, scheduler, events } = make();
    const [first, second] = [new TestTransport(), new TestTransport()];
    store.attach(first);
    store.send("hi");
    route({ event: "usage", usage: { used: 1, size: 2 } }, call("t1"), thought("th", "hm"), start("m1"), delta("m1", "par"), call("t2", { contentText: "own" }), request("p"));
    scheduler.advance(50);
    route(delta("m1", "tial"));
    events.length = 0;
    store.replaceTransport(second);
    assert.deepEqual(texts(), ["hi", "failed", "hm", "partial", "failed"]);
    assert.deepEqual(store.items.filter(({ toolCall }) => toolCall).map(({ toolCall }) => toolCall.contentText),
        ["The conversation was handed to another agent before this finished.", "own"]);
    assert.deepEqual(entryTypes().slice(2), ["thought th", "toolCall t1", "message m1", "toolCall t2"]);
    assert.deepEqual(events, ["entry", "entry", "messageFinalized", "entry"]);
    const { isStreaming, awaitingReply, pendingPermissions, usage } = store.status;
    assert.deepEqual([isStreaming, awaitingReply, pendingPermissions, usage], [false, false, [], undefined]);
    assert.deepEqual([second.primed, first.isStopped, scheduler.waiting], [[["hi", "partial"]], true, []]);
    first.emit(delta("m1", " late"));
    await settled();
    assert.deepEqual(texts()[3], "partial");
});

test("a switch between turns saves nothing again", () => {
    const { store, route, entries } = make();
    store.attach(new TestTransport());
    route(start("m1"), end("m1", "end_turn"), call("t", { status: "completed" }));
    entries.length = 0;
    store.replaceTransport(new TestTransport());
    assert.deepEqual(entries, []);
});

test("close ends the turn and every timer, and the transcript can go on", () => {
    const { store, route, texts, scheduler } = make();
    const [first, second] = [new TestTransport(), new TestTransport()];
    store.attach(first);
    store.send("hi");
    route(delta("m1", "par"));
    store.close();
    store.close();
    assert.deepEqual([texts(), first.isStopped, scheduler.waiting, store.status.awaitingReply], [["hi", "par"], true, [], false]);
    store.attach(second);
    assert.deepEqual(second.primed, [["hi", "par"]]);
    route(delta("m2", "new"));
    scheduler.advance(50);
    assert.deepEqual(texts(), ["hi", "par", "new"], "text flows again");
});

// MARK: - A host that acts from inside what it is told

test("a switch from inside the entry of a thought ends the handler that closed it", () => {
    for (const next of [start("m1"), call("t1"), request("p1"), end("m0", "cancelled")]) {
        for (const action of ["replaceTransport", "close"]) {
            const { store, route, onNext, texts, entryTypes } = make();
            store.attach(new TestTransport());
            route(delta("m0", "a"), thought("th", "x"));
            onNext("entry", () => store[action](new TestTransport()));
            route(next);
            assert.deepEqual(texts(), ["a", "x"], next.event);
            assert.deepEqual(entryTypes(), ["thought th", "message m0"], next.event);
            const { isStreaming, pendingPermissions, contextState } = store.status;
            assert.deepEqual([isStreaming, pendingPermissions, contextState], [false, [], "synced"], next.event);
        }
    }
});

test("a switch from inside the entry of the message that ends a turn leaves the new session alone", () => {
    const { store, route, onNext, entryTypes } = make();
    store.attach(new TestTransport());
    route(delta("m1", "a"));
    onNext("entry", () => {
        store.replaceTransport(new TestTransport());
        store.send("next");
    });
    route(end("m1", "cancelled"));
    assert.deepEqual(entryTypes(), ["message m1", "message user-1"]);
    assert.deepEqual([store.status.contextState, store.status.awaitingReply], ["synced", true]);
});

test("when the host switches again from inside a switch, the later transport counts and the other never starts", () => {
    const { store, route, onNext, entryTypes } = make();
    const [first, second, third] = [new TestTransport(), new TestTransport(), new TestTransport()];
    store.attach(first);
    route(call("t1"), delta("m1", "a"), call("t2"));
    onNext("entry", () => {
        store.replaceTransport(third);
        store.send("next");
    });
    store.replaceTransport(second);
    assert.deepEqual(entryTypes(), ["toolCall t1", "message m1", "toolCall t2", "message user-1"]);
    assert.deepEqual([first.isStopped, second.emit, second.primed, third.primed], [true, undefined, [], [["a"]]]);
    assert.deepEqual([third.commands, store.status.awaitingReply], [["prompt next"], true]);
});

test("messages sent from inside a switch go to the new transport, in order and as prompts only", () => {
    const { store, route, onNext, texts } = make();
    const [first, second] = [new TestTransport(), new TestTransport()];
    store.attach(first);
    route(call("t1"), delta("m1", "a"));
    onNext("entry", () => {
        store.send("one");
        onNext("messageFinalized", () => store.send("two"));
    });
    store.replaceTransport(second);
    assert.deepEqual([first.commands, second.primed, second.commands], [[], [["a"]], ["prompt one", "prompt two"]]);
    assert.deepEqual([texts(), store.status.awaitingReply], [["failed", "a", "one", "two"], true]);
    route(delta("m2", "b"), end("m2"));
    assert.equal(store.status.contextState, "synced");
    const third = new TestTransport();
    store.replaceTransport(third);
    assert.deepEqual([third.primed, third.commands], [[["a", "one", "two", "b"]], []], "they are history from then on");
});

test("a message sent from inside a switch follows a further switch, and fails when the chat is closed there", () => {
    for (const action of ["replaceTransport", "close"]) {
        const { store, route, onNext } = make();
        const [first, second, third] = [new TestTransport("readReceipts"), new TestTransport(), new TestTransport()];
        store.attach(first);
        route(call("t1"), call("t2"));
        onNext("entry", () => {
            store.send("question");
            onNext("entry", () => store[action](third));
        });
        store.replaceTransport(second);
        const { status } = store.items[2].message;
        if (action === "close") {
            assert.deepEqual([first.commands, second.commands, status, store.status.awaitingReply], [[], [], "failed", false]);
        } else {
            assert.deepEqual([first.commands, second.commands, third.commands, status], [[], [], ["prompt question"], undefined]);
        }
    }
});

test("a message for a transport that reports its status loses it when it goes to one that does not", () => {
    for (const capabilities of [[], ["messageIdentity"], ["messageIdentity", "readReceipts"]]) {
        const { store, route, onNext, entries } = make();
        const [first, second] = [new TestTransport("readReceipts"), new TestTransport(...capabilities)];
        store.attach(first);
        route(call("t1"));
        onNext("entry", () => store.send("question"));
        store.replaceTransport(second);
        assert.equal(second.commands.length, 1);
        const saved = entries.filter(({ type }) => type === "message").map(({ data, updated }) => [data.message.status, updated === true]);
        if (capabilities.includes("readReceipts")) {
            assert.deepEqual([store.items[1].message.status, saved], ["sending", [["sending", false]]]);
        } else {
            assert.deepEqual([store.items[1].message.status, saved], [undefined, [["sending", false], [undefined, true]]]);
        }
    }
});

test("a status that the new transport has set meanwhile stays", () => {
    const { store, route, onNext } = make();
    const second = new TestTransport("messageIdentity");
    second.send = () => route({ event: "messageStatusChanged", itemID: "user-1", status: "sent" });
    store.attach(new TestTransport("readReceipts"));
    route(call("t1"));
    onNext("entry", () => store.send("question"));
    store.replaceTransport(second);
    assert.equal(store.items[1].message.status, "sent");
});

test("a message sent from inside a close fails, and goes to no transport later", () => {
    const { store, route, onNext, entries } = make();
    const [first, second] = [new TestTransport("readReceipts"), new TestTransport("readReceipts")];
    store.attach(first);
    route(call("t1"));
    onNext("entry", () => store.send("question"));
    store.close();
    assert.deepEqual([first.commands, store.items[1].message.status, entries.at(-1).updated], [[], "failed", true]);
    store.attach(second);
    assert.deepEqual([second.primed, second.commands, store.status.awaitingReply], [[["question"]], [], false]);
});

test("a chat closed from inside a switch stays closed, and so does one that is switched from inside its close", () => {
    for (const [outer, inner] of [["replaceTransport", "close"], ["close", "replaceTransport"]]) {
        const { store, route, onNext } = make();
        const transports = [new TestTransport(), new TestTransport(), new TestTransport()];
        store.attach(transports[0]);
        route(delta("m1", "a"));
        onNext("entry", () => {
            store[inner](transports[1]);
            store.send("next");
        });
        store[outer](transports[2]);
        assert.ok(transports.every(({ emit, isStopped }) => !emit || isStopped), outer);
        store.send("nobody");
        assert.ok(transports.every(({ commands }) => !commands.includes("prompt nobody")), outer);
        assert.equal(store.status.isStreaming, false);
    }
});

test("a host that switches at every entry of a switch comes to an end", () => {
    const chat = make();
    chat.store.attach(new TestTransport());
    for (let i = 0; i < 50; i += 1) chat.route(call(`t${i}`));
    let last;
    chat.onEvent = () => {
        last = new TestTransport();
        chat.store.replaceTransport(last);
    };
    chat.store.replaceTransport(new TestTransport());
    assert.equal(chat.entries.length, 50);
    chat.onEvent = undefined;
    chat.store.send("hi");
    assert.deepEqual(last.commands, ["prompt hi"]);
});

test("a switch from inside a sent message gives it to the new agent once, as the prompt", () => {
    for (const moment of ["send", "messageFinalized", "entry"]) {
        const { store, onNext } = make();
        const [first, second] = [new TestTransport(), new TestTransport()];
        store.attach(first);
        store.send("before");
        onNext(moment, () => store.replaceTransport(second));
        store.send("question");
        assert.deepEqual([first.commands, second.primed, second.commands], [["prompt before"], [["before"]], ["prompt question"]], moment);
        assert.deepEqual([store.status.awaitingReply, store.status.contextState], [true, "synced"]);
        const third = new TestTransport();
        store.replaceTransport(third);
        assert.deepEqual(third.primed, [["before", "question"]], "from now on it is history like any other");
    }
});

test("only the message being sent is left out: not an older one with its text, nor another one with its id", () => {
    const { store, route, onNext } = make();
    const second = new TestTransport();
    store.attach(new TestTransport());
    store.send("same");
    route(delta("user-2", "other"), end("user-2"));
    onNext("entry", () => store.replaceTransport(second));
    store.send("same");
    assert.equal(store.items[2].message.id, "user-2");
    assert.deepEqual([second.primed, second.commands], [[["same", "other"]], ["prompt same"]]);
});

test("a message sent from inside another message: a switch there gives both as prompts", () => {
    const { store, onNext } = make();
    const second = new TestTransport();
    store.attach(new TestTransport());
    onNext("entry", () => {
        onNext("entry", () => store.replaceTransport(second));
        store.send("inner");
    });
    store.send("outer");
    assert.deepEqual([second.primed, second.commands], [[[]], ["prompt inner", "prompt outer"]]);
});

test("a chat closed from inside a sent message waits for nobody", () => {
    const { store, onNext } = make();
    const [first, second] = [new TestTransport(), new TestTransport()];
    store.attach(first);
    onNext("entry", () => store.close());
    store.send("question");
    assert.equal(store.status.awaitingReply, false);
    store.attach(second);
    assert.deepEqual([first.commands, second.primed, second.commands], [[], [["question"]], []]);
    onNext("entry", () => { store.close(); store.attach(first); });
    store.send("again");
    assert.deepEqual([first.primed.at(-1), first.commands], [["question"], ["prompt again"]]);
});

test("without a transport a message waits for nobody: before the first, after a close, and after one inside a switch", () => {
    const { store, route, onNext } = make();
    store.send("alone");
    assert.equal(store.status.awaitingReply, false);
    const [first, second] = [new TestTransport(), new TestTransport()];
    store.attach(first);
    store.close();
    store.send("after");
    store.attach(second);
    assert.deepEqual([store.status.awaitingReply, second.primed, second.commands], [false, [["alone", "after"]], []]);
    route(delta("m1", "a"));
    onNext("entry", () => {
        store.close();
        store.send("inside");
    });
    store.replaceTransport(new TestTransport());
    assert.equal(store.status.awaitingReply, false);
});

test("an attach in the middle of a turn is a switch", () => {
    const { store, route } = make();
    const [first, second] = [new TestTransport(), new TestTransport()];
    store.attach(first);
    store.send("question");
    route(delta("m1", "half"));
    store.attach(second);
    assert.deepEqual([store.status.awaitingReply, store.status.isStreaming], [false, false]);
    assert.deepEqual(second.primed, [["question", "half"]]);
});

test("after a close the composer waits for a transport, and what the last one offered is gone", () => {
    const { store, route } = make();
    store.attach(new TestTransport());
    route({ event: "commandsAvailable", commands: [{ name: "test", description: "" }] });
    store.close();
    assert.equal(store.status.isConfigured, false);
    store.attach(new TestTransport());
    assert.deepEqual([store.status.isConfigured, store.status.availableCommands], [true, []]);
});

test("a switch from inside the stop event does not cancel the new session", () => {
    const { store, onNext } = make();
    const [first, second] = [new TestTransport(), new TestTransport()];
    store.attach(first);
    store.stop();
    onNext("stop", () => store.replaceTransport(second));
    store.stop();
    assert.deepEqual([first.commands, second.commands], [["cancel"], []]);
});
