// Tests for the part of the web chat's store that is between people (src/ChatPeople.js). Many are those
// of ChatView's Swift tests.

import { test } from "node:test";
import assert from "node:assert/strict";
import { TestTransport, assertScenario, make } from "./chat-harness.mjs";
import { itemID } from "../src/ChatModel.js";

const FEATURES = { features: { reactions: true, editing: true, deletion: true, replies: true } };
const ALL = ["paging", "typing", "reactions", "editing", "deletion", "replies", "readReceipts", "fileTransfer", "messageIdentity",
    "reportsConnectionState"];

/** A store with a transport that has these capabilities. */
function attached(capabilities = ALL, properties = FEATURES) {
    const chat = make({ properties });
    chat.transport = new TestTransport(...capabilities);
    chat.store.attach(chat.transport);
    chat.people = chat.store.people;
    return chat;
}

const received = (id, fields) => ({ event: "messageReceived", message: { id, role: "remote", text: id, ...fields } });
const own = (id, status) => received(id, { role: "local", status });
const fileAdded = (id, fields) => ({ event: "fileAdded", file: { id, role: "remote", name: "a.txt", sizeBytes: 5, ...fields } });
const imageAdded = (id, fields) => ({ event: "imageAdded", item: { id, role: "remote", image: { url: "https://a/b.png", alt: "" }, ...fields } });
const progress = (itemID, transferStatus, value) => ({ event: "fileProgress", itemID, transferStatus, progress: value });
const typing = (isTyping, senderID, senderName) => ({ event: "typingChanged", isTyping, senderID, senderName });
const watermark = (status, upToItemID) => ({ event: "messageStatusWatermark", status, upToItemID });
const confirmed = (localID, serverID) => ({ event: "messageIDConfirmed", localID, serverID });
const roster = (...participants) => ({ event: "participantsChanged", participants });
const page = (ids, hasMore = false) => ({ event: "historyPage", hasMore, items: ids.map((id) => ({ type: "message", message: { id, role: "remote", text: id } })) });

const ids = ({ store }) => store.items.map((item) => (item.message ?? item.file ?? item.memberEvent ?? item.callEvent ?? item).id);
const statuses = ({ store }) => store.items.map(({ message }) => message?.status);
const marks = ({ transport }) => transport.sent.filter(({ command }) => command === "markRead").map(({ upToItemID }) => upToItemID);

for (const name of ["07-received-upsert", "08-id-confirm-dedup", "09-status-watermark", "10-reactions", "11-edit", "12-delete", "13-member-call",
    "14-file-progress", "15-typing", "16-participants", "17-history-page", "18-connection", "19-image-added"]) {
    test(`scenario ${name}`, () => assertScenario(name));
}

// MARK: - Items

test("a message with a known id takes the place of the first, and its entry says so", () => {
    const chat = make();
    chat.route(received("m1"), received("m2"), received("m1", { text: "corrected" }));
    assert.deepEqual(ids(chat), ["m1", "m2"]);
    assert.equal(chat.store.items[0].message.text, "corrected");
    assert.deepEqual(chat.entries.map(({ id, updated }) => [id, updated]), [["m1", undefined], ["m2", undefined], ["m1", true]]);
});

test("the same item received again changes nothing and is not told to the host", () => {
    const member = { event: "memberEvent", memberEvent: { id: "e1", kind: "joined", name: "A" } };
    const callEnded = { event: "callEvent", callEvent: { id: "c1", kind: "completed" } };
    for (const event of [received("m1", { reactions: [{ emoji: "x", count: 1, mine: false }] }), fileAdded("f1"), imageAdded("i1"), member, callEnded]) {
        const chat = make();
        chat.route(event);
        const [item, told] = [chat.store.items[0], chat.events.length];
        chat.route(event);
        assert.equal(chat.store.items.length, 1, event.event);
        assert.equal(chat.store.items[0], item);
        assert.equal(chat.events.length, told);
        assert.equal(chat.entries.length, 1);
    }
});

test("a message that arrives whole ends the one that was streaming under its id", () => {
    const chat = make();
    chat.route({ event: "messageStart", itemID: "m1", role: "remote" }, received("m1", { text: "" }));
    assert.equal(chat.store.items[0].message.isStreaming, undefined);
});

test("a sent message has the time of sending, until the server gives it another one", () => {
    const chat = attached();
    const time = () => chat.store.items[0].message.timestamp;
    chat.store.send("yes");
    chat.scheduler.advance(60_000);
    assert.equal(time(), "2026-07-10T15:00:00Z");
    assert.equal(chat.entries[0].data.message.timestamp, "2026-07-10T15:00:00Z");
    chat.route(confirmed("user-1", "s1"));
    const told = chat.entries.length;
    chat.route(own("s1", "sending"));
    assert.deepEqual([time(), chat.store.items[0].message.text], ["2026-07-10T15:00:00Z", "s1"], "one without a time keeps it");
    chat.route(own("s1", "sending"));
    assert.equal(chat.entries.length, told + 1, "and is the same item when it comes again");
    chat.route(own("s1", "sent"), received("s1", { role: "local", timestamp: "2026-07-10T14:59:58Z" }));
    assert.equal(time(), "2026-07-10T14:59:58Z");
});

