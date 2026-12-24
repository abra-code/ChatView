// The acp-remote transport (src/transports/AcpRemoteTransport.js) against a scripted bridge on 127.0.0.1, and what it
// reads of the Agent Client Protocol (AcpRemoteWire.js). The connection has its own tests (acp-remote-link.test.mjs).

import test, { after, afterEach, beforeEach } from "node:test";
import assert from "node:assert/strict";
import { startServer, until } from "./acp-remote-server.mjs";
import { TestScheduler } from "./chat-scheduler.mjs";
import { makeLogger } from "./dom-stub.mjs";
import { AcpRemoteTransport } from "../src/transports/AcpRemoteTransport.js";
import * as wire from "../src/transports/AcpRemoteWire.js";
import { decodeEvent } from "../src/ChatModel.js";
import { transportRegistry } from "../src/ChatTransportRegistry.js";

const server = await startServer();
after(() => server.stop());
beforeEach(() => server.clear());

const options = { skip: typeof WebSocket === "undefined" && "Node has no WebSocket before version 22" };
const settled = async () => { for (let turn = 0; turn < 20; turn += 1) await new Promise(setImmediate); };
const page = { isShown: true, onShown: () => () => {} };
const MODE = { id: "mode", name: "Mode", type: "select", currentValue: "a", options: [{ value: "a", name: "A" }, { value: "b", name: "B" }] };

const transports = [];
afterEach(() => { for (const transport of transports.splice(0)) transport.stop(); });

/** A chat with a scripted bridge. `log` numbers what the bridge sends, as a session of the bridge does. */
function make(settings = {}) {
    const events = [];
    const scheduler = new TestScheduler();
    const logger = makeLogger();
    const config = { settings: { url: `ws://127.0.0.1:${server.port}/acp`, token: "token-0123456789", ...settings } };
    const transport = new AcpRemoteTransport(config, logger, scheduler, page);
    transports.push(transport);
    const chat = {
        transport, scheduler, logger, events, seq: 0,
        start: () => transport.start((event) => {
            assert.ok(decodeEvent(event), JSON.stringify(event));
            events.push(event);
        }),
        /** The events so far as short text, without those of the connection, and forgets them. */
        told: () => events.splice(0).filter(({ event }) => !["connectionStateChanged", "sessionReady", "sessionInfo"].includes(event)).map(short),
        send: (command, more) => transport.send({ command, ...more }),
        prompt: (text) => transport.send({ command: "prompt", text }),
        entry: (method, params) => {
            chat.seq += 1;
            return { method, params: { seq: chat.seq, sessionId: "s", ...params } };
        },
        update: (sessionUpdate, more) => chat.entry("session/update", { update: { sessionUpdate, ...more } }),
        say: (text) => chat.update("agent_message_chunk", { content: { type: "text", text } }),
        until: (name) => until(() => events.some(({ event }) => event === name), name),
        /** Sends, and waits until the last of it has been handled. */
        async tell(...messages) {
            chat.bridge.send(...messages, { id: "end", method: "end" });
            for (;;) {
                const message = await chat.bridge.next();
                if (message.id === "end") break;
                chat.unread.push(message);
            }
            await settled();
        },
        unread: [],
        /** The next message for the bridge, which has to have this method, or none for an answer. */
        async expect(method) {
            const message = chat.unread.shift() ?? await chat.bridge.next();
            assert.equal(message.method, method, JSON.stringify(message));
            return message;
        },
        /** Nothing has been sent to the bridge that a test has not looked at. */
        async quiet() {
            await chat.tell();
            assert.deepEqual(chat.unread, []);
        },
        async letIn() {
            chat.bridge = await server.client();
            chat.unread = [];
            const { id } = await chat.bridge.expect("initialize");
            chat.bridge.send({ id, result: { protocolVersion: 1, agentInfo: { name: "Agent", version: "2" },
                agentCapabilities: { loadSession: true } } });
        },
        async drop() {
            chat.bridge.drop();
            await until(() => events.findLast(({ state }) => state)?.state === "reconnecting", "the loss");
            chat.scheduler.advance(1_300); // past the second wait at its longest, and not to the limit of the handshake
        },
        /** Lets the chat come back. `replay` is all that the bridge has that the chat has not. */
        async back(activeTurn, replay = [], more = {}) {
            await chat.letIn();
            const { id, params } = await chat.expect("bridge/attach");
            chat.cursor = params.afterSeq;
            chat.bridge.send({ id, result: { sessionId: "s", state: "live", latestSeq: chat.seq, activeTurn, configOptions: [], ...more } },
                ...replay);
        },
        async promptArrives(turn, answers = true) {
            const { id, params } = await chat.expect("session/prompt");
            const entry = chat.entry("bridge/user_message", { turn, echoKey: params.echoKey, content: params.prompt });
            if (answers) await chat.tell({ id, result: { turn } }, entry);
            return entry;
        },
        ask: (key, id = 1) => ({ id: `ask-${key}-${id}`, method: "session/request_permission", params: {
            sessionId: "s", requestKey: key, toolCall: { toolCallId: "c", title: "Delete it?" },
            options: [{ optionId: "yes", name: "Allow", kind: "allow_once" }, { optionId: "no", name: "Reject", kind: "reject_once" }],
        } }),
    };
    return chat;
}

function short({ event, ...fields }) {
    switch (event) {
        case "messageStart": return `start ${fields.itemID} ${fields.role}`;
        case "messageDelta": return `text ${fields.itemID} ${fields.text}`;
        case "messageEnd": return `end ${fields.itemID.replace(/[0-9a-f]{32}/, "*")} ${fields.stopReason ?? "-"}`;
        case "thoughtDelta": return `thought ${fields.itemID} ${fields.text}`;
        case "error": return `error ${fields.message}`;
        case "system": return `system ${fields.text}`;
        case "resumeCheckpoint": return `checkpoint ${fields.sessionID} ${fields.afterSeq}`;
        case "permissionRequest": return `ask ${fields.request.id}`;
        case "permissionResolved": return `resolved ${fields.requestID}`;
        default: return event;
    }
}

/** A chat that has begun a session. */
async function begun(settings) {
    const chat = make(settings);
    const start = chat.start();
    await chat.letIn();
    const { id } = await chat.expect("session/new");
    chat.bridge.send({ id, result: { sessionId: "s", configOptions: [MODE] } });
    await start;
    return chat;
}

/** A chat whose first prompt has begun turn 1. */
async function inTurn() {
    const chat = await begun();
    chat.turn = chat.prompt("Hello");
    await chat.promptArrives(1);
    assert.deepEqual(chat.told(), []);
    return chat;
}

const CANCELLED = { outcome: { outcome: "cancelled" } };
const selected = (optionId) => ({ outcome: { outcome: "selected", optionId } });

// MARK: - The session

