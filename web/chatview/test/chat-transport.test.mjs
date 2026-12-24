// Tests for what is between the web's chat and its other end (src: ChatTransport.js,
// ChatTransportRegistry.js, LocalChatTransport.js, ChatScheduler.js, and the events of ChatModel.js), those of ChatView's
// Swift tests among them.

import { test } from "node:test";
import assert from "node:assert/strict";
import { readFileSync, readdirSync } from "node:fs";
import { makeLogger } from "./dom-stub.mjs";
import { TestScheduler } from "./chat-scheduler.mjs";
import { decodeEvent } from "../src/ChatModel.js";
import { ChatScheduler } from "../src/ChatScheduler.js";
import { ChatTransport, TransportSession } from "../src/ChatTransport.js";
import { ChatTransportRegistry } from "../src/ChatTransportRegistry.js";
import { LocalP2PTransport } from "../src/LocalP2PTransport.js";
import { LocalChatTransport, replyText, sampleImage, streamingChunks } from "../src/LocalChatTransport.js";

// Lets the microtasks run: events are delivered in one.
const settled = () => new Promise((resolve) => setImmediate(resolve));

// MARK: - Events

test("every event of the fixtures is read whole", () => {
    const folder = new URL("../../../Fixtures/", import.meta.url);
    const names = new Set();
    for (const name of readdirSync(folder).filter((name) => name.endsWith(".events.jsonl"))) {
        for (const line of readFileSync(new URL(name, folder), "utf8").trim().split("\n")) {
            const event = decodeEvent(line);
            assert.deepEqual(event, JSON.parse(line), `${name}: ${line}`);
            names.add(event.event);
        }
    }
    assert.ok(names.size >= 25, `${names.size}`);
});

test("the events the fixtures do not have", () => {
    const configOptions = [{ id: "mode", name: "Mode", currentValue: "a", options: [{ value: "a", name: "A" }] }];
    for (const event of [
        { event: "sessionReady", sessionID: "s", configOptions }, { event: "configOptionsChanged", configOptions },
        { event: "sessionInfo", sessionInfo: { sessionId: "s", agentPid: 5, canLoadSession: true, canPrime: false, resumed: false } },
        { event: "sessionEvent", sessionEvent: { id: "e", kind: "started" } }, { event: "currentModeChanged", modeID: "plan" },
        { event: "commandsAvailable", commands: [{ name: "test", description: "" }] }, { event: "permissionResolved", requestID: "p" },
        { event: "transientSystem", text: "t" }, { event: "resumeCheckpoint", sessionID: "s", afterSeq: 7 },
    ]) assert.deepEqual(decodeEvent({ ...event, unknown: 1 }), event);
});

test("what is no event is refused", () => {
    for (const value of [null, "x", {}, { event: "constructor" }, { event: "messageStart", itemID: "a" }, { event: "messageStart", itemID: "a", role: "robot" },
        { event: "plan", plan: [{ id: "0", content: "", status: "pending" }] }, { event: "toolCallUpdate", update: { id: "t", status: "done" } },
        { event: "historyPage", items: [{ type: "later" }], hasMore: false }]) assert.equal(decodeEvent(value), null, JSON.stringify(value));
});

test("a piece of a stream may end within an emoji", () => {
    assert.equal(decodeEvent({ event: "messageDelta", itemID: "a", text: "\uD83D" }).text, "\uD83D");
});

// MARK: - A session

class TestTransport extends ChatTransport {
    calls = [];
    start(emit) { this.emit = emit; this.calls.push("start"); }
    send(command) { this.calls.push(command.command); }
    stop() { this.calls.push("stop"); }
}

function open(transport, onEvent = () => {}) {
    const logger = makeLogger();
    const events = [];
    const session = new TransportSession(transport, (event) => { events.push(event); onEvent(event, session); }, logger);
    return { session, events, logger, texts: () => events.map((event) => event.text ?? event.message) };
}
const notice = (text) => ({ event: "system", text });