test("the time of sending stays when the server has delivered the message before its id", () => {
    for (const timestamp of [undefined, "2026-07-10T14:59:58Z"]) {
        const chat = attached();
        chat.store.send("yes");
        chat.route(received("s1", { role: "local", timestamp }), received("a", { replyTo: { itemID: "user-1", excerpt: "yes" } }));
        const told = chat.entries.length;
        chat.route(confirmed("user-1", "s1"));
        assert.deepEqual([ids(chat), chat.store.items[0].message.timestamp], [["s1", "a"], timestamp ?? "2026-07-10T15:00:00Z"]);
        const expected = ["messageIdConfirmed s1", ...(timestamp ? [] : ["message s1"]), "message a"];
        assert.deepEqual(chat.entryTypes().slice(told), expected);
        assert.ok(chat.entries.slice(told + 1).every(({ updated }) => updated === true));
    }
});

test("a sent message is not earlier than the newest time, up to an hour ahead of the clock", () => {
    const newest = "2026-07-10T15:00:00Z";
    for (const [clock, expected] of [
        ["2026-07-10T14:59:58Z", newest], ["2026-07-10T15:00:05Z", "2026-07-10T15:00:05Z"],
        ["2026-07-10T14:00:00Z", newest], ["2026-07-10T13:59:59Z", "2026-07-10T13:59:59Z"],
    ]) {
        const chat = attached();
        chat.scheduler.setClock(Date.parse(clock));
        const old = received("b", { timestamp: "2026-07-08T10:00:00Z" });
        chat.route(imageAdded("i", { timestamp: newest }), old, fileAdded("f"), received("c", { timestamp: "later" }));
        chat.store.send("yes");
        assert.equal(chat.store.items.at(-1).message.timestamp, expected, clock);
    }
});

test("another conversation shown from inside an entry ends what was going on in the first", () => {
    const shown = { items: ["a", "b", "u"].map((id) => ({ type: "message", message: { id, role: "local", text: id, status: "sent" } })) };
    const load = (chat) => chat.onNext("entry", () => chat.store.restore(shown, {}));

    const raised = attached();
    raised.route(own("a", "sent"), own("b", "sent"));
    load(raised);
    raised.route(watermark("read", "b"));
    assert.deepEqual(statuses(raised), ["sent", "sent", "sent"]);

    const replied = attached();
    const replyTo = { itemID: "u", excerpt: "x" };
    replied.route(own("u"), received("a", { replyTo }), received("b", { replyTo }));
    const told = replied.entries.length;
    load(replied);
    replied.route(confirmed("u", "s"));
    assert.deepEqual(replied.entries.slice(told).map(({ type }) => type), ["messageIdConfirmed"]);

    const read = attached();
    read.people.setAtBottom(true);
    read.onNext("entry", () => read.store.restore({ items: [{ type: "message", message: { id: "x", role: "remote", text: "x" } }] }, {}));
    read.route(received("a"));
    assert.deepEqual(read.scheduler.waiting, []);

    // The item that came is not in the conversation shown now, and the host must not save it there.
    const finalized = attached();
    finalized.onNext("messageFinalized", () => finalized.store.restore(shown, {}));
    finalized.route(received("x"));
    assert.deepEqual([ids(finalized), finalized.entries], [["a", "b", "u"], []]);
    const sent = attached();
    sent.onNext("send", () => sent.store.restore(shown, {}));
    sent.store.send("yes");
    assert.deepEqual([ids(sent), sent.entries], [["a", "b", "u"], []]);
    for (const act of [(chat) => chat.route(received("user-1")), (chat) => chat.store.send("yes")]) {
        const switched = attached();
        switched.onNext("messageFinalized", () => switched.store.attach(new TestTransport(...ALL)));
        act(switched);
        assert.deepEqual(switched.entryTypes(), ["message user-1"], "another transport keeps the conversation");
    }
});

test("the text that had arrived of a streaming message does not come back over the whole one", () => {
    const chat = make();
    chat.route({ event: "messageStart", itemID: "m1", role: "remote" }, { event: "messageDelta", itemID: "m1", text: "half" }, received("m1", { text: "whole" }));
    chat.scheduler.advance(1_000);
    assert.equal(chat.store.items[0].message.text, "whole");
    chat.store.close();
    assert.deepEqual([chat.texts(), chat.entries.map(({ data }) => data.message.text)], [["whole"], ["whole"]], "nothing is left open to close");
});

test("nor over a new message with the id a streaming one had before the server gave it another", () => {
    const chat = attached();
    chat.route({ event: "messageDelta", itemID: "a", text: "half" }, confirmed("a", "b"), received("a", { text: "whole" }));
    chat.store.close();
    assert.equal(chat.texts()[1], "whole");
});

test("an item with the id of another kind is left out, for the host too", () => {
    const chat = make();
    chat.route(received("a"), fileAdded("a"), imageAdded("a"));
    assert.deepEqual([chat.store.items.map(({ type }) => type), chat.entryTypes()], [["message"], ["message a"]]);
});

test("reactions, edits and deletion change the item in place, and unknown ids are harmless", () => {
    const chat = make();
    const reactions = [{ emoji: "x", count: 2, mine: true }];
    chat.route(received("m1"), fileAdded("f1"), imageAdded("i1"));
    for (const itemID of ["m1", "f1", "i1", "none"]) chat.route({ event: "reactionsChanged", itemID, reactions });
    const [message, file, image] = chat.store.items;
    assert.deepEqual([message.message.reactions, file.file.reactions, image.reactions], [reactions, reactions, reactions]);
    for (const itemID of ["m1", "f1", "none"]) chat.route({ event: "messageEdited", itemID, newText: "new", editedAt: "2026-07-10T15:00:00Z" });
    assert.equal(chat.store.items[0].message.text, "new");
    chat.route({ event: "messageDeleted", itemID: "m1" });
    const { text, deleted } = chat.store.items[0].message;
    assert.deepEqual([text, deleted], ["", true]);
    assert.deepEqual(chat.entries.slice(3).map(({ type, updated }) => [type, updated]), [["message", true], ["file", true], ["image", true], ["message", true], ["message", true]]);
});