test("a new session is announced with its options and what the agent is", options, async () => {
    const chat = make({ cwd: "/work" });
    const start = chat.start();
    await chat.letIn();
    const { id, params } = await chat.expect("session/new");
    assert.deepEqual(params, { cwd: "/work" });
    chat.bridge.send({ id, result: { sessionId: "s", configOptions: [MODE] } }, chat.update("available_commands_update",
        { availableCommands: [{ name: "init" }] }));
    await start;
    const { type, ...mode } = MODE;
    assert.deepEqual(chat.events, [
        { event: "connectionStateChanged", state: "connecting" },
        { event: "sessionReady", sessionID: "s", configOptions: [mode] },
        { event: "sessionInfo", sessionInfo: { sessionId: "s", resumed: false, canLoadSession: true, canPrime: false, agentName: "Agent",
            agentVersion: "2", protocolVersion: 1 } },
        { event: "commandsAvailable", commands: [{ name: "init", description: "" }] },
        { event: "resumeCheckpoint", sessionID: "s", afterSeq: 1 },
        { event: "connectionStateChanged", state: "connected" },
    ], "what comes together with the session is told after it");
    assert.deepEqual(chat.transport.capabilities, { reportsConnectionState: true });
});

test("the latest session is a live one if there is one, and a new one when there is none", options, async () => {
    const session = (sessionId, state) => ({ sessionId, state });
    for (const [sessions, expected] of [[[session("a", "ended"), session("b", "live"), session("c", "live")], "b"], [[session("a", "ended"),
        session("b", "ended")], "a"], [[], null]]) {
        const chat = make({ session: "latest" });
        chat.start();
        await chat.letIn();
        const { id } = await chat.expect("bridge/sessions");
        chat.bridge.send({ id, result: { sessions } });
        const next = await chat.bridge.next();
        assert.deepEqual([next.method, next.params], expected ? ["bridge/attach", { sessionId: expected, afterSeq: 0 }] : ["session/new", {}]);
    }
});

test("a session that is named is read from the number the host has, or from its beginning", options, async () => {
    for (const [resumeAfterSeq, afterSeq] of [[7, 7], [undefined, 0], [-1, 0], ["7", 0]]) {
        const chat = make({ session: "s", resumeAfterSeq });
        chat.seq = 9;
        const start = chat.start();
        await chat.back(null);
        await start;
        assert.equal(chat.cursor, afterSeq);
        assert.equal(chat.logger.warningCount(), resumeAfterSeq === undefined || afterSeq === 7 ? 0 : 1);
    }
    assert.ok(make({ resumeAfterSeq: 7 }).logger.warned("ignoring resumeAfterSeq with session 'new'"));
});

test("a session with fewer entries than the number is read from its beginning", options, async () => {
    const chat = make({ session: "s", resumeAfterSeq: 50 });
    const start = chat.start();
    const entries = [chat.say("Hi"), chat.say(" there")];
    await chat.back(null, entries.slice(1)); // one that is written just then, and comes again in its place
    const { id, params } = await chat.expect("bridge/attach");
    assert.equal(params.afterSeq, 0);
    chat.bridge.send({ id, result: { sessionId: "s", state: "live", latestSeq: 2, activeTurn: null } }, ...entries);
    await start;
    await chat.until("resumeCheckpoint");
    assert.deepEqual(chat.told(), ["start acpr-m-1 agent", "text acpr-m-1 Hi", "text acpr-m-1  there", "checkpoint s 2"]);
});

test("a session that has ended is shown, and said once", options, async () => {
    const chat = make({ session: "s" });
    const start = chat.start();
    const replay = [chat.say("Hi"), chat.entry("bridge/turn_ended", { turn: 1, stopReason: "error" }), chat.entry("bridge/session_ended",
        { reason: "agent_exit" })];
    await chat.back(null, replay, { state: "ended", endedReason: "agent_exit" });
    await start;
    await until(() => chat.events.some(({ afterSeq }) => afterSeq === 3));
    assert.deepEqual(chat.told(), ["error The remote agent session has ended (agent_exit)", "start acpr-m-1 agent", "text acpr-m-1 Hi",
        "end acpr-m-1 error", "checkpoint s 2", "checkpoint s 3"]);
});

test("an option is shown when the agent has confirmed it", options, async () => {
    const chat = await begun();
    chat.told();
    const change = chat.send("setConfigOption", { optionID: "mode", value: "b" });
    const { id, params } = await chat.expect("session/set_config_option");
    assert.deepEqual(params, { sessionId: "s", configId: "mode", type: "select", value: "b" });
    assert.deepEqual(chat.events, []);
    chat.bridge.send({ id, result: { configOptions: [{ ...MODE, currentValue: "b" }] } });
    await change;
    assert.equal(chat.events[0].configOptions[0].currentValue, "b");
    const refused = chat.send("setConfigOption", { optionID: "mode", value: "c" });
    chat.bridge.send({ id: (await chat.expect("session/set_config_option")).id, error: { code: -32602, message: "no such value" } });
    await refused;
    assert.ok(chat.logger.warned("the option was not set: no such value"));
});

// MARK: - A turn

test("a turn as the chat sees it", options, async () => {
    const chat = await inTurn();
    const thought = (text) => chat.update("agent_thought_chunk", { content: { type: "text", text } });
    await chat.tell(thought("Hm"), thought("m"), chat.say(" "), chat.say("Hel"), chat.say("lo"), thought("so"), chat.say("More"),
        chat.update("tool_call", { toolCallId: "c", title: "T" }), chat.update("tool_call_update", { toolCallId: "c", status: "completed" }),
        chat.update("plan", { entries: [{ content: "One" }] }), chat.update("usage_update", { used: 5 }), chat.update("usage_update", {}),
        chat.update("current_mode_update", { currentModeId: "b" }), chat.say("Done"), chat.update("user_message_chunk",
            { content: { type: "text", text: "Me" } }),
        chat.update("other"), chat.entry("bridge/other"), { method: "session/update", params: { update: {} } },
        chat.entry("bridge/turn_ended", { turn: 1, stopReason: "end_turn" }));
    await chat.turn;
    assert.deepEqual(chat.told(), [
        "thought acpr-t-2 Hm", "thought acpr-t-2 m",
        "start acpr-m-5 agent", "text acpr-m-5 Hel", "text acpr-m-5 lo", "end acpr-m-5 -",
        "thought acpr-t-7 so", "start acpr-m-8 agent", "text acpr-m-8 More", "end acpr-m-8 -",
        "toolCall", "toolCallUpdate", "plan", "usage", "currentModeChanged",
        "start acpr-m-15 agent", "text acpr-m-15 Done", "end acpr-m-15 -", "start acpr-m-16 local", "text acpr-m-16 Me",
        "end acpr-m-16 end_turn", "checkpoint s 19",
    ]);
});

test("a turn without a message ends too, and what was seen is not told again", options, async () => {
    const chat = await inTurn();
    const end = chat.entry("bridge/turn_ended", { turn: 1 });
    await chat.tell(end, end);
    assert.deepEqual(chat.told(), ["end acpr-turn-2 end_turn", "checkpoint s 2"]);
});