test("events come in order, and never inside a call to the transport", async () => {
    class Eager extends TestTransport {
        start(emit) { super.start(emit); emit(notice("1")); emit(notice("2")); }
        send() { this.emit(notice("3")); }
    }
    const { session, texts } = open(new Eager());
    session.start();
    session.send({ command: "cancel" });
    assert.deepEqual(texts(), []);
    await settled();
    assert.deepEqual(texts(), ["1", "2", "3"]);
});

test("an event sent while another is handled waits for its turn", async () => {
    const transport = new TestTransport();
    const order = [];
    const { session } = open(transport, ({ text }) => {
        order.push(`${text} begins`);
        if (text === "1") transport.emit(notice("3"));
        order.push(`${text} ends`);
    });
    session.start();
    transport.emit(notice("1"));
    transport.emit(notice("2"));
    await settled();
    assert.deepEqual(order, ["1 begins", "1 ends", "2 begins", "2 ends", "3 begins", "3 ends"]);
    transport.emit(notice("4"));
    await settled();
    assert.equal(order.at(-1), "4 ends");
});

test("no event of a stopped session arrives, whether it waited or came late", async () => {
    const transport = new TestTransport();
    const { session, texts } = open(transport);
    session.start();
    transport.emit(notice("waits"));
    session.stop();
    transport.emit(notice("late"));
    await settled();
    assert.deepEqual(texts(), []);
    session.start();
    session.send({ command: "prompt", text: "a" });
    session.stop();
    assert.deepEqual(transport.calls, ["start", "stop"]);
});

test("a handler that switches the transport gets no further event of the old one, only of the new", async () => {
    const [first, second] = [new TestTransport(), new TestTransport()];
    const routed = [];
    let current;
    const attach = (transport) => {
        current?.stop();
        current = new TransportSession(transport, (event) => {
            routed.push(event.text);
            if (event.text === "old 1") {
                attach(second);
                first.emit(notice("old, late"));
                second.emit(notice("new 1"));
            }
        }, makeLogger());
        current.start();
    };
    attach(first);
    first.emit(notice("old 1"));
    first.emit(notice("old 2"));
    await settled();
    assert.deepEqual(routed, ["old 1", "new 1"]);
});

test("an event is read when it is sent, and one that cannot be read is dropped with a warning", async () => {
    const transport = new TestTransport();
    const { session, events, logger } = open(transport);
    session.start();
    const event = notice("a");
    transport.emit(event);
    event.text = "changed";
    transport.emit({ event: "system", text: 5 });
    transport.emit(undefined);
    await settled();
    assert.deepEqual(events, [notice("a")]);
    assert.deepEqual(logger.messages.map(({ level }) => level), ["warning", "warning"]);
    assert.match(logger.messages[0].message, /"system"/);
});

test("a call that fails is shown as an error, but not after stop", async () => {
    class Failing extends TestTransport {
        start() { throw new Error("no server"); }
        async send() { await settled(); throw new Error("not sent"); }
        async stop() { throw new Error("not stopped"); }
    }
    const { session, events } = open(new Failing());
    await session.start();
    await session.send({ command: "prompt", text: "a" });
    await settled();
    assert.deepEqual(events, ["no server", "not sent"].map((message) => ({ event: "error", message, recoverable: true })));
    const late = session.send({ command: "prompt", text: "b" });
    await session.stop();
    await late;
    await settled();
    assert.equal(events.length, 2);
});

test("a handler that throws does not stop the events", async () => {
    const transport = new TestTransport();
    const { session, texts, logger } = open(transport, ({ text }) => {
        if (text === "1") throw new Error("host");
        if (text === "2") throw Symbol("no error");
    });
    session.start();
    transport.emit(notice("1"));
    transport.emit(notice("2"));
    transport.emit(notice("3"));
    await settled();
    transport.emit(notice("4"));
    await settled();
    assert.deepEqual(texts(), ["1", "2", "3", "4"]);
    assert.deepEqual(logger.messages.map(({ level }) => level), ["error", "error"]);
    assert.match(logger.messages[1].message, /Symbol\(no error\)/);
});