test("a file is sent to the host when it is new and when its transfer ends, not between", () => {
    const chat = make();
    chat.route(fileAdded("f1", { transferStatus: "pending" }), progress("f1", "transferring", 0.5), fileAdded("f1", { transferStatus: "transferring" }));
    assert.equal(chat.entries.length, 1);
    chat.route(progress("f1", "completed", 1), progress("none", "completed"));
    assert.deepEqual(chat.entries.map(({ data, updated }) => [data.file.transferStatus, updated]), [["pending", undefined], ["completed", true]]);
    chat.route(progress("f1", "cancelled"));
    assert.equal(chat.store.items[0].file.progress, undefined);
});

// MARK: - Status

test("a watermark raises the user's own messages up to its item, and no other", () => {
    const chat = make();
    chat.route(roster({ id: "me", name: "Me", isSelf: true }), own("a", "sent"), received("b", { status: "sent" }), received("c", { senderID: "me", status: "sending" }),
        own("d", "failed"), own("e"), own("f", "read"), own("g", "sent"), watermark("delivered", "f"));
    assert.deepEqual(statuses(chat), ["delivered", "sent", "delivered", "failed", undefined, "read", "sent"]);
    chat.route(watermark("sent", "g"), watermark("failed", "g"));
    assert.deepEqual(statuses(chat), ["delivered", "sent", "delivered", "failed", undefined, "read", "sent"]);
});

test("a watermark may name an item that is no message, or none at all", () => {
    const chat = make();
    chat.route(own("a", "sent"), fileAdded("f1"), own("b", "sent"), watermark("read", "none"));
    assert.deepEqual(statuses(chat), ["sent", undefined, "sent"]);
    chat.route(watermark("read", "f1"));
    assert.deepEqual(statuses(chat), ["read", undefined, "sent"]);
});

test("a watermark looks at each message again, as the host may have changed the items meanwhile", () => {
    const chat = make();
    chat.route(own("a", "sent"), own("b", "sent"), own("c", "sent"));
    chat.onNext("entry", () => {
        chat.store.state.remove(0);
        chat.store.state.update(0, { type: "message", message: { id: "b", role: "local", text: "b", status: "failed" } });
    });
    chat.route(watermark("read", "c"));
    assert.deepEqual([ids(chat), statuses(chat)], [["b", "c"], ["failed", "read"]]);
});

test("a switch or close from inside the entry of a watermark ends it", () => {
    for (const action of ["replaceTransport", "close"]) {
        const chat = attached();
        chat.route(own("a", "sent"), own("b", "sent"));
        chat.onNext("entry", () => chat.store[action](new TestTransport()));
        chat.route(watermark("read", "b"));
        assert.deepEqual(statuses(chat), ["read", "sent"]);
    }
});

// MARK: - Sending

test("a message to a server with its own ids goes out with a local id and takes the server's", () => {
    const chat = attached();
    chat.store.send("hi");
    assert.deepEqual(chat.transport.sent, [{ command: "sendMessage", text: "hi", localID: "user-1" }]);
    assert.deepEqual([statuses(chat), chat.store.status.awaitingReply], [["sending"], false]);
    chat.route(confirmed("user-1", "srv-9"), { event: "messageStatusChanged", itemID: "srv-9", status: "delivered" });
    assert.deepEqual([ids(chat), statuses(chat)], [["srv-9"], ["delivered"]]);
    assert.deepEqual(chat.entries[1], { sequence: 2, type: "messageIdConfirmed", id: "srv-9", data: { localID: "user-1", serverID: "srv-9" } });
});

test("when the server's copy came first, the local one goes, and the host is told all the same", () => {
    const chat = attached();
    chat.store.send("hi");
    chat.route(own("srv-1", "sent"));
    chat.changes.length = 0;
    chat.route(confirmed("user-1", "srv-1"), confirmed("user-1", "srv-1"), confirmed("srv-1", "srv-1"));
    assert.deepEqual([ids(chat), chat.changes], [["srv-1"], [
        { kind: "renamed", from: "user-1", to: "srv-1" }, { kind: "updated", index: 1 }, { kind: "removed", index: 0 },
    ]]);
    assert.deepEqual(chat.entryTypes(), ["message user-1", "message srv-1", "messageIdConfirmed srv-1", "message srv-1"]);
});

test("the replies to a message follow it to the id of the server, and the host is told of each", () => {
    for (const isThere of [false, true]) {
        const chat = attached();
        chat.store.send("one");
        chat.store.send("two", "user-1");
        chat.store.send("three", "user-2");
        chat.store.send("four", "user-1");
        if (isThere) chat.route(own("srv-1", "sent"));
        chat.entries.length = 0;
        const quotesAtFirstEntry = [];
        const quotes = () => chat.store.items.map(({ message }) => message.replyTo?.itemID).filter(Boolean);
        chat.onNext("entry", () => quotesAtFirstEntry.push(...quotes()));
        chat.route(confirmed("user-1", "srv-1"));
        assert.deepEqual([quotes(), quotesAtFirstEntry], [["srv-1", "user-2", "srv-1"], ["srv-1", "user-2", "srv-1"]]);
        // The copy of the server has no time, and gets the one of sending.
        const dated = isThere ? ["message srv-1"] : [];
        assert.deepEqual(chat.entryTypes(), ["messageIdConfirmed srv-1", ...dated, "message user-2", "message user-4"]);
        const reply = chat.entries.at(-2);
        assert.deepEqual([reply.updated, reply.data.message.replyTo], [true, { itemID: "srv-1", excerpt: "one" }]);
    }
});