test("what is written on another device is shown", options, async () => {
    const chat = await begun();
    chat.told();
    await chat.tell(chat.entry("bridge/user_message", { turn: 1, echoKey: "other", content: [{ type: "text", text: "From my phone" }] }));
    assert.deepEqual(chat.told(), ["start acpr-m-1 local", "text acpr-m-1 From my phone", "end acpr-m-1 -"]);
});

test("a prompt the bridge refuses is an error, without the token", options, async () => {
    const chat = await begun();
    chat.told();
    const turn = chat.prompt("Hello");
    chat.bridge.send({ id: (await chat.expect("session/prompt")).id, error: { code: -32002,
        message: "a turn is already in flight, token-0123456789" } });
    await turn;
    assert.deepEqual(chat.told(), ["error a turn is already in flight, ..."]);
    chat.send("cancel");
    await chat.quiet();
});

test("a new session does not use the ids of an older transcript", options, async () => {
    const chat = await begun();
    chat.told();
    chat.transport.reserveIDs(["acpr-m-1", "acpr-turn-3", "user-1"]);
    await chat.tell(chat.say("Hi"), chat.update("tool_call", { toolCallId: "c" }), chat.entry("bridge/turn_ended", { turn: 1 }), chat.say("There"));
    assert.deepEqual(chat.told().filter((text) => /^(start|end)/.test(text)), ["start acpr-m-1-s agent", "end acpr-m-1-s -",
        "end acpr-turn-3-s end_turn", "start acpr-m-4 agent"]);
    const known = make({ session: "s" });
    known.transport.reserveIDs(["acpr-m-1"]);
    const start = known.start();
    await known.back(null, [known.say("Hi")]);
    await start;
    await known.until("resumeCheckpoint");
    assert.equal(known.told()[0], "start acpr-m-1 agent", "in the same session it is the same message");
});

test("an id that the host adds later is reserved together with those of the transcript", options, async () => {
    const chat = await begun();
    chat.told();
    chat.transport.reserveIDs(["acpr-m-1"]);
    chat.transport.reserveIDs(["host-1"]); // as the store does for an item from the host
    await chat.tell(chat.say("Hi"));
    assert.deepEqual(chat.told(), ["start acpr-m-1-s agent", "text acpr-m-1-s Hi"]);
});

// MARK: - A lost connection

/** A chat with these ids in its transcript that takes up session "s", and the id it gives to entry 9. */
async function idOfNinth(ids, settings) {
    const chat = make({ session: "s", resumeAfterSeq: 8, ...settings });
    chat.transport.reserveIDs(ids);
    chat.seq = 8;
    const start = chat.start();
    await chat.back(null, [chat.say("Hi")]);
    await start;
    await chat.until("messageStart");
    return chat.events.find(({ event }) => event === "messageStart").itemID;
}

test("the ids go on as those of the session in the transcript do, also with another session before it", options, async () => {
    assert.equal(await idOfNinth(["acpr-m-1", "acpr-t-9"]), "acpr-m-9");
    assert.equal(await idOfNinth(["acpr-m-9", "acpr-m-1-s", "user-1"]), "acpr-m-9-s", "acpr-m-9 is from the other one");
    assert.equal(await idOfNinth(["acpr-m-9", "acpr-m-3-s", "acpr-m-1-s-r1"]), "acpr-m-9-s-r1");
    assert.equal(await idOfNinth(["acpr-m-9", "acpr-m-3-r1", "acpr-t-4-r1", "acpr-m-5-other"]), "acpr-m-9-r1");
    const chat = make();
    chat.transport.reserveIDs(["user-1", "acpr-t-2"]);
    const start = chat.start();
    await chat.letIn();
    chat.bridge.send({ id: (await chat.expect("session/new")).id, result: { sessionId: "s" } }, chat.say("Hi"));
    await start;
    assert.equal(chat.events.find(({ event }) => event === "messageStart").itemID, "acpr-m-1-s", "also where the other has none like it");
});

test("a session that has begun anew adds nothing to what is shown, and its turns and questions are new ones", options, async () => {
    const chat = await inTurn();
    await chat.tell(chat.say("Old"), chat.ask("perm-1"));
    await chat.drop();
    chat.send("permissionResponse", { requestID: "perm-1", optionID: "yes" }); // it waits for the connection
    chat.told();
    chat.seq = 0;
    await chat.back(1);
    const replay = [chat.entry("bridge/user_message", { turn: 1, echoKey: "other", content: [] }), chat.say("New")];
    const { id, params } = await chat.expect("bridge/attach");
    assert.deepEqual([chat.cursor, params.afterSeq], [2, 0]);
    chat.bridge.send({ id, result: { sessionId: "s", state: "live", latestSeq: 2, activeTurn: 1 } }, ...replay, chat.ask("perm-1"));
    await chat.until("permissionRequest");
    await chat.quiet();
    assert.deepEqual(chat.told(), ["end acpr-m-2 error", "resolved perm-1", "start acpr-m-2-r1 agent", "text acpr-m-2-r1 New", "ask perm-1"],
        "the old answer is not given to the new question");
    await chat.tell(chat.entry("bridge/turn_ended", { turn: 1 }));
    assert.deepEqual(chat.told(), ["end acpr-m-2-r1 end_turn", "checkpoint s 3"]);
});

test("a session that has begun anew keeps its new ids when the connection is lost before it is told", options, async () => {
    const chat = make({ session: "s", resumeAfterSeq: 5 });
    chat.transport.reserveIDs(["acpr-m-1"]);
    chat.start();
    await chat.letIn();
    chat.bridge.send({ id: (await chat.expect("bridge/attach")).id, result: { sessionId: "s", state: "live", latestSeq: 2, activeTurn: null } });
    assert.equal((await chat.expect("bridge/attach")).params.afterSeq, 0);
    await chat.drop();
    chat.told();
    await chat.back(null, [chat.say("Hi")]);
    await chat.until("messageStart");
    assert.deepEqual(chat.told().slice(0, 2), ["start acpr-m-1-r1 agent", "text acpr-m-1-r1 Hi"], "acpr-m-1 is from before");
});

test("a prompt and a Stop from before a session has begun anew", options, async () => {
    for (const arrives of [true, false]) {
        const chat = await begun();
        chat.prompt("First");
        await chat.promptArrives(1);
        await chat.tell(chat.entry("bridge/turn_ended", { turn: 1 }));
        chat.prompt("Second");
        const { params: { echoKey } } = await chat.expect("session/prompt");
        await chat.drop();
        chat.send("cancel");
        chat.told();
        chat.seq = 0;
        const replay = arrives ? [chat.entry("bridge/user_message", { turn: 1, echoKey, content: [] })] : [];
        await chat.back(null);
        const latestSeq = chat.seq;
        const { id } = await chat.expect("bridge/attach");
        chat.bridge.send({ id, result: { sessionId: "s", state: "live", latestSeq, activeTurn: arrives ? 1 : null } }, ...replay);
        if (arrives) await chat.expect("session/cancel");
        else await chat.until("messageEnd");
        await chat.quiet();
        assert.deepEqual(chat.told(), arrives ? [] : ["end acpr-prompt-* cancelled"]);
    }
});

