// What the tests of the chat's store share: a transport that keeps what it is given, and a store with all it tells.

import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { makeLogger } from "./dom-stub.mjs";
import { TestScheduler } from "./chat-scheduler.mjs";
import { chatConfiguration } from "../src/ChatConfiguration.js";
import { decodeEvent, encodeTranscript } from "../src/ChatModel.js";
import { ChatStore } from "../src/ChatStore.js";
import { ChatTransport } from "../src/ChatTransport.js";

/** A transport that keeps what it is given. */
export class TestTransport extends ChatTransport {
    commands = []; // as short text
    sent = [];     // whole
    primed = [];
    condensed = []; // what each of these asked for
    reserved = [];
    isStopped = false;
    constructor(...capabilities) {
        super();
        this.has = Object.fromEntries(capabilities.map((name) => [name, true]));
    }
    get capabilities() { return this.has; }
    start(emit) { this.emit = emit; }
    send(command) {
        this.sent.push(command);
        this.commands.push(command.command === "prompt" ? `prompt ${command.text}` : command.command);
    }
    stop() { this.isStopped = true; }
    primeHistory(messages, condense) {
        this.primed.push(messages.map(({ text }) => text));
        this.condensed.push(condense);
    }
    reserveIDs(ids) { this.reserved.push(ids); }
}

/** A store and all it tells. `onEvent` may be set later, to act as a host that answers. */
export function make({ properties = {}, emitsEntryEvents = true, attachEnabled = false } = {}) {
    const logger = makeLogger();
    const scheduler = new TestScheduler();
    const chat = { logger, scheduler, events: [], entries: [], changes: [], onEvent: undefined };
    chat.store = new ChatStore({
        configuration: { ...chatConfiguration(properties, logger), emitsEntryEvents, attachEnabled },
        logger,
        scheduler,
        onHostEvent: (event) => {
            chat.events.push(event.event);
            if (event.event === "entry") chat.entries.push(JSON.parse(event.json));
            chat.onEvent?.(event);
        },
    });
    chat.store.subscribe((change) => chat.changes.push(change));
    chat.route = (...events) => events.forEach((event) => {
        const read = decodeEvent(event);
        assert.ok(read, JSON.stringify(event));
        chat.store.route(read);
    });
    /** Runs `action` once, from inside the next event of the host with this name. */
    chat.onNext = (name, action) => {
        chat.onEvent = ({ event }) => {
            if (event !== name) return;
            chat.onEvent = undefined;
            action();
        };
    };
    chat.texts = () => chat.store.items.map((item) => (item.message ?? item).text ?? item.toolCall?.status);
    chat.entryTypes = () => chat.entries.map(({ type, id }) => `${type} ${id}`);
    return chat;
}

/** Routes a scenario of the fixtures and compares the transcript with the expected one. Nothing may wait afterwards. */
export function assertScenario(name) {
    const read = (kind) => readFileSync(new URL(`../../../Fixtures/scenario-${name}.${kind}`, import.meta.url), "utf8").trim();
    const expected = JSON.parse(read("expected.json"));
    const { store, route, scheduler } = make();
    route(...read("events.jsonl").split("\n").map((line) => JSON.parse(line)));
    const { plan, usage, participants } = store.status;
    const transcript = encodeTranscript({
        version: expected.version, items: store.items, plan, usage, participants: participants.length > 0 ? participants : undefined,
    });
    assert.deepEqual(JSON.parse(JSON.stringify(transcript)), expected);
    scheduler.advance(60_000);
    assert.deepEqual(scheduler.waiting, []);
}