test("a thrown value that is no Error is shown as an error too", async () => {
    class Odd extends TestTransport {
        start() { throw Object.create(null); }
        send() { return Promise.reject(Symbol("lost")); }
        stop() { throw Symbol("stuck"); }
    }
    const { session, texts, logger } = open(new Odd());
    await session.start();
    await session.send({ command: "prompt", text: "a" });
    await settled();
    assert.deepEqual(texts(), ["[object Object]", "Symbol(lost)"]);
    await session.stop();
    assert.match(logger.messages.at(-1).message, /stop failed: Symbol\(stuck\)/);
});

test("a session starts its transport once, and primes and reserves through it", async () => {
    class Priming extends TestTransport {
        primeHistory(messages) { this.calls.push(`prime ${messages.length}`); throw new Error("no prime"); }
        async reserveIDs() { throw new Error("no ids"); }
    }
    const transport = new Priming();
    const { session, texts } = open(transport);
    session.primeHistory([{ id: "u1", role: "local", text: "a" }]);
    session.reserveIDs(["u1"]);
    session.start();
    session.start();
    await settled();
    assert.deepEqual(transport.calls, ["prime 1", "start"]);
    assert.deepEqual(texts(), ["no prime", "no ids"]);
    await session.stop();
    session.primeHistory([]);
    assert.deepEqual(transport.calls, ["prime 1", "start", "stop"]);
});

test("a transport has no capabilities unless it says so", () => {
    assert.deepEqual(open(new TestTransport()).session.capabilities, {});
    const paging = new (class extends ChatTransport { capabilities = { paging: true }; })();
    assert.deepEqual(open(paging).session.capabilities, { paging: true });
    const odd = new (class extends ChatTransport {
        capabilities = Object.assign(Object.create({ editing: true }), { typing: "yes", replies: true, other: true });
    })();
    assert.deepEqual(open(odd).session.capabilities, { replies: true });
    assert.deepEqual(open(new (class extends ChatTransport { capabilities = null; })()).session.capabilities, {});
});

// MARK: - The registry

test("a registered factory makes its transport, and the latest one counts", () => {
    const registry = new ChatTransportRegistry();
    registry.logger = makeLogger();
    const made = [];
    registry.register("mine", () => assert.fail("replaced"));
    registry.register("mine", (config) => { made.push(config); return new TestTransport(); });
    assert.ok(registry.isRegistered("mine"));
    assert.ok(registry.make("mine", { url: "x" }, makeLogger()) instanceof TestTransport);
    assert.deepEqual(made, [{ protocolName: "mine", settings: { url: "x" } }]);
    assert.deepEqual(registry.logger.messages.map(({ level }) => level), ["info"]);
});

test("a name nobody registered gives local, with a warning", () => {
    const logger = makeLogger();
    const registry = new ChatTransportRegistry();
    for (const name of ["acp", "constructor"]) assert.ok(registry.make(name, {}, logger) instanceof LocalChatTransport);
    assert.equal(logger.messages[0].level, "warning");
    assert.match(logger.messages[0].message, /^Chat transport 'acp' is not registered .*; using 'local'$/);
});

test("local is built in and cannot be replaced, and a name is not empty", () => {
    const registry = new ChatTransportRegistry();
    registry.logger = makeLogger();
    for (const name of ["local", "", undefined]) registry.register(name, () => new TestTransport());
    assert.equal(registry.logger.messages.length, 3);
    assert.ok(registry.isRegistered("local"));
    assert.ok(!registry.isRegistered(""));
    assert.ok(registry.make("local", {}, makeLogger()) instanceof LocalChatTransport);
});

test("a factory that throws makes none: the configuration is not complete yet", () => {
    const registry = new ChatTransportRegistry();
    const logger = makeLogger();
    registry.register("mine", () => { throw new Error("no url"); });
    registry.register("odd", () => { throw Symbol("no url"); });
    assert.equal(registry.make("mine", {}, logger), null);
    assert.equal(registry.make("odd", {}, logger), null);
    assert.deepEqual(logger.messages.map(({ level }) => level), ["verbose", "verbose"]);
});

