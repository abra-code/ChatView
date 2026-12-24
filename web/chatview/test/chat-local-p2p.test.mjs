// Tests for the scripted conversation between people (src/LocalP2PTransport.js), those of ChatView's
// LocalP2PTransportTests.swift and more: alone, and with the store of a chat.

import { test } from "node:test";
import assert from "node:assert/strict";
import { makeLogger } from "./dom-stub.mjs";
import { make } from "./chat-harness.mjs";
import { TestScheduler } from "./chat-scheduler.mjs";
import { decodeEvent, itemID } from "../src/ChatModel.js";
import { ChatTransportRegistry } from "../src/ChatTransportRegistry.js";
import { LocalP2PTransport } from "../src/LocalP2PTransport.js";

const settled = () => new Promise(setImmediate);
const THUMB = "\u{1F44D}";
const HEART = "\u2764\uFE0F";

function open(settings, reserved = []) {
    const scheduler = new TestScheduler();
    const transport = new LocalP2PTransport({ settings }, scheduler);
    const events = [];
    transport.reserveIDs(reserved);
    transport.start((event) => {
        assert.ok(decodeEvent(event), JSON.stringify(event));
        events.push(event);
    });
    /** The events since the last call. */
    const taken = () => events.splice(0);
    const names = () => taken().map(({ event }) => event);
    return { transport, scheduler, taken, names, send: (command, fields) => transport.send({ command, ...fields }) };
}
const seededID = (event) => (event.message ?? event.item ?? event.file ?? event.memberEvent ?? event.callEvent)?.id;

test("a group and a chat of two have what there is between people", () => {
    const group = open({ scenario: "group", stepMs: 0 }).taken();
    assert.deepEqual(group.slice(0, 3).map(({ event }) => event), ["sessionReady", "participantsChanged", "connectionStateChanged"]);
    assert.deepEqual(group[1].participants.map(({ name, isSelf }) => (isSelf ? `(${name})` : name)), ["(You)", "Alex", "Sam", "Jordan"]);
    assert.equal(group[2].state, "connected");
    assert.deepEqual(group.slice(3).map(seededID), [
        "ev-join-1", "seed-1", "seed-2", "photo-1", "seed-3", "seed-4", "call-1", "ev-rename-1", "file-1", "voice-1",
    ]);
    for (const settings of [{ stepMs: 0 }, { stepMs: 0, scenario: "people" }]) {
        const people = open(settings).taken();
        assert.equal(people[1].participants.length, 2);
        assert.deepEqual(people.slice(3).map(seededID), ["seed-1", "seed-2", "photo-1", "seed-3", "seed-4", "file-1", "voice-1"]);
        assert.equal(people[3].message.timestamp, "2026-07-09T15:01:00Z");
    }
});

test("a message gets its id first, comes to the other, is answered and read", () => {
    const { scheduler, taken, send } = open({ stepMs: 100 });
    scheduler.advance(300);
    const later = taken().slice(-3);
    assert.deepEqual(later.map(({ event, isTyping, message }) => message?.text ?? [event, isTyping]),
        [["typingChanged", true], ["typingChanged", false], "Anyway - talk later!"]);
    send("sendMessage", { text: "Are you around?", localID: "user-1" });
    const steps = [];
    for (let step = 0; step < 6; step += 1) {
        steps.push(taken().map(({ event, status, isTyping, message }) => [event, status ?? isTyping ?? message?.text ?? ""]));
        scheduler.advance(100);
    }
    assert.deepEqual(steps, [
        [["messageIDConfirmed", ""]],
        [["messageStatusChanged", "sent"]],
        [["messageStatusChanged", "delivered"], ["typingChanged", true]],
        [],
        [["typingChanged", false], ["messageReceived", "Good question - let me check and get back to you."]],
        [["messageStatusWatermark", "read"]],
    ]);
    assert.deepEqual(scheduler.waiting, []);
});

test("the server's id is in all that follows, and what is new has the time of the clock", () => {
    const { scheduler, taken, send } = open({ stepMs: 0 }, ["srv-1", "peer-2"]);
    scheduler.setClock(Date.UTC(2027, 0, 2, 3, 4, 5));
    taken();
    send("sendMessage", { text: ` ${"x".repeat(79)}\u{1F469}\u200D\u{1F4BB}more `, localID: "user-1" });
    const events = taken();
    assert.deepEqual([events[0].localID, events[0].serverID], ["user-1", "srv-2"]);
    assert.deepEqual(events.flatMap((event) => (event.status ? [event.itemID ?? event.upToItemID] : [])), ["srv-2", "srv-2", "srv-2"]);
    const { message } = events.find(({ event }) => event === "messageReceived");
    assert.deepEqual([message.id, message.role, message.timestamp], ["peer-3", "remote", "2027-01-02T03:04:05Z"]);
    assert.equal(message.text, `Got it: \u201C${"x".repeat(79)}\u{1F469}\u200D\u{1F4BB}\u201D. Sounds good!`);
    send("editMessage", { itemID: "seed-3", newText: "changed" });
    send("deleteMessage", { itemID: "seed-3" });
    send("cancelFileTransfer", { itemID: "file-1" });
    assert.deepEqual(taken(), [
        { event: "messageEdited", itemID: "seed-3", newText: "changed", editedAt: "2027-01-02T03:04:05Z" },
        { event: "messageDeleted", itemID: "seed-3" },
        { event: "fileProgress", itemID: "file-1", transferStatus: "cancelled" },
    ]);
    send("prompt", { text: "x" });
    assert.match(taken()[0].localID, /^user-/);
    send("resendMessage", { itemID: "z" });
    assert.deepEqual(taken().map((event) => [event.status, event.itemID ?? event.upToItemID]), [["sending", "z"], ["delivered", "z"]]);
    send("markRead", { upToItemID: "z" });
    send("setTyping", { isTyping: true });
    assert.deepEqual(taken(), []);
});