/** Lets a chat that has seen more come back to a session that has begun anew. `make` returns what the bridge has of it. */
async function backAnew(chat, activeTurn, make = () => []) {
    chat.seq = 0;
    await chat.back(null);
    const entries = make();
    const { id } = await chat.expect("bridge/attach");
    chat.bridge.send({ id, result: { sessionId: "s", state: "live", latestSeq: entries.length, activeTurn } }, ...entries);
    await until(() => chat.events.at(-1)?.state === "connected");
}

test("turns and checkpoints count anew in a session that has begun anew", options, async () => {
    const chat = await begun();
    const hello = () => chat.update("available_commands_update", { availableCommands: [] });
    await chat.tell(hello(), chat.entry("bridge/turn_ended", { turn: 1 }), chat.say("Open"));
    await chat.drop();
    chat.told();
    await backAnew(chat, null, () => [hello(), hello()]);
    assert.deepEqual(chat.told(), ["end acpr-m-3 -", "commandsAvailable", "commandsAvailable", "checkpoint s 2"]);
    await chat.tell(chat.entry("bridge/user_message", { turn: 1, content: [] }));
    chat.send("cancel");
    await chat.expect("session/cancel");
});

test("a Stop for a turn from before is not sent for one with its number, and a prompt that was taken then is lost", options, async () => {
    const chat = await inTurn();
    await chat.drop();
    chat.send("cancel");
    await backAnew(chat, 1);
    await chat.quiet();
    const other = await begun();
    await other.tell(other.say("Hi"));
    other.prompt("Hello");
    await other.tell({ id: (await other.expect("session/prompt")).id, result: { turn: 1 } });
    await other.drop();
    other.told();
    await backAnew(other, null);
    assert.deepEqual(other.told().at(-1), "error Not connected to the agent bridge; message not sent");
});

test("a message that cannot be handled does not hold up what comes after it", options, async () => {
    const chat = make({ session: "s" });
    const events = [];
    const start = chat.transport.start((event) => {
        if (event.event === "plan") throw new TypeError("secret text");
        events.push(event);
    });
    await chat.back(null, [chat.say("Hi"), chat.update("plan", { entries: [] })]);
    await start;
    await until(() => events.some(({ event }) => event === "resumeCheckpoint"));
    assert.equal(events.find(({ event }) => event === "resumeCheckpoint").afterSeq, 2);
    assert.deepEqual(chat.logger.messages.filter(({ level }) => level === "error").map(({ message }) => message),
        ["acp-remote: message 2 could not be handled (TypeError)"]);
});

test("a turn goes on over a lost connection, and is read from where it was", options, async () => {
    const chat = await inTurn();
    await chat.tell(chat.say("Hel"));
    await chat.drop();
    assert.deepEqual(chat.told(), ["start acpr-m-2 agent", "text acpr-m-2 Hel"], "nothing says that the turn is over");
    await chat.back(1, [chat.say("lo")]);
    await until(() => chat.events.some(({ text }) => text === "lo"));
    assert.equal(chat.cursor, 2);
    assert.equal(chat.events.find(({ event }) => event === "sessionInfo").sessionInfo.resumed, true);
    assert.equal(chat.events.find(({ event }) => event === "sessionReady").configOptions.length, 1, "the options are kept");
    await chat.tell(chat.entry("bridge/turn_ended", { turn: 1 }));
    assert.deepEqual(chat.told(), ["text acpr-m-2 lo", "end acpr-m-2 end_turn", "checkpoint s 4"]);
});

test("no number is given to save while a prompt of this page is under way", options, async () => {
    const chat = await begun();
    await chat.drop();
    const replay = [chat.entry("bridge/user_message", { turn: 1, echoKey: "other", content: [] }), chat.entry("bridge/turn_ended", { turn: 1 })];
    await chat.back(null, replay.slice(0, 1));
    await until(() => chat.events.at(-1)?.state === "connected");
    chat.told();
    const turn = chat.prompt("Mine");
    const { id, params } = await chat.expect("session/prompt");
    await chat.tell(replay[1]);
    assert.deepEqual(chat.told(), ["end acpr-turn-2 end_turn"], "the saved transcript has the prompt, and the number would not");
    await chat.tell({ id, result: { turn: 2 } }, chat.entry("bridge/user_message", { turn: 2, echoKey: params.echoKey, content: [] }),
        chat.entry("bridge/turn_ended", { turn: 2 }));
    assert.deepEqual(chat.told(), ["end acpr-turn-4 end_turn", "checkpoint s 4"]);
    await turn;
});

test("a prompt without a connection is not kept", options, async () => {
    const chat = await begun();
    chat.told();
    chat.bridge.drop();
    await until(() => chat.events.at(-1)?.state === "reconnecting");
    await chat.prompt("Hello");
    assert.deepEqual(chat.told(), ["error Not connected to the agent bridge; message not sent"]);
    chat.scheduler.advance(1_000);
    await chat.back(null);
    await until(() => chat.events.at(-1)?.state === "connected");
    await chat.quiet();
});

test("a prompt that is given while the first connection is being made waits for it", options, async () => {
    const chat = make();
    const start = chat.start();
    const turns = [chat.prompt("No"), chat.send("cancel"), chat.prompt("Hello")];
    await chat.letIn();
    chat.bridge.send({ id: (await chat.expect("session/new")).id, result: { sessionId: "s" } });
    await start;
    const { params } = await chat.expect("session/prompt");
    assert.deepEqual(params.prompt, [{ type: "text", text: "Hello" }]);
    assert.deepEqual(chat.told(), ["end acpr-prompt-* cancelled"]);
    await chat.quiet();
    chat.transport.stop();
    await Promise.all(turns);
});

test("a prompt whose answer was lost is no error when it has arrived, and one when it has not", options, async () => {
    const chat = await begun();
    chat.told();
    let turn = chat.prompt("Hello");
    const entry = await chat.promptArrives(1, false);
    await chat.drop();
    await turn;
    await chat.back(1, [entry, chat.say("Hi")]);
    await chat.until("messageDelta");
    assert.deepEqual(chat.told(), ["start acpr-m-2 agent", "text acpr-m-2 Hi"], "and it is not shown a second time");
    await chat.tell(chat.entry("bridge/turn_ended", { turn: 1 }));
    chat.told();
    turn = chat.prompt("Again");
    await chat.expect("session/prompt");
    await chat.drop();
    await turn;
    await chat.back(null);
    await chat.until("error");
    assert.deepEqual(chat.told(), ["error Not connected to the agent bridge; message not sent"]);
});

// MARK: - Stop

test("Stop is sent for the turn that runs, and for nothing when none does", options, async () => {
    const chat = await inTurn();
    chat.send("cancel");
    assert.deepEqual((await chat.expect("session/cancel")).params, { sessionId: "s" });
    await chat.tell(chat.entry("bridge/turn_ended", { turn: 1, stopReason: "cancelled" }));
    assert.deepEqual(chat.told(), ["end acpr-turn-2 cancelled", "checkpoint s 2"]);
    chat.send("cancel");
    await chat.quiet();
});