test("a factory that returns no transport makes none, and says so", () => {
    const registry = new ChatTransportRegistry();
    const logger = makeLogger();
    registry.register("async", async () => new TestTransport());
    registry.register("nothing", () => {});
    assert.equal(registry.make("async", {}, logger), null);
    assert.equal(registry.make("nothing", {}, logger), null);
    assert.deepEqual(logger.messages.map(({ level }) => level), ["error", "error"]);
});

test("local without settings has the defaults", async () => {
    const registry = new ChatTransportRegistry();
    for (const settings of [undefined, null, "echo"]) {
        const transport = registry.make("local", settings, makeLogger());
        const { session, events } = open(transport);
        session.start();
        await settled();
        assert.deepEqual(events, [{ event: "sessionReady", sessionID: "local", configOptions: [] }]);
    }
});

// MARK: - The local transport

function local(settings, onEvent) {
    const scheduler = new TestScheduler();
    const transport = new LocalChatTransport({ settings }, scheduler);
    const opened = open(transport, onEvent);
    opened.session.start();
    const named = (name) => opened.events.filter(({ event }) => event === name);
    return {
        ...opened, transport, scheduler, named,
        prompt: (text) => opened.session.send({ command: "prompt", text }),
        reply: () => named("messageDelta").map(({ text }) => text).join(""),
        ends: () => named("messageEnd").map(({ stopReason }) => stopReason),
    };
}

test("a scripted transport can be stopped from inside any of its events", () => {
    const optionID = "allow-once";
    for (const [Transport, settings, ...commands] of [
        [LocalChatTransport, { chunkMs: 0 }, { command: "prompt", text: "an image" }],
        [LocalChatTransport, { chunkMs: 5 }, { command: "prompt", text: "an image" }],
        ...[0, 5].map((chunkMs) => [LocalChatTransport, { reply: "agentic", chunkMs },
            { command: "prompt", text: "x" }, { command: "permissionResponse", requestID: "agent-1-permission", optionID }]),
        [LocalP2PTransport, { scenario: "group", stepMs: 0 }, { command: "sendMessage", text: "x", localID: "user-1" }],
        [LocalP2PTransport, { stepMs: 5 }, { command: "sendMessage", text: "x", localID: "user-1" }, { command: "resendMessage", itemID: "x" }],
    ]) {
        let count = Infinity;
        for (let last = 1; last <= count; last += 1) {
            const scheduler = new TestScheduler();
            const transport = new Transport({ settings }, scheduler);
            let events = 0;
            transport.start(() => {
                events += 1;
                if (events !== last) return;
                transport.stop();
                scheduler.schedule = () => assert.fail("a timer of a transport that is stopped");
            });
            for (const command of commands) {
                transport.send(command);
                scheduler.advance(10_000);
            }
            if (events < last) count = last;
            assert.ok(events <= last, `${Transport.name} ${JSON.stringify(settings)}: ${events} events, stopped in ${last}`);
            if (events === last) assert.deepEqual(scheduler.waiting, []);
        }
        assert.ok(count > 8);
    }
});

test("echo streams the prompt again, a piece at a time", async () => {
    const { scheduler, prompt, events, reply, ends } = local({});
    prompt("hello there");
    await settled();
    assert.deepEqual(events, [{ event: "sessionReady", sessionID: "local", configOptions: [] }, { event: "messageStart", itemID: "agent-1", role: "agent" }]);
    scheduler.advance(45);
    await settled();
    assert.equal(reply(), "You ");
    scheduler.advance(44);
    await settled();
    assert.equal(reply(), "You ");
    scheduler.advance(1000);
    await settled();
    assert.equal(reply(), "You said: hello there");
    assert.deepEqual(ends(), ["end_turn"]);
    assert.deepEqual(scheduler.waiting, []);
});