test("a switch from inside the entry of a confirmed id ends the entries of its replies", () => {
    const chat = attached();
    chat.store.send("one");
    chat.store.send("two", "user-1");
    chat.entries.length = 0;
    chat.onNext("entry", () => chat.store.replaceTransport(new TestTransport()));
    chat.route(confirmed("user-1", "srv-1"));
    assert.equal(chat.entryTypes().includes("message user-2"), false);
});

test("a reply quotes its item, by its caption, name or text", () => {
    const quote = (event, fields) => {
        const chat = attached();
        chat.route(roster({ id: "a", name: "Alex" }), event);
        chat.store.send("yes", "x");
        assert.equal(chat.transport.sent[0].replyTo, "x");
        const { replyTo } = chat.store.items[1].message;
        assert.deepEqual(replyTo, { itemID: "x", ...fields });
    };
    quote(received("x", { senderID: "a", text: ` a\nb ${"\u{1F600}".repeat(300)}` }), { excerpt: `a b ${"\u{1F600}".repeat(196)}`, senderName: "Alex" });
    quote(received("x", { senderID: "a", senderName: "Own" }), { excerpt: "x", senderName: "Own" });
    quote(fileAdded("x"), { excerpt: "a.txt" });
    quote(imageAdded("x", { caption: "The sea" }), { excerpt: "The sea" });
    quote(imageAdded("x"), { excerpt: "Photo" });
});

test("where replies are not possible, or the item is gone, a reply is a plain message", () => {
    for (const [capabilities, properties, id] of [[[], FEATURES, "x"], [["replies"], {}, "x"], [["replies"], FEATURES, "none"]]) {
        const chat = attached(capabilities, properties);
        chat.route(received("x"));
        chat.store.send("yes", id);
        assert.deepEqual(chat.transport.sent, [{ command: "prompt", text: "yes" }]);
        assert.deepEqual(chat.store.items[1].message, { id: "user-1", role: "local", text: "yes", timestamp: "2026-07-10T15:00:00Z" });
        assert.equal(chat.store.status.awaitingReply, true);
    }
});

test("a reply goes as a prompt to a transport without replies that the host switches to meanwhile", () => {
    const chat = attached(["replies"]);
    const second = new TestTransport();
    chat.route(received("x"));
    chat.onNext("entry", () => chat.store.replaceTransport(second));
    chat.store.send("yes", "x");
    assert.deepEqual([chat.transport.sent, second.sent, second.primed], [[], [{ command: "prompt", text: "yes" }], [["x"]]]);
});

test("a failed message or file can be sent again, and no other", () => {
    const chat = attached();
    chat.route(own("a", "failed"), own("b", "sent"), fileAdded("f", { transferStatus: "failed", progress: 0.5 }), fileAdded("g"));
    for (const id of ["a", "b", "f", "g", "none"]) chat.people.resend(id);
    assert.deepEqual(chat.transport.sent, ["a", "f"].map((itemID) => ({ command: "resendMessage", itemID })));
    const { transferStatus, progress: done } = chat.store.items[2].file;
    assert.deepEqual([statuses(chat).slice(0, 2), transferStatus, done], [["sending", "sent"], "transferring", 0]);
});

test("a retry reaches the transport of a switch, and fails again after a close", () => {
    const chat = attached();
    const second = new TestTransport();
    chat.route(own("a", "failed"));
    chat.onNext("entry", () => chat.store.replaceTransport(second));
    chat.people.resend("a");
    assert.deepEqual([chat.transport.sent, second.commands, statuses(chat)], [[], ["resendMessage"], ["sending"]]);
    chat.route(own("a", "failed"));
    chat.onNext("entry", () => chat.store.close());
    chat.people.resend("a");
    assert.deepEqual([statuses(chat), chat.entries.at(-1).data.message.status], [["failed"], "failed"]);
    const { length } = chat.entries;
    chat.people.resend("a");
    assert.deepEqual([statuses(chat), chat.entries.length], [["failed"], length], "nothing happens while it is closed");
});

test("a message whose chat is closed from inside its own events can be sent again", () => {
    for (const event of ["send", "messageFinalized", "entry"]) {
        const chat = attached();
        chat.onNext(event, () => chat.store.close());
        chat.store.send("Hello");
        assert.deepEqual([chat.transport.sent, statuses(chat)], [[], ["failed"]], event);
        assert.deepEqual(chat.entries.map(({ data, updated }) => [data.message.status, updated]), [["sending", undefined], ["failed", true]], event);

        const next = new TestTransport(...ALL);
        chat.store.attach(next);
        chat.people.resend("user-1");
        assert.deepEqual(next.sent, [{ command: "resendMessage", itemID: "user-1" }], event);
        assert.deepEqual(statuses(chat), ["sending"], event);
    }
    // Without a status there is none to show that, so the message stays as it is.
    const agent = attached([]);
    agent.onNext("entry", () => agent.store.close());
    agent.store.send("Hello");
    assert.deepEqual([statuses(agent), agent.entries.length], [[undefined], 1]);
});