test("Stop waits until the bridge has said which turn began", options, async () => {
    for (const isAnswered of [true, false]) {
        const chat = await begun();
        chat.prompt("Hello");
        const { id, params } = await chat.expect("session/prompt");
        chat.send("cancel");
        await chat.quiet();
        const entry = chat.entry("bridge/user_message", { turn: 1, echoKey: params.echoKey, content: params.prompt });
        await chat.tell(isAnswered ? { id, result: { turn: 1 } } : entry);
        await chat.expect("session/cancel");
        await chat.tell(isAnswered ? entry : { id, result: { turn: 1 } });
        await chat.quiet();
    }
});

test("Stop does not end a turn of another device that nobody here knows of yet", options, async () => {
    const chat = await begun();
    chat.told();
    chat.prompt("Hello");
    const { id } = await chat.expect("session/prompt");
    chat.send("cancel");
    await chat.tell(chat.entry("bridge/user_message", { turn: 1, echoKey: "other", content: [] }), chat.ask("p"));
    await chat.quiet();
    assert.deepEqual(chat.told(), []);
    await chat.tell({ id, error: { code: -32002, message: "a turn is already in flight" } });
    await chat.quiet();
    assert.deepEqual(chat.told(), ["ask p", "error a turn is already in flight"]);
});

/** A chat in which another device's turn 1 runs and asks "p", and that has sent a prompt and pressed Stop. */
async function stoppedDuringAnother() {
    const chat = await begun();
    await chat.tell(chat.entry("bridge/user_message", { turn: 1, echoKey: "other", content: [] }), chat.ask("p"));
    assert.deepEqual(chat.told(), ["ask p"]);
    chat.prompt("Hello");
    const { id, params } = await chat.expect("session/prompt");
    chat.send("cancel");
    await chat.quiet();
    return { chat, id, echoKey: params.echoKey };
}

test("Stop for a prompt while another turn runs is dropped when the bridge refuses the prompt", options, async () => {
    const { chat, id } = await stoppedDuringAnother();
    chat.send("permissionResponse", { requestID: "p", optionID: "yes" }); // a click that was on its way
    await chat.tell({ id, error: { code: -32002, message: "a turn is already in flight" } });
    await chat.quiet();
    assert.deepEqual(chat.told(), ["ask p", "error a turn is already in flight"], "the chat has dropped the question of the other turn");
    chat.send("permissionResponse", { requestID: "p", optionID: "yes" });
    assert.deepEqual((await chat.expect(undefined)).result, selected("yes"));
    chat.send("cancel");
    await chat.expect("session/cancel");
});

test("Stop for a prompt while another turn runs goes out when the bridge has taken the prompt", options, async () => {
    for (const isAnswered of [true, false]) {
        const { chat, id, echoKey } = await stoppedDuringAnother();
        const entries = [chat.entry("bridge/permission_resolved", { requestKey: "p", outcome: "selected" }),
            chat.entry("bridge/user_message", { turn: 2, echoKey, content: [] })];
        chat.bridge.send(...(isAnswered ? [{ id, result: { turn: 2 } }] : entries));
        await chat.expect("session/cancel");
        await chat.tell(...(isAnswered ? entries : [{ id, result: { turn: 2 } }]));
        await chat.expect(undefined); // the question, whichever way it was settled
        await chat.quiet();
    }
});

test("the end of another turn does not send a Stop, as a third one can have begun", options, async () => {
    const { chat, id } = await stoppedDuringAnother();
    await chat.tell(chat.entry("bridge/permission_resolved", { requestKey: "p" }), chat.entry("bridge/turn_ended", { turn: 1 }));
    await chat.expect(undefined); // the question
    await chat.quiet();
    await chat.tell({ id, result: { turn: 2 } });
    await chat.expect("session/cancel");
});

test("Stop is sent again when the connection was lost after it, and the turn still runs", options, async () => {
    const chat = await inTurn();
    chat.send("cancel");
    await chat.expect("session/cancel");
    await chat.drop();
    await chat.back(1);
    await chat.expect("session/cancel");
});

// The cancel for turn 1 is out, and a prompt that has waited long enough is on its way, with a Stop for it.
async function stoppedTwice() {
    const chat = await inTurn();
    chat.send("cancel");
    await chat.expect("session/cancel");
    chat.prompt("Next");
    await chat.quiet();
    chat.scheduler.advance(10_000);
    const { id } = await chat.expect("session/prompt");
    chat.send("cancel");
    return { chat, refuse: () => chat.tell({ id, error: { code: -32002, message: "a turn is already in flight" } }) };
}

test("a stopped turn stays stopped when a prompt that was given and stopped meanwhile is refused", options, async () => {
    const { chat, refuse } = await stoppedTwice();
    await chat.tell(chat.ask("p"));
    chat.prompt("Last");
    await chat.quiet();
    await refuse();
    // The bridge has heard the first cancel, and a second one could end the turn after this one.
    assert.deepEqual((await chat.expect(undefined)).result, CANCELLED, "the question is from the stopped turn after all");
    await chat.tell(chat.ask("q"));
    assert.deepEqual((await chat.expect(undefined)).result, CANCELLED);
    chat.send("cancel");
    await chat.quiet();
    assert.deepEqual(chat.told().filter((text) => !text.startsWith("end acpr-prompt")), ["error a turn is already in flight"]);
});

test("a prompt that waits for two Stops waits ten seconds from when the first one counts again", options, async () => {
    const { chat, refuse } = await stoppedTwice();
    chat.prompt("Last");
    chat.scheduler.advance(8_000);
    await chat.quiet();
    await refuse();
    await chat.quiet();
    chat.scheduler.advance(9_999);
    await chat.quiet();
    chat.scheduler.advance(1);
    assert.equal(await promptText(chat), "Last");
});

test("a cancel is sent again on a new connection, also when a later Stop is dropped there", options, async () => {
    const { chat } = await stoppedTwice();
    await chat.drop();
    await chat.back(1);
    await chat.expect("session/cancel");
    await chat.quiet();
});

test("Stop for a prompt that never arrived gives back the question of the turn that runs", options, async () => {
    const { chat } = await stoppedDuringAnother();
    await chat.drop();
    await chat.back(1, [chat.ask("p", 2)]);
    await chat.until("permissionRequest");
    await chat.quiet();
    assert.deepEqual(chat.told(), ["end acpr-prompt-* cancelled", "ask p"], "after the end, with which the chat drops all questions");
    chat.send("permissionResponse", { requestID: "p", optionID: "no" });
    assert.equal((await chat.expect(undefined)).id, "ask-p-2");
});

test("Stop for a prompt that still waits for the connection gives back the question of the turn that runs", options, async () => {
    const chat = await begun();
    await chat.tell(chat.entry("bridge/user_message", { turn: 1, echoKey: "other", content: [] }), chat.ask("p"));
    await chat.drop();
    chat.told();
    chat.prompt("Hello");
    chat.send("cancel");
    assert.deepEqual(chat.told(), ["end acpr-prompt-* cancelled", "ask p"]);
});