test("without a pace the whole reply comes at once, and each turn has its own id", async () => {
    const { prompt, named } = local({ chunkMs: 0 });
    prompt("a");
    prompt("b");
    await settled();
    assert.deepEqual(named("messageEnd").map(({ itemID }) => itemID), ["agent-1", "agent-2"]);
});

test("a reply does not take an id the transcript has", async () => {
    const { session, prompt, named } = local({ chunkMs: 0 });
    session.reserveIDs(["agent-2", "agent-7-tool-edit", "agent-x", "my-agent-9", "u1"]);
    session.reserveIDs(["agent-3"]);
    prompt("a");
    await settled();
    assert.equal(named("messageStart")[0].itemID, "agent-8");
});

test("settings of the wrong type count as absent", async () => {
    const { scheduler, prompt, reply } = local({ reply: 5, echo: "no", chunkMs: "0" });
    prompt("a");
    assert.equal(scheduler.waiting.length, 1);
    scheduler.advance(1000);
    await settled();
    assert.equal(reply(), "You said: a");
});

test("without echo there is no reply", async () => {
    const { prompt, events } = local({ echo: false, chunkMs: 0 });
    prompt("a");
    await settled();
    assert.equal(events.length, 1);
});

test("a prompt for an image gets one after the reply", async () => {
    const { prompt, events } = local({ chunkMs: 0 });
    prompt("Show me an IMAGE");
    await settled();
    assert.deepEqual(events.at(-1), { event: "image", itemID: "agent-1-image", role: "agent", image: { ...sampleImage("agent-1") } });
    assert.deepEqual(sampleImage("a/b"), { url: "https://picsum.photos/seed/a-b/480/320", alt: "A sample image", pixelWidth: 480, pixelHeight: 320 });
});

test("cancel ends every reply where it is", async () => {
    const { session, scheduler, prompt, reply, ends, named } = local({});
    prompt("an image of a cat");
    prompt("an image of a dog");
    scheduler.advance(45);
    session.send({ command: "cancel" });
    await settled();
    assert.deepEqual(ends(), ["cancelled", "cancelled"]);
    assert.ok(reply().length < "You said: an image".length * 2);
    assert.deepEqual(named("image"), []);
    assert.deepEqual(scheduler.waiting, []);
});

// The transport is stopped by itself, past the session, which would drop a late event on its own.
test("stop leaves no timer and no event, in the middle of a reply and at a permission request", async () => {
    for (const style of ["echo", "agentic"]) {
        const { transport, scheduler, prompt, events } = local({ reply: style });
        prompt("a");
        prompt("b");
        scheduler.advance(style === "echo" ? 45 : 100_000);
        await settled();
        const count = events.length;
        transport.stop();
        assert.deepEqual(scheduler.waiting, [], style);
        transport.send({ command: "permissionResponse", requestID: "agent-1-permission", optionID: "allow-once" });
        scheduler.advance(100_000);
        await settled();
        assert.equal(events.length, count, style);
    }
});

test("a stopped local transport takes no command", () => {
    const transport = new LocalChatTransport({ settings: { reply: "agentic", chunkMs: 0 } });
    const events = [];
    transport.start((event) => events.push(event));
    transport.stop();
    const count = events.length;
    for (const command of [{ command: "prompt", text: "a" }, { command: "setConfigOption", optionID: "mode", value: "plan" }]) transport.send(command);
    assert.equal(events.length, count);
});

/** The scripted turn of an agent, with `answer` to its permission request, "cancel" to cancel there. */
async function agentTurn(answer) {
    const turn = local({ reply: "agentic", chunkMs: 0 }, (event, session) => {
        if (event.event !== "permissionRequest") return;
        session.send(answer === "cancel" ? { command: "cancel" } : { command: "permissionResponse", requestID: event.request.id, optionID: answer });
    });
    turn.prompt("please tweak the greeting");
    await settled();
    const statuses = {};
    for (const { toolCall } of turn.named("toolCall")) statuses[toolCall.id] = toolCall.status;
    for (const { update } of turn.named("toolCallUpdate")) statuses[update.id] = update.status;
    return { ...turn, statuses: Object.values(statuses) };
}