test("a retry from inside a switch goes to the new transport, and from inside a close it fails again", () => {
    const failedFile = fileAdded("f", { transferStatus: "failed" });
    for (const id of ["a", "f"]) {
        const chat = attached();
        const second = new TestTransport(...ALL);
        const shown = () => chat.store.items.map(({ message, file }) => message?.status ?? file?.transferStatus);
        chat.route(own("a", "failed"), failedFile, { event: "messageDelta", itemID: "open", text: "half" });
        chat.onNext("messageFinalized", () => chat.people.resend(id));
        chat.store.replaceTransport(second);
        assert.deepEqual([chat.transport.commands, second.sent], [[], [{ command: "resendMessage", itemID: id }]], id);
        chat.route(own("a", "failed"), failedFile, { event: "messageDelta", itemID: "open2", text: "half" });
        const { length } = chat.entries;
        chat.onNext("messageFinalized", () => chat.people.resend(id));
        chat.store.close();
        assert.deepEqual([second.commands.length, shown().slice(0, 2)], [1, ["failed", "failed"]], id);
        // Two for the message, which the host has as "sending" from the first. It has the file as failed still.
        assert.equal(chat.entries.length - length, id === "a" ? 3 : 1, id);
    }
});

test("commands need the feature of the document and the capability of the transport", () => {
    const use = ({ people }) => {
        people.toggleReaction("a", "x");
        people.editMessage("a", " new ");
        people.editMessage("a", " \n");
        people.deleteMessage("a");
        return [people.canReact, people.canEdit, people.canDelete, people.canReply];
    };
    const both = attached();
    both.route(received("a", { reactions: [{ emoji: "x", count: 1, mine: true }] }));
    assert.deepEqual(use(both), [true, true, true, true]);
    both.people.toggleReaction("a", "y");
    assert.deepEqual(both.transport.sent, [
        { command: "toggleReaction", itemID: "a", emoji: "x", add: false }, { command: "editMessage", itemID: "a", newText: "new" },
        { command: "deleteMessage", itemID: "a" }, { command: "toggleReaction", itemID: "a", emoji: "y", add: true },
    ]);
    assert.equal(both.store.items[0].message.text, "a", "nothing changes before the transport confirms it");
    for (const other of [attached([]), attached(ALL, {})]) {
        assert.deepEqual([use(other), other.transport.sent], [[false, false, false, false], []]);
    }
    both.people.cancelFileTransfer("f");
    assert.equal(both.transport.commands.at(-1), "cancelFileTransfer");
    const none = attached([]);
    none.people.cancelFileTransfer("f");
    assert.deepEqual(none.transport.sent, []);
});

// MARK: - Typing

test("who is typing is forgotten after ten seconds, or when told", () => {
    const { store, route, scheduler } = make();
    const names = () => store.status.typingParticipants.map(({ id, name }) => name ?? id);
    route(typing(true, "a", "Alex"), typing(true, "b", "Bo"), typing(true));
    assert.deepEqual(names(), ["Alex", "Bo", "anon"]);
    scheduler.advance(6_000);
    route(typing(true, "a", "Alexa"), typing(false, "b"), typing(false, "none"));
    assert.deepEqual([names(), scheduler.waiting.length], [["Alexa", "anon"], 2]);
    scheduler.advance(4_000);
    assert.deepEqual(names(), ["Alexa"]);
    scheduler.advance(6_000);
    assert.deepEqual([names(), scheduler.waiting], [[], []]);
});

test("the user's typing is told at most every four seconds, and its end once", () => {
    const { transport, people, scheduler } = attached();
    const told = () => transport.sent.splice(0).map(({ isTyping }) => isTyping);
    people.userStoppedTyping();
    people.userTyped();
    scheduler.advance(3_999);
    people.userTyped();
    assert.deepEqual(told(), [true]);
    scheduler.advance(1);
    people.userTyped();
    people.userStoppedTyping();
    people.userStoppedTyping();
    people.userTyped();
    assert.deepEqual(told(), [true, false, true]);
    scheduler.setClock(scheduler.now() - 3_600_000);
    scheduler.advance(4_000);
    people.userTyped();
    assert.deepEqual(told(), [true], "also when the clock of the computer was set back");
    const none = attached([]);
    none.people.userTyped();
    none.people.userStoppedTyping();
    assert.deepEqual(none.transport.sent, []);
});

// MARK: - Read marks

test("the last item from somebody else is marked as read, once, two seconds later", () => {
    const chat = attached();
    chat.route(received("a"), imageAdded("b"), own("c"), { event: "callEvent", callEvent: { id: "e", kind: "completed" } });
    chat.scheduler.advance(1_999);
    assert.deepEqual(marks(chat), []);
    chat.scheduler.advance(1);
    assert.deepEqual(marks(chat), ["b"]);
    chat.people.setAtBottom(true);
    assert.deepEqual(chat.scheduler.waiting, []);
    chat.route(fileAdded("f"));
    chat.scheduler.advance(2_000);
    assert.deepEqual(marks(chat), ["b", "f"]);
});

test("nothing is marked that the reader did not have in view", () => {
    for (const method of ["setAtBottom", "setActive"]) {
        const chat = attached();
        chat.route(received("a"));
        chat.people[method](false);
        chat.scheduler.advance(5_000);
        assert.deepEqual(marks(chat), [], method);
        chat.people[method](true);
        chat.scheduler.advance(2_000);
        assert.deepEqual(marks(chat), ["a"], method);
    }
    const none = attached([]);
    none.route(received("a"));
    assert.deepEqual(none.scheduler.waiting, []);
    const deleted = attached();
    deleted.store.send("hi");
    deleted.route(received("a"));
    deleted.route(confirmed("a", "b"));
    deleted.scheduler.advance(2_000);
    assert.deepEqual(marks(deleted), [], "the id is not there any more");
});

test("a switch from inside the entry of a received item schedules no read mark", () => {
    const member = { event: "memberEvent", memberEvent: { id: "e1", kind: "joined", name: "A" } };
    for (const event of [received("b"), fileAdded("b"), imageAdded("b"), member]) {
        const chat = attached();
        chat.route(received("a"));
        chat.onNext("entry", () => chat.store.replaceTransport(new TestTransport("readReceipts")));
        chat.route(event);
        assert.deepEqual(chat.scheduler.waiting, [], event.event);
    }
});