for (const [when, stop] of [["before", true], ["after", false]]) {
    test(`Stop ${when} the connection is lost, while nobody knows the turn yet, reaches the bridge after the reconnect`, options, async () => {
        const chat = await begun();
        chat.prompt("Hello");
        const entry = await chat.promptArrives(1, false);
        if (stop) chat.send("cancel");
        await chat.drop();
        if (!stop) chat.send("cancel");
        await chat.back(1, [entry]);
        const next = chat.prompt("Next");
        await chat.expect("session/cancel");
        await chat.quiet();
        await chat.tell(chat.entry("bridge/turn_ended", { turn: 1, stopReason: "cancelled" }));
        assert.equal((await chat.expect("session/prompt")).params.prompt[0].text, "Next");
        chat.transport.stop();
        await next;
    });
}

test("Stop for a turn that is over by the reconnect is not sent, whoever's turn runs then", options, async () => {
    const chat = await inTurn();
    await chat.drop();
    chat.send("cancel");
    const replay = [chat.entry("bridge/turn_ended", { turn: 1 }), chat.entry("bridge/user_message", { turn: 2, echoKey: "other", content: [] })];
    await chat.back(2, replay);
    await until(() => chat.events.at(-1)?.state === "connected");
    await chat.quiet();
    assert.deepEqual(chat.told(), ["end acpr-turn-2 end_turn"]);
    chat.send("cancel");
    await chat.expect("session/cancel");
});

test("Stop for a prompt whose turn is over by the reconnect is not sent when the replay tells of the prompt", options, async () => {
    const chat = await begun();
    chat.prompt("Hello");
    const { params } = await chat.expect("session/prompt");
    chat.send("cancel");
    await chat.drop();
    const replay = [chat.entry("bridge/user_message", { turn: 1, echoKey: params.echoKey, content: params.prompt }),
        chat.entry("bridge/turn_ended", { turn: 1, stopReason: "end_turn" })];
    await chat.back(null, replay);
    await until(() => chat.events.at(-1)?.state === "connected");
    await chat.quiet();
    chat.told();
    await chat.tell(chat.ask("p"));
    assert.deepEqual(chat.told(), ["ask p"], "and the Stop is over");
});

test("Stop for a prompt that has never arrived does not end the turn of another device", options, async () => {
    const chat = await begun();
    chat.told();
    chat.prompt("Hello");
    await chat.expect("session/prompt");
    await chat.drop();
    chat.send("cancel");
    const replay = [chat.entry("bridge/user_message", { turn: 1, echoKey: "other", content: [] }), chat.say("For the other")];
    await chat.back(1, replay);
    await chat.until("messageEnd");
    await chat.quiet();
    assert.deepEqual(chat.told(), ["start acpr-m-2 agent", "text acpr-m-2 For the other", "end acpr-prompt-* cancelled"]);
});

test("Stop during the replay waits until it is known whose turn runs", options, async () => {
    const chat = await begun();
    chat.told();
    chat.prompt("Hello");
    const entry = await chat.promptArrives(1, false);
    await chat.drop();
    await chat.back(1);
    await until(() => chat.events.at(-1)?.state === "connected");
    chat.send("cancel");
    await chat.quiet();
    await chat.tell(chat.ask("p"));
    assert.deepEqual(chat.told(), [], "nor is anybody asked meanwhile");
    chat.prompt("Next");
    await chat.quiet();
    await chat.tell(entry);
    await chat.expect("session/cancel");
    assert.deepEqual((await chat.expect(undefined)).result, CANCELLED);
    await chat.quiet();
    await chat.tell(chat.entry("bridge/turn_ended", { turn: 1, stopReason: "cancelled" }));
    await chat.expect("session/prompt");
});

test("a second Stop for a turn whose cancel is out sends nothing, and one for the next turn does", options, async () => {
    for (const isStoppedEarly of [true, false]) { // when the turn is known by its prompt only, and when by its entry
        const chat = await begun();
        for (const turn of [1, 2]) {
            chat.prompt("Hello");
            const { id, params } = await chat.expect("session/prompt");
            const entry = chat.entry("bridge/user_message", { turn, echoKey: params.echoKey, content: [] });
            if (isStoppedEarly) chat.send("cancel");
            await chat.tell({ id, result: { turn } });
            if (!isStoppedEarly) chat.send("cancel");
            await chat.expect("session/cancel");
            chat.send("cancel");
            await chat.tell(entry);
            chat.send("cancel");
            await chat.quiet();
            await chat.tell(chat.entry("bridge/turn_ended", { turn, stopReason: "cancelled" }));
        }
    }
});

/** A chat whose turn 1 was stopped, and that has a prompt "Next" that waits for its end. */
async function waitingForEnd() {
    const chat = await inTurn();
    chat.send("cancel");
    await chat.expect("session/cancel");
    chat.next = chat.prompt("Next");
    await chat.quiet();
    return chat;
}
const promptText = async (chat) => (await chat.expect("session/prompt")).params.prompt[0].text;

test("a prompt after a Stop waits for the end of the stopped turn", options, async () => {
    const chat = await waitingForEnd();
    chat.scheduler.advance(9_999);
    await chat.quiet();
    await chat.tell(chat.entry("bridge/turn_ended", { turn: 1, stopReason: "cancelled" }));
    assert.equal(await promptText(chat), "Next");
    assert.deepEqual(chat.scheduler.waiting.filter((key) => key.startsWith("acp-remote.prompt")), []);
    assert.deepEqual(chat.told().filter((text) => text.startsWith("error")), []);
});

test("a prompt waits for the end of a stopped turn no longer than ten seconds", options, async () => {
    const chat = await waitingForEnd();
    chat.scheduler.advance(10_000);
    assert.equal(await promptText(chat), "Next");
    await chat.quiet();
});

test("a prompt waits without a limit for a cancel that is not out, and ten seconds from then on", options, async () => {
    const { chat, id } = await stoppedDuringAnother();
    chat.prompt("Next");
    await chat.quiet();
    chat.scheduler.advance(15_000);
    await chat.quiet();
    await chat.tell(chat.entry("bridge/permission_resolved", { requestKey: "p" }), { id, result: { turn: 2 } });
    await chat.expect("session/cancel");
    await chat.expect(undefined); // the question
    chat.scheduler.advance(9_999);
    await chat.quiet();
    chat.scheduler.advance(1);
    assert.equal(await promptText(chat), "Next");
});

test("prompts that wait go out in their order, also when only one has waited long enough", options, async () => {
    const chat = await waitingForEnd();
    chat.scheduler.advance(5_000);
    chat.prompt("Last");
    await chat.quiet();
    chat.scheduler.advance(5_000);
    assert.equal(await promptText(chat), "Next");
    await chat.quiet();
    chat.scheduler.advance(5_000);
    assert.equal(await promptText(chat), "Last");

    const other = await waitingForEnd();
    other.prompt("Last");
    // A third one that is written at the very moment the turn ends.
    const { push } = other.events;
    other.events.push = (...events) => {
        if (events[0].event === "messageEnd") other.prompt("Written at the end");
        return push.apply(other.events, events);
    };
    await other.tell(other.entry("bridge/turn_ended", { turn: 1, stopReason: "cancelled" }));
    assert.deepEqual([await promptText(other), await promptText(other), await promptText(other)], ["Next", "Last", "Written at the end"]);
});