test("the agent's turn, allowed", async () => {
    const { named, statuses, reply, ends, texts } = await agentTurn("allow-once");
    assert.match(texts().join(""), /^The user asked: "please tweak the greeting"\. I should search/);
    assert.deepEqual(statuses, ["completed", "completed"]);
    assert.match(reply(), /applied the approved edit/);
    assert.deepEqual(named("plan").at(-1).plan.map(({ status }) => status), ["completed", "completed", "completed"]);
    assert.equal(named("usage")[0].usage.used, 2350);
    assert.deepEqual(ends(), ["end_turn"]);
});

test("the agent's turn, rejected and dismissed", async () => {
    for (const answer of ["reject-once", undefined]) {
        const { statuses, reply, ends } = await agentTurn(answer);
        assert.deepEqual(statuses, ["completed", "failed"]);
        assert.match(reply(), /did not apply/);
        assert.deepEqual(ends(), ["end_turn"]);
    }
});

test("the agent's turn, canceled at the permission request", async () => {
    const { statuses, reply, ends } = await agentTurn("cancel");
    assert.deepEqual(statuses, ["completed", "failed"]);
    assert.equal(reply(), "");
    assert.deepEqual(ends(), ["cancelled"]);
});

test("an answer to another request changes nothing", async () => {
    const { session, prompt, ends } = local({ reply: "agentic", chunkMs: 0 });
    prompt("a");
    session.send({ command: "permissionResponse", requestID: "agent-9-permission", optionID: "allow-once" });
    await settled();
    assert.deepEqual(ends(), []);
});

test("the agent offers commands and options, and confirms only an option there is", async () => {
    const { session, events, named } = local({ reply: "agentic", chunkMs: 0 });
    session.send({ command: "setConfigOption", optionID: "mode", value: "bogus" });
    session.send({ command: "setConfigOption", optionID: "mode", value: "plan" });
    await settled();
    assert.deepEqual(events.map(({ event }) => event), ["sessionReady", "commandsAvailable", "configOptionsChanged"]);
    assert.deepEqual(named("commandsAvailable")[0].commands.map(({ name }) => name), ["review", "test", "commit"]);
    const mode = (event) => event.configOptions.find(({ id }) => id === "mode").currentValue;
    assert.deepEqual([mode(events[0]), mode(events[2])], ["build", "plan"]);
});

// MARK: - What the script says

test("the pieces of a reply are the reply again", () => {
    const sample = replyText("markdown", "hi there");
    assert.ok(streamingChunks(sample).length > 10);
    assert.equal(streamingChunks(sample).join(""), sample);
    assert.deepEqual(streamingChunks("  a b\n\n  c "), ["  ", "a ", "b\n\n  ", "c "]);
    assert.deepEqual(streamingChunks(""), []);
});

test("the Markdown sample quotes the prompt as text", () => {
    const sample = replyText("markdown", "*a*\n[b](c)");
    for (const part of ["## ", "```", "| Feature", "\n- ", "> \\*a\\* \\[b\\]\\(c\\)\n"]) assert.ok(sample.includes(part), part);
    assert.ok(replyText("markdown", " \n").includes("> \\(empty message\\)\n"));
    assert.equal(replyText("echo", "ping"), "You said: ping");
});

// MARK: - The scheduler

test("the page's scheduler runs an action once, the latest of a key, and none that was canceled", async (context) => {
    context.mock.timers.enable({ apis: ["setTimeout"] });
    const scheduler = new ChatScheduler();
    const ran = [];
    scheduler.schedule("a", 10, () => ran.push("replaced"));
    scheduler.schedule("a", 20, () => ran.push("a"));
    scheduler.schedule("b", 10, () => ran.push("canceled"));
    scheduler.cancel("b");
    scheduler.cancel("none");
    context.mock.timers.tick(15);
    assert.deepEqual(ran, []);
    context.mock.timers.tick(100);
    assert.deepEqual(ran, ["a"]);
});