test("a reaction is added and taken back, and those of the others stay", () => {
    const { taken, send } = open({ stepMs: 0 });
    taken();
    const after = (itemID, emoji, add) => {
        send("toggleReaction", { itemID, emoji, add });
        return taken()[0].reactions.map(({ emoji: one, count, mine }) => [one, count, mine]);
    };
    assert.deepEqual(after("voice-1", HEART, true), [[HEART, 2, true]]);
    assert.deepEqual(after("voice-1", HEART, true), [[HEART, 2, true]], "twice is once");
    assert.deepEqual(after("voice-1", THUMB, true), [[HEART, 2, true], [THUMB, 1, true]]);
    assert.deepEqual(after("voice-1", HEART, false), [[HEART, 1, false], [THUMB, 1, true]]);
    assert.deepEqual(after("voice-1", HEART, false), [[HEART, 1, false], [THUMB, 1, true]]);
    assert.deepEqual(after("seed-2", THUMB, false), []);
    assert.deepEqual(after("new", THUMB, true), [[THUMB, 1, true]]);
});

test("the older messages come in pages up to the first, and a page that is asked for twice is the same", () => {
    const { taken, send } = open({ stepMs: 0 });
    taken();
    const page = (beforeItemID, limit = 50) => {
        send("loadEarlier", { beforeItemID, limit });
        return taken()[0];
    };
    const ids = [];
    let first = "seed-1";
    for (const hasMore of [true, true, true, false]) {
        const given = page(first);
        assert.equal(given.hasMore, hasMore);
        assert.equal(JSON.stringify(page(first)), JSON.stringify(given));
        ids.unshift(...given.items.map(itemID));
        [first] = ids;
    }
    assert.deepEqual(ids, Array.from({ length: 200 }, (_, index) => `hist-${index}`));
    assert.deepEqual([page("hist-0").items, page("hist-0").hasMore], [[], false]);
    assert.equal(page("hist-999").items.at(-1).message.id, "hist-199");
    assert.deepEqual(page("hist-2").items.map(({ message }) => [message.role, message.status, message.timestamp]),
        [["remote", undefined, "2026-07-04T15:00:00Z"], ["local", "read", "2026-07-04T15:01:00Z"]]);
});

test("after the end nothing comes, and settings that make no sense are the defaults", () => {
    const { transport, scheduler, taken, send } = open({ stepMs: "x", scenario: 1 });
    send("sendMessage", { text: "x", localID: "user-1" });
    send("loadEarlier", { beforeItemID: "seed-1", limit: 5 });
    assert.equal(taken()[1].participants.length, 2);
    assert.equal(scheduler.waiting.length, 3);
    scheduler.advance(699);
    assert.deepEqual(taken(), []);
    transport.stop();
    assert.deepEqual(scheduler.waiting, []);
    send("deleteMessage", { itemID: "seed-1" });
    assert.deepEqual(taken(), []);
    new LocalP2PTransport(undefined).stop();
});

test("it is always there, and a host can put another one in its place", () => {
    const registry = new ChatTransportRegistry();
    registry.logger = makeLogger();
    assert.ok(registry.isRegistered("local-p2p"));
    const logger = makeLogger();
    assert.ok(registry.make("local-p2p", {}, logger) instanceof LocalP2PTransport);
    assert.deepEqual(logger.messages, []);
    class Mine extends LocalP2PTransport {}
    registry.register("local-p2p", (config) => new Mine(config));
    assert.ok(registry.make("local-p2p", {}, logger) instanceof Mine);
});

test("a chat goes through all of it, and a second session goes on where the first was", async () => {
    const features = { reactions: true, editing: true, deletion: true, replies: true };
    const chat = make({ properties: { features } });
    const transport = () => new LocalP2PTransport({ settings: { stepMs: 0 } }, chat.scheduler);
    const ids = () => chat.store.items.map(itemID);
    const message = (id) => chat.store.items.find((item) => itemID(item) === id).message;
    chat.store.attach(transport());
    await settled();
    assert.equal(ids().length, 7);
    chat.store.send("Hi", "seed-1");
    await settled();
    assert.deepEqual(ids().slice(7), ["srv-1", "peer-2"]);
    assert.deepEqual([message("srv-1").status, message("srv-1").replyTo.itemID], ["read", "seed-1"]);
    chat.store.people.editMessage("srv-1", "Hello");
    chat.store.people.deleteMessage("seed-3");
    chat.store.people.setNearTop(true);
    await settled();
    assert.deepEqual([message("srv-1").text, message("seed-3").deleted, ids()[0]], ["Hello", true, "hist-150"]);
    chat.store.people.setNearTop(false);
    const before = ids();
    chat.store.replaceTransport(transport());
    await settled();
    assert.deepEqual(ids(), before);
    assert.equal(message("seed-3").deleted, true, "it does not come back");
    chat.store.send("Again");
    chat.store.people.setNearTop(true);
    await settled();
    assert.deepEqual([ids()[0], new Set(ids()).size], ["hist-100", ids().length]);
    assert.deepEqual(ids().slice(-2), ["srv-2", "peer-3"]);
});