test("another Stop takes back all prompts that wait, and sends no cancel", options, async () => {
    const chat = await waitingForEnd();
    const last = chat.prompt("Last");
    chat.send("cancel");
    await Promise.all([chat.next, last]);
    assert.deepEqual(chat.told(), ["end acpr-prompt-* cancelled", "end acpr-prompt-* cancelled"]);
    assert.deepEqual(chat.scheduler.waiting.filter((key) => key.startsWith("acp-remote.prompt")), []);
    await chat.tell(chat.entry("bridge/turn_ended", { turn: 1, stopReason: "cancelled" }));
    await chat.quiet();
    chat.prompt("Another");
    assert.equal(await promptText(chat), "Another");
});

test("a prompt that waits is not kept over a lost connection or the end of the chat", options, async () => {
    const closed = await waitingForEnd();
    closed.transport.stop();
    await closed.next;
    assert.deepEqual([closed.told(), closed.scheduler.waiting.filter((key) => key.startsWith("acp-remote.prompt"))], [[], []]);

    const lost = await waitingForEnd();
    const last = lost.prompt("Last");
    await lost.drop();
    await Promise.all([lost.next, last]);
    assert.deepEqual(lost.told(), Array(2).fill("error Not connected to the agent bridge; message not sent"));
});

test("a Stop is over with its turn, and with a prompt that is refused", options, async () => {
    const chat = await inTurn();
    chat.send("cancel");
    await chat.expect("session/cancel");
    await chat.tell(chat.entry("bridge/turn_ended", { turn: 1, stopReason: "cancelled" }));
    chat.prompt("Next");
    await chat.promptArrives(2);
    await chat.tell(chat.ask("p"), chat.entry("bridge/turn_ended", { turn: 2 }));
    assert.deepEqual(chat.told().filter((text) => text.startsWith("ask")), ["ask p"]);
    chat.prompt("Refused");
    const { id } = await chat.expect("session/prompt");
    chat.send("cancel");
    await chat.tell({ id, error: { code: -32602, message: "no" } });
    await chat.expect(undefined); // the question "p", which no bridge would have left open
    await chat.quiet();
    await chat.tell(chat.ask("q"));
    assert.deepEqual(chat.told(), ["resolved p", "error no", "ask q"]);
});

test("the answer to a prompt that comes after the end of its turn begins nothing", options, async () => {
    const chat = await begun();
    chat.prompt("Hello");
    const { id, params } = await chat.expect("session/prompt");
    await chat.tell(chat.entry("bridge/user_message", { turn: 1, echoKey: params.echoKey }), chat.entry("bridge/turn_ended", { turn: 1 }),
        { id, result: { turn: 1 } });
    chat.send("cancel");
    await chat.quiet();
});

test("the replayed end of an earlier turn does not hide the one that runs", options, async () => {
    const chat = make({ session: "s" });
    const start = chat.start();
    await chat.back(2, [chat.entry("bridge/turn_ended", { turn: 1 }), chat.entry("bridge/user_message", { turn: 2, content: [] })]);
    await start;
    await chat.until("messageEnd");
    await chat.quiet();
    assert.deepEqual(chat.told(), ["end acpr-turn-1 end_turn"], "and no number is given to save while it runs");
    chat.send("cancel");
    await chat.expect("session/cancel");
});

// MARK: - Permissions

test("a permission is asked and answered, and the card is gone when the bridge has confirmed it", options, async () => {
    const chat = await inTurn();
    const ask = chat.ask("p");
    ask.params.toolCall.rawInput = { command: "rm" };
    await chat.tell(ask);
    assert.deepEqual(chat.events, [
        { event: "toolCallUpdate", update: { id: "c", rawInput: "{\n  \"command\": \"rm\"\n}" } },
        { event: "permissionRequest", request: { id: "p", toolCallID: "c", title: "Delete it?", options: [
            { id: "yes", name: "Allow", kind: "allow_once" }, { id: "no", name: "Reject", kind: "reject_once" }] } },
    ]);
    chat.send("permissionResponse", { requestID: "p", optionID: "yes" });
    assert.deepEqual(await chat.expect(undefined), { jsonrpc: "2.0", id: "ask-p-1", result: selected("yes") });
    chat.told();
    await chat.tell(chat.entry("bridge/permission_resolved", { requestKey: "p", outcome: "selected" }), chat.ask("q"));
    assert.deepEqual(chat.told(), ["resolved p", "ask q"]);
    chat.send("permissionResponse", { requestID: "q" });
    assert.deepEqual((await chat.expect(undefined)).result, CANCELLED);
    await chat.tell(chat.ask("r"), chat.entry("bridge/permission_resolved", { requestKey: "r", outcome: "timeout" }));
    assert.deepEqual(chat.told(), ["ask r", "resolved r", "system The permission request timed out and was declined"]);
});

test("an answer that was given without a connection goes out when the bridge asks again", options, async () => {
    const chat = await inTurn();
    await chat.tell(chat.ask("p"));
    await chat.drop();
    assert.deepEqual(chat.told(), ["ask p"]);
    chat.send("permissionResponse", { requestID: "p", optionID: "yes" });
    await chat.back(1, [chat.ask("p", 2)]);
    assert.deepEqual(await chat.expect(undefined), { jsonrpc: "2.0", id: "ask-p-2", result: selected("yes") });
    assert.deepEqual(chat.told(), []);
});

test("a question that is asked again has one card, and its answer goes to each request", options, async () => {
    const chat = await inTurn();
    await chat.tell(chat.ask("p", 1), chat.ask("p", 2));
    assert.deepEqual(chat.told(), ["ask p"]);
    chat.send("permissionResponse", { requestID: "p", optionID: "no" });
    assert.deepEqual([(await chat.expect(undefined)).result, (await chat.expect(undefined)).result], [selected("no"), selected("no")]);
});

test("no allow goes out after a Stop", options, async () => {
    const chat = await inTurn();
    await chat.tell(chat.ask("p"));
    chat.told();
    chat.send("cancel");
    assert.deepEqual(chat.told(), ["resolved p"]);
    chat.send("permissionResponse", { requestID: "p", optionID: "yes" });
    const sent = [await chat.expect("session/cancel"), await chat.expect(undefined)];
    assert.deepEqual(sent[1].result, CANCELLED);
    await chat.tell(chat.ask("p", 2), chat.ask("late"));
    assert.deepEqual([(await chat.expect(undefined)).result, (await chat.expect(undefined)).result], [CANCELLED, CANCELLED]);
    assert.deepEqual(chat.told(), [], "nobody is asked any more in a turn that is to end");
});