// MARK: - Older items

test("older items are asked for once, and put in front", () => {
    const chat = attached();
    chat.route({ event: "connectionStateChanged", state: "connected" });
    chat.people.setNearTop(true);
    assert.deepEqual(chat.transport.sent, [], "there is no item to ask from");
    chat.route(received("c"));
    chat.people.setNearTop(true);
    chat.people.setNearTop(true);
    assert.deepEqual(chat.transport.sent, [{ command: "loadEarlier", beforeItemID: "c", limit: 50 }]);
    chat.changes.length = 0;
    chat.route(page(["a", "b"], true));
    assert.deepEqual([ids(chat), chat.changes[0]], [["a", "b", "c"], { kind: "added", index: 0, count: 2 }]);
    chat.people.setNearTop(true);
    assert.equal(chat.transport.sent[1].beforeItemID, "a");
    chat.route(page(["z", "a", "z"]));
    assert.deepEqual(ids(chat), ["z", "a", "b", "c"], "an item that is there already is not added again, nor one named twice");
    chat.people.setNearTop(true);
    assert.deepEqual([chat.transport.sent.length, chat.store.status.hasEarlier], [2, false]);
    const none = attached([]);
    none.route(received("a"));
    none.people.setNearTop(true);
    assert.deepEqual(none.transport.sent, []);
});

test("a lost connection takes a request for older items with it, and a page that still comes is put in", () => {
    for (const state of ["reconnecting", "offline"]) {
        const chat = attached();
        chat.route({ event: "connectionStateChanged", state: "connected" }, received("m1"));
        chat.people.setNearTop(true);
        chat.route({ event: "connectionStateChanged", state: "connected" });
        assert.equal(chat.store.status.isLoadingEarlier, true, state);
        chat.route({ event: "connectionStateChanged", state });
        assert.deepEqual([chat.store.status.isLoadingEarlier, chat.store.status.hasEarlier], [false, true], state);
        chat.route({ event: "connectionStateChanged", state: "connected" });
        chat.people.setNearTop(true);
        assert.equal(chat.transport.commands.filter((name) => name === "loadEarlier").length, 2, state);
        chat.route(page(["h1"], true), page(["h1"], true));
        assert.deepEqual(ids(chat), ["h1", "m1"], state);
        assert.equal(chat.store.status.isLoadingEarlier, false, state);
    }
});

test("older items are asked for only while there is a connection, and then for a reader who is still near the top", () => {
    const chat = attached();
    const state = (name) => chat.route({ event: "connectionStateChanged", state: name });
    const asked = () => chat.transport.commands.filter((name) => name === "loadEarlier").length;
    chat.route(received("m1"));
    for (const name of ["connecting", "reconnecting", "offline"]) {
        state(name);
        chat.people.setNearTop(true);
        assert.deepEqual([asked(), chat.store.status.isLoadingEarlier], [0, false], name);
    }
    state("connected");
    state("connected");
    assert.deepEqual([asked(), chat.store.status.isLoadingEarlier], [1, true]);
    state("offline");
    state("connected");
    assert.equal(asked(), 2, "the first answer went with the connection");
    chat.route(page([], true));
    chat.people.setNearTop(false);
    state("offline");
    state("connected");
    assert.equal(asked(), 2, "the reader has moved on");
    // Another conversation opens at its end.
    chat.people.setNearTop(true);
    chat.store.restore({ items: chat.store.items, plan: [] }, { prime: "resume" });
    state("connected");
    assert.equal(asked(), 3);
});

test("a transport that does not report its connection is asked for older items when it begins, for a reader near the top", () => {
    for (const action of ["replaceTransport", "close"]) {
        const chat = attached(["paging"]);
        chat.route(received("m1"));
        chat.people.setNearTop(true);
        const second = new TestTransport("paging");
        if (action === "close") chat.store.close();
        chat.store.attach(second);
        assert.deepEqual([second.commands, chat.store.status.isLoadingEarlier], [["loadEarlier"], true], action);
        const third = new TestTransport("paging", "reportsConnectionState");
        chat.store.attach(third);
        assert.deepEqual(third.commands, [], `${action}: not before it is connected`);
    }
});

test("a new message does not take an id from an older page", () => {
    const chat = attached();
    chat.route({ event: "messageReceived", message: { id: "user-6", role: "local", text: "from another device" } });
    chat.store.send("next");
    assert.equal(ids(chat).at(-1), "user-7");
    chat.route(page(["user-17", "error-3", "my-user-19"]));
    chat.store.send("hi");
    assert.equal(ids(chat).at(-1), "user-18");
    chat.route(confirmed("user-18", "user-30"));
    chat.store.send("again");
    assert.equal(ids(chat).at(-1), "user-31", "nor from an id the server gives");
});

// MARK: - The connection and the end of a session

test("the composer waits for the connection of a transport that reports it", () => {
    const { store, people, route } = attached();
    assert.equal(people.isConnectionReady, false);
    for (const [state, isReady] of [["connected", true], ["reconnecting", false], ["offline", false]]) {
        route({ event: "connectionStateChanged", state });
        assert.deepEqual([store.status.connectionState, people.isConnectionReady], [state, isReady]);
    }
    const none = attached([]);
    none.route({ event: "connectionStateChanged", state: "offline" });
    assert.equal(none.people.isConnectionReady, true);
});