test("questions that come with the session, and one that is settled by then, are shown after it", options, async () => {
    const chat = make({ session: "s" });
    const start = chat.start();
    const resolved = chat.entry("bridge/permission_resolved", { requestKey: "p", outcome: "selected" });
    await chat.back(1, [chat.ask("p"), resolved, chat.ask("q")]);
    await start;
    assert.equal(chat.events[1].event, "sessionReady");
    assert.deepEqual(chat.told(), ["ask p", "resolved p", "ask q"]);
});

test("a question nobody has seen, and that is settled while the connection is lost, is never shown", options, async () => {
    const chat = await begun();
    chat.told();
    chat.prompt("Hello");
    const entry = await chat.promptArrives(1, false);
    await chat.drop();
    await chat.back(1);
    await until(() => chat.events.at(-1)?.state === "connected");
    chat.send("cancel");
    await chat.tell(chat.ask("p")); // held back, as nobody knows yet whose turn runs
    await chat.drop();
    await chat.back(null, [entry, chat.entry("bridge/permission_resolved", { requestKey: "p", outcome: "selected" }),
        chat.entry("bridge/turn_ended", { turn: 1 })]);
    await chat.until("resumeCheckpoint");
    assert.deepEqual(chat.told(), ["resolved p", "end acpr-turn-3 end_turn", "checkpoint s 3"]);
});

test("an allow that waits for a connection is taken back by a Stop", options, async () => {
    const chat = await inTurn();
    await chat.tell(chat.ask("p"));
    await chat.drop();
    chat.send("permissionResponse", { requestID: "p", optionID: "yes" });
    chat.send("cancel");
    chat.send("permissionResponse", { requestID: "p", optionID: "yes" });
    await chat.back(1, [chat.ask("p", 2)]);
    const answers = [await chat.bridge.next(), await chat.bridge.next()];
    assert.deepEqual(answers.map(({ method, result }) => method ?? result), ["session/cancel", CANCELLED]);
});

test("a page that goes away answers nothing", options, async () => {
    const chat = await inTurn();
    await chat.tell(chat.ask("p"));
    const { bridge } = chat;
    chat.told();
    chat.transport.stop();
    await bridge.closed;
    assert.deepEqual([bridge.unread, chat.told(), chat.scheduler.waiting], [[], [], []]);
    await chat.prompt("After");
    assert.deepEqual(chat.events, []);
});

// MARK: - What the agent says

test("a tool call, with what is missing or of another type", () => {
    assert.deepEqual(wire.readToolCall({}), { id: "acp-tool-unidentified", title: "Tool call", kind: "other", status: "pending", contentText: "" });
    assert.deepEqual(wire.readToolCall({
        toolCallId: "c", title: 5, kind: "edit", status: "nonsense", rawInput: { b: 1, a: [2] }, rawOutput: "as it is",
        content: [{ type: "content", content: { type: "text", text: "One" } }, { type: "diff", path: 5, newText: "" }, null,
            { type: "diff", path: "a.txt", oldText: null, newText: "x" }, { type: "diff", path: "b.txt", newText: "y" }, { type: "terminal" }],
    }), { id: "c", title: "Tool call", kind: "edit", status: "pending", contentText: "One\n\n[terminal output]", diff: { path: "a.txt",
        newText: "x" },
        rawInput: "{\n  \"a\": [\n    2\n  ],\n  \"b\": 1\n}", rawOutput: "as it is" });
    assert.deepEqual(wire.readToolCallUpdate({ toolCallId: "c", title: null, content: null, rawInput: null }), { id: "c" });
    assert.deepEqual(wire.readToolCallUpdate({ toolCallId: "c", content: [] }), { id: "c", contentText: "" });
    assert.deepEqual([undefined, {}, { toolCallId: "c", title: "T", status: "pending" }].map(wire.readToolCallOfPermission), [null, null, null]);
    assert.deepEqual(wire.readToolCallOfPermission({ toolCallId: "c", title: "T", status: "failed", kind: "read", rawOutput: "x" }),
        { id: "c", kind: "read" });
    const deep = JSON.parse(`${"[".repeat(20_000)}${"]".repeat(20_000)}`); // more than JSON.stringify can take
    assert.deepEqual(wire.readToolCallOfPermission({ toolCallId: "c", rawInput: deep }), { id: "c", rawInput: "(too deeply nested to show)" });
});

test("the text of content, options, plans, commands and usage", () => {
    assert.equal(wire.contentText([{ type: "text", text: "a" }, { type: "text", text: "" }, { type: "resource_link", uri: "u" },
        { type: "resource_link", uri: "u", name: "n" },
        { type: "resource", resource: { uri: "r" } }, { type: "resource" }, { type: "image" }, { type: "audio" }, { type: "x" }, 5]),
    "a\n\n[u]\n\n[n]\n\n[r]\n\n[resource]\n\n[image]\n\n[audio]");
    assert.deepEqual([null, "x", { type: "text" }].map(wire.contentText), ["", "", ""]);
    assert.deepEqual(wire.readConfigOptions({ configOptions: [{ id: "a", currentValue: "x", options: [{ value: "x" }, {}] }, { id: "b" },
        { ...MODE, type: "boolean" }] }),
        [{ id: "a", name: "a", currentValue: "x", options: [{ value: "x", name: "x" }] }]);
    assert.deepEqual(wire.readConfigOptions({ modes: { currentModeId: "x", availableModes: [{ id: "x", name: "X", description: "d" }] } }),
        [{ id: "mode", name: "Mode", category: "mode", currentValue: "x", options: [{ value: "x", name: "X", description: "d" }] }]);
    assert.deepEqual(wire.readConfigOptions({}), []);
    assert.deepEqual(wire.readPlan({ entries: [{ content: "a", priority: "high", status: "completed" }, {}, { content: "b", status: "x" }] }),
        [{ id: 0, content: "a", priority: "high", status: "completed" }, { id: 2, content: "b", status: "pending" }]);
    assert.deepEqual(wire.readCommands({ availableCommands: [{ name: "a", description: "d" }, { name: "" }, {}] }), [{ name: "a",
        description: "d" }]);
    assert.deepEqual(wire.readUsage({ used: 5.7, size: 9, cost: { amount: 0.5, currency: "USD" } }), { used: 5, size: 9, costAmount: 0.5,
        costCurrency: "USD" });
    assert.deepEqual([wire.readUsage({ used: "5" }), wire.readUsage({ used: 1, cost: null })], [null, { used: 1 }]);
    assert.deepEqual(wire.readPermissionOptions([{ optionId: "a", kind: "x" }, { name: "b" }]), [{ id: "a", name: "a", kind: "allow_once" }]);
});

test("the module registers itself, and a chat waits for an address", () => {
    assert.ok(transportRegistry.make("acp-remote", { url: "wss://a.example" }, makeLogger()) instanceof AcpRemoteTransport);
    assert.equal(transportRegistry.make("acp-remote", {}, makeLogger()), null);
    assert.throws(() => make({ token: " abcdefg " }), /less than 8 characters/);
    assert.ok(make({ token: "" }), "the bridge says what it thinks of that");
    assert.ok(make({ allowInsecure: true }).logger.warned("allowInsecure has no effect"));
    assert.throws(() => make({ allowInsecure: true, url: "ws://a.example" }));
});