test("a switch and a close forget what the session was about to do", () => {
    for (const action of ["replaceTransport", "close"]) {
        const chat = attached();
        chat.route(received("a"), typing(true, "b"), { event: "connectionStateChanged", state: "connected" });
        chat.people.setNearTop(true);
        chat.people.userTyped();
        assert.deepEqual([chat.scheduler.waiting.length, chat.store.status.isLoadingEarlier], [2, true]);
        const second = new TestTransport(...ALL);
        chat.store[action](second);
        const { typingParticipants, isLoadingEarlier, connectionState } = chat.store.status;
        assert.deepEqual([chat.scheduler.waiting, typingParticipants, isLoadingEarlier, connectionState], [[], [], false, "connecting"], action);
        if (action === "close") chat.store.attach(second);
        chat.people.userStoppedTyping();
        assert.deepEqual(second.sent, [], "it was never told that the user is typing");
        chat.people.userTyped();
        chat.route({ event: "connectionStateChanged", state: "connected" });
        assert.deepEqual(second.commands, ["setTyping", "loadEarlier"], "the reader is where they were");
    }
});

test("a new transport may have older items again, but not the same one after a close", () => {
    const chat = attached();
    chat.route(page([], false));
    chat.store.close();
    chat.store.attach(new TestTransport(...ALL));
    assert.equal(chat.store.status.hasEarlier, false);
    chat.store.replaceTransport(new TestTransport(...ALL));
    assert.equal(chat.store.status.hasEarlier, true);
});

test("the view is told of the capabilities of each transport", () => {
    const chat = attached(["reactions"]);
    chat.changes.length = 0;
    chat.store.replaceTransport(new TestTransport());
    assert.ok(chat.changes.some(({ name }) => name === "capabilities"));
    assert.equal(chat.people.canReact, false);
    chat.store.attach(new TestTransport("reactions"));
    chat.store.close();
    assert.deepEqual([chat.store.status.capabilities, chat.people.canReact], [{}, false]);
});

test("a transport whose capabilities cannot be read is attached with none", () => {
    const chat = make();
    const transport = new (class extends TestTransport { get capabilities() { throw new Error("no"); } })();
    chat.store.attach(transport);
    assert.deepEqual([chat.store.status.isConfigured, chat.store.status.capabilities, typeof transport.emit], [true, {}, "function"]);
    assert.ok(chat.logger.messages.some(({ level, message }) => level === "error" && message.includes("capabilities")));
});

// MARK: - An id that is there already, for what arrives in pieces
//
// The same cases as in ChatPeopleTests.swift.

const chatStart = (itemID, role = "remote") => ({ event: "messageStart", itemID, role });
const chatText = (itemID, text) => ({ event: "messageDelta", itemID, text });
const chatEnd = (itemID, stopReason = "end_turn") => ({ event: "messageEnd", itemID, stopReason });
const thought = (itemID, text) => ({ event: "thoughtDelta", itemID, text });
const shown = ({ store }) => store.items.map((item) => [itemID(item), (item.message ?? item).text, item.message?.isStreaming === true]);

test("a message that starts again is written anew in its place, and its text stays until the new one comes", () => {
    const chat = make();
    chat.store.attach(new TestTransport());
    chat.route(received("x", { text: "old" }), chatStart("x"));
    chat.scheduler.advance(100);
    assert.deepEqual(shown(chat), [["x", "old", true]]);
    chat.route(chatText("x", "new"), chatEnd("x"));
    assert.deepEqual(shown(chat), [["x", "new", false]]);
});

test("a message that starts again and gets no text keeps the old one", () => {
    const chat = make();
    chat.store.attach(new TestTransport());
    chat.route(received("x", { text: "old" }), chatStart("x"), chatText("y", "another")); // a flush looks at all that is open
    chat.scheduler.advance(100);
    chat.route({ event: "messageEnd", itemID: "x" });
    assert.deepEqual(shown(chat)[0], ["x", "old", false]);
});

test("text that comes after the whole message is dropped", () => {
    const chat = make();
    chat.store.attach(new TestTransport());
    chat.route(chatStart("x"), chatText("x", "who"), received("x", { text: "whole" }), chatText("x", "le"));
    chat.scheduler.advance(100);
    chat.route(chatEnd("x"));
    assert.deepEqual([shown(chat), chat.store.status.isStreaming], [[["x", "whole", false]], false]);
});

test("a message, thought or tool call with the id of another kind is dropped", () => {
    const chat = make();
    chat.store.attach(new TestTransport());
    chat.route(imageAdded("x"));
    const before = [[...chat.store.items], [...chat.entries]];
    chat.route(chatStart("x"), chatText("x", "a"), thought("x", "a"), { event: "toolCall", toolCall: call("x") });
    assert.equal(chat.store.status.isStreaming, false);
    chat.route(chatEnd("x"));
    assert.deepEqual([[...chat.store.items], chat.entries], before);
});

test("a thought that goes on after it was closed stays one, and is told again", () => {
    const chat = make();
    chat.store.attach(new TestTransport());
    chat.route(thought("t", "one"), { event: "permissionRequest", request: { id: "p", title: "Allow?", options: [] } }, thought("t", " two"));
    assert.deepEqual(shown(chat), [["t", "one", true]]);
    chat.route(chatStart("m", "agent"));
    assert.deepEqual(shown(chat), [["t", "one two", false], ["m", "", true]]);
    assert.deepEqual(chat.entryTypes(), ["thought t", "thought t"]);
});

test("text of a thought that comes after its turn is dropped", () => {
    const chat = make();
    chat.store.attach(new TestTransport());
    chat.route(thought("t", "one"), chatStart("m", "agent"), chatEnd("m"), thought("t", " two"));
    chat.scheduler.advance(100);
    assert.deepEqual([shown(chat)[0], chat.store.items.length, chat.store.status.isStreaming], [["t", "one", false], 2, false]);
});

test("an image of an agent takes the place of the one with its id, and is dropped for another kind", () => {
    const chat = make();
    chat.store.attach(new TestTransport());
    const image = (id, alt) => ({ event: "image", itemID: id, role: "remote", image: { url: "https://a.example/a.png", alt } });
    chat.route(image("x", "A"), image("x", "A"));
    assert.deepEqual([chat.store.items.length, chat.entryTypes()], [1, ["image x"]]);
    chat.route(image("x", "B"));
    assert.deepEqual([chat.store.items.map((item) => item.image.alt), chat.entries.at(-1).updated], [["B"], true]);
    chat.route(received("m"), image("m", "A"));
    assert.deepEqual([chat.store.items.map(({ type }) => type), chat.entryTypes()], [["image", "message"], ["image x", "image x", "message m"]]);
});

test("a streaming message that gets another id keeps its text and ends", () => {
    const chat = make();
    chat.store.attach(new TestTransport());
    chat.route(chatStart("x", "agent"), chatText("x", "one"), { event: "messageIDConfirmed", localID: "x", serverID: "y" });
    chat.scheduler.advance(100);
    assert.deepEqual(shown(chat), [["y", "one", true]]);
    chat.route(chatText("y", " two"), chatEnd("y"));
    assert.deepEqual([shown(chat), chat.entryTypes()], [[["y", "one two", false]], ["messageIdConfirmed y", "message y"]]);
});

test("a streaming message that the server has delivered already leaves no text behind", () => {
    const chat = make();
    chat.store.attach(new TestTransport());
    chat.route(chatStart("x", "agent"), chatText("x", "half"), received("y", { text: "whole" }), { event: "messageIDConfirmed", localID: "x", serverID: "y" });
    chat.route(chatText("x", "new"), chatEnd("x")); // the old id is free again
    assert.deepEqual(shown(chat), [["y", "whole", false], ["x", "new", false]]);
});

// MARK: - A tool call with an id that is there

const call = (id, more) => ({ id, title: "Read", kind: "read", status: "pending", contentText: "", ...more });
const calls = ({ store }) => store.items.map(({ toolCall }) => [toolCall.id, toolCall.title, toolCall.status]);
const toolCall = (...given) => ({ event: "toolCall", toolCall: call(...given) });
const update = (id, fields) => ({ event: "toolCallUpdate", update: { id, ...fields } });

test("a tool call that comes again while it is open takes its own place", () => {
    const chat = make();
    chat.store.attach(new TestTransport());
    chat.route(toolCall("t"), toolCall("u"), toolCall("t", { title: "Read again", status: "in_progress" }));
    assert.deepEqual(calls(chat), [["t", "Read again", "in_progress"], ["u", "Read", "pending"]]);
    chat.route(update("t", { status: "completed" }));
    assert.deepEqual([calls(chat)[0][2], chat.entryTypes()], ["completed", ["toolCall t"]]);
});

test("a tool call with the id of one that has ended gets a card of its own, and the updates go there", () => {
    const chat = make();
    chat.store.attach(new TestTransport());
    chat.route(toolCall("t"), update("t", { status: "completed" }), toolCall("t-2"), toolCall("t", { title: "Second" }));
    assert.deepEqual(calls(chat), [["t", "Read", "completed"], ["t-2", "Read", "pending"], ["t-3", "Second", "pending"]]);
    chat.route(toolCall("t", { title: "Second again" }), update("t", { status: "failed" }), update("t", { contentText: "late" }));
    assert.deepEqual(calls(chat)[2], ["t-3", "Second again", "failed"]);
    assert.deepEqual([chat.store.items[0].toolCall.contentText, chat.store.items[2].toolCall.contentText], ["", "late"]);
    chat.route(toolCall("t", { title: "Third" }));
    chat.route({ event: "permissionRequest", request: { id: "p", toolCallID: "t", title: "Allow?", options: [] } });
    assert.equal(chat.store.status.pendingPermissions[0].toolCallID, "t-4", "for the card that waits");
    chat.route(update("t", { status: "completed" }));
    assert.deepEqual(calls(chat)[3], ["t-4", "Third", "completed"]);
    assert.deepEqual(chat.entryTypes(), ["toolCall t", "toolCall t-3", "toolCall t-3", "toolCall t-4"]);
});

test("a call with the id the chat has given another one gets a card of its own too", () => {
    const chat = make();
    chat.store.attach(new TestTransport());
    chat.route(toolCall("t", { status: "completed" }), toolCall("t", { title: "Second" }), toolCall("t-2", { title: "Other" }));
    assert.deepEqual(calls(chat), [["t", "Read", "completed"], ["t-2", "Second", "pending"], ["t-2-2", "Other", "pending"]]);
    chat.route(update("t", { status: "completed" }), update("t-2", { status: "failed" }));
    assert.deepEqual(calls(chat).map(([, , status]) => status), ["completed", "completed", "failed"]);
});

test("another conversation or transport knows nothing of the ids given to such calls", () => {
    for (const begin of [
        (chat) => chat.store.restore({ items: [] }, {}),
        (chat) => chat.store.attach(new TestTransport()),
    ]) {
        const chat = make();
        chat.store.attach(new TestTransport());
        chat.route(toolCall("t", { status: "completed" }), toolCall("t", { status: "completed" }));
        begin(chat);
        const { length } = chat.store.items;
        chat.route(update("t", { contentText: "x" }));
        assert.deepEqual(chat.store.items.map((item) => item.toolCall.contentText), ["x", ""].slice(0, length));
    }
});
