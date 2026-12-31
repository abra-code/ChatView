// Tests for a chat between people on screen: where each item goes (src/ChatPlacement.js), its rows
// (src/view/ChatDualRows.js) and who is typing (src/view/ChatTypingRow.js). What its events do: chat-people.test.mjs.

import { test, beforeEach } from "node:test";
import assert from "node:assert/strict";
import { installChatPage, makeLogger, openTranscript, settled, shownText as textOf } from "./chat-page.mjs";
import { chatConfiguration } from "../src/ChatConfiguration.js";
import { ChatPlacement } from "../src/ChatPlacement.js";
import { ChatDates } from "../src/ChatText.js";

let page;
beforeEach(() => { page = installChatPage(); });

const NOON = Date.parse("2026-07-10T12:00:00Z");
const at = (minutes) => new Date(NOON + minutes * 60_000).toISOString();
const said = (id, fields) => ({ type: "message", message: { id, role: "remote", text: id, ...fields } });
const own = (id, fields) => said(id, { role: "local", ...fields });
const picture = (id, fields) => ({ type: "image", id, role: "remote", image: { url: "https://a.example/p.png", alt: "A cat" }, ...fields });
const file = (id, fields) => ({ type: "file", file: { id, role: "remote", name: "a.txt", kind: "file", transferStatus: "completed", ...fields } });
const ROSTER = [{ id: "me", name: "Me", isSelf: true },
    { id: "ann", name: "Ann Lee", avatarURL: "https://a.example/ann.png" }, { id: "bob", name: "Bob" }];

// MARK: - Where each item goes

const dates = new ChatDates({ locale: "en-US", timeZone: "UTC", now: () => NOON });
const configurationOf = (appearance) => chatConfiguration({ appearance: { alignment: "dual", ...appearance } }, makeLogger());
const placesOf = (items, participants = [], appearance = {}) => new ChatPlacement(configurationOf(appearance), dates).places(items, participants);
const each = (name, ...given) => placesOf(...given).map((place) => place[name]);

test("the user's side is that of the local role and of a participant who is the user", () => {
    const items = [said("a"), own("b"), said("c", { senderID: "me" }), said("d", { senderID: "ann" }), said("e", { senderID: "gone" })];
    assert.deepEqual(each("isOwn", items, ROSTER), [false, true, true, false, false]);
    assert.deepEqual(each("isFirstInRun", items, ROSTER), [true, true, false, true, true], "both ways to be the user are one sender");
    assert.deepEqual(each("sender", [said("a", { senderID: "bob" })], [...ROSTER, { id: "bob", name: "Another" }]), ["Bob"], "the first with an id");
});

test("a run has the name at its beginning, and the time and the avatar at its end", () => {
    const items = [0, 0.5, 5, 5].map((minutes, index) => said(`m${index}`, { senderID: "ann", timestamp: at(minutes) }));
    const places = placesOf(items, ROSTER, { showAvatars: true });
    assert.deepEqual(places.map(({ name, clock, hasAvatar }) => [name, clock?.replace(/\s/u, " "), hasAvatar]),
        [["Ann Lee", undefined, false], [undefined, "12:00 PM", true], ["Ann Lee", undefined, false], [undefined, "12:05 PM", true]]);
    assert.deepEqual(new Set(places.map(({ avatar }) => avatar)), new Set(["https://a.example/ann.png"]), "the room is kept in all of them");
    assert.deepEqual(each("clock", items, ROSTER, { showTimestamps: false }), [undefined, undefined, undefined, undefined]);
    assert.deepEqual(each("avatar", items, ROSTER), [undefined, undefined, undefined, undefined]);
});

test("the name is that of the message, of the participant or of the role", () => {
    const items = [said("a", { senderID: "ann", senderName: "Annie" }), said("b", { senderID: "bob", senderName: "" }), said("c"),
        said("d", { role: "agent" }), own("e")];
    assert.deepEqual(each("name", items, ROSTER), ["Annie", "Bob", undefined, "Agent", undefined]);
    assert.deepEqual(each("name", items, ROSTER, { showRoleLabels: false }), ["Annie", "Bob", undefined, "Agent", undefined], "in a group");
    assert.deepEqual(each("name", items, ROSTER.slice(0, 2), { showRoleLabels: false }), items.map(() => undefined), "not between two");
    assert.deepEqual(each("sender", items, ROSTER.slice(0, 2), { showRoleLabels: false }), ["Annie", "", "", "Agent", "You"]);
});

test("an avatar is that of the message or of the participant, and never the user's own", () => {
    const items = [said("a", { senderID: "ann" }), said("b", { senderID: "ann", avatarURL: "data:x" }),
        said("c", { senderID: "bob" }), own("d", { avatarURL: "data:y" })];
    assert.deepEqual(each("avatar", items, ROSTER, { showAvatars: true }), ["https://a.example/ann.png", "data:x", "", undefined]);
});

test("a new day has a line, also above an event, and what has no time does not count", () => {
    const joined = (id, minutes) => ({ type: "memberEvent", memberEvent: { id, kind: "joined", timestamp: at(minutes) } });
    const items = [said("a", { timestamp: at(-3000) }), said("b"), joined("c", -1440), { type: "system", id: "s", text: "x" },
        said("d", { timestamp: at(0) })];
    assert.deepEqual(each("day", items), [undefined, undefined, "Yesterday", undefined, "Today"]);
    assert.deepEqual(each("isLastInRun", items), [false, true, true, true, true], "an event ends a run");
});

test("the day of a moment is asked for once", () => {
    let asked = 0;
    const counting = {
        dayNumber: (moment) => { asked += 1; return dates.dayNumber(moment); },
        shortTime: (moment) => dates.shortTime(moment),
    };
    const placement = new ChatPlacement(configurationOf(), counting);
    const items = [said("a", { timestamp: at(0) }), said("b", { timestamp: at(1) })];
    placement.places(items, []);
    placement.places([...items], []);
    assert.equal(asked, 2);
});

// MARK: - The rows

const ALL = ["typing", "messageIdentity", "fileTransfer", "paging"];
const has = (node, name) => node.classList.contains(name);

/** A transcript between people. */
async function shown(items, { appearance, participants = [], ...properties } = {}) {
    const all = { appearance: { alignment: "dual", ...appearance }, ...properties };
    const chat = await openTranscript({ properties: all, capabilities: ALL, items, participants });
    chat.one = (name) => chat.list.querySelectorAll(name).filter(({ hidden }) => !hidden)[0];
    return chat;
}

test("what people send stands on two sides, and what nobody has said in the middle", async () => {
    const { rows, list } = await shown([said("hello", { senderName: "Ann" }), own("hi"), { type: "system", id: "s", text: "Note" },
        { type: "memberEvent", memberEvent: { id: "j", kind: "joined", subjectName: "Bob" } },
        { type: "callEvent", callEvent: { id: "k", kind: "missedIncoming" } }, { type: "callEvent", callEvent: { id: "l", kind: "completed" } },
        { type: "sessionEvent", sessionEvent: { id: "v", kind: "resumed", model: "x" } }, { type: "error", id: "e", text: "Oh" }]);
    assert.ok(has(list, "cv-dual"));
    assert.deepEqual(rows().map(textOf), ["Annhello", "hi", "Note", "Bob joined", "Missed call", "Call", "Resumed with x", "Oh"]);
    assert.deepEqual(rows().map((row) => [has(row, "cv-sent"), has(row, "cv-own")]),
        [[true, false], [true, true], ...Array(6).fill([false, false])]);
    assert.deepEqual(rows().map((row) => row.querySelectorAll(".cv-error").length), [0, 0, 0, 0, 1, 0, 0, 1]);
    assert.deepEqual(rows().map((row) => row.getAttribute("aria-label") ?? null).slice(0, 3), ["Ann", "You", null]);
});

test("thoughts and tool calls are not drawn, and no card stands for a call that is asked about", async () => {
    const chat = await shown([{ type: "thought", message: { id: "t", role: "agent", text: "hm" } },
        { type: "toolCall", toolCall: { id: "c", title: "Run", kind: "execute", status: "pending", contentText: "" } }]);
    assert.equal(chat.rows().length, 0);
    chat.store.state.set({ pendingPermissions: [{ id: "p", toolCallID: "c", options: [] }] });
    assert.equal(chat.view.call("c"), undefined);
    assert.deepEqual(chat.logger.messages.filter(({ level }) => level === "error"), []);
});

test("a row changes with its neighbors, and its text stays the same node", async () => {
    const chat = await shown([own("a", { timestamp: at(0), status: "sent" })]);
    const [box] = chat.list.querySelectorAll(".cv-bubble");
    assert.match(chat.texts()[0], /^a.*M?Sent$/);
    chat.store.state.append(own("b", { timestamp: at(0.5), status: "sending" }));
    await settled();
    assert.equal(chat.texts()[0], "a");
    chat.store.state.update(0, own("a", { timestamp: at(0), status: "sent", editedAt: at(1) }));
    assert.equal(chat.texts()[0], "a", "what is under a run is under its last message only");
    assert.match(chat.texts()[1], /Sending\u2026$/);
    assert.ok(chat.list.querySelectorAll(".cv-bubble")[0] === box);
    assert.deepEqual(chat.rows().map((row) => has(row, "cv-run")), [true, false]);
    chat.store.state.remove(1);
    await settled();
    assert.match(chat.texts()[0], /Sent$/);
});

test("the user's messages have the color and the name of their role, and room for avatars is kept beside the others", async () => {
    const roles = { local: { label: "", tint: "green" } };
    const chat = await shown([own("a"), said("b", { senderID: "ann" }), said("c", { senderID: "ann" })],
        { roles, appearance: { showAvatars: true } });
    assert.equal(chat.list.querySelectorAll(".cv-bubble")[0].style.getPropertyValue("--cv-i-tint"), "var(--cv-i-green)");
    assert.equal(chat.rows()[0].getAttribute("aria-label"), "You");
    const rooms = chat.list.querySelectorAll(".cv-avatar-room");
    assert.deepEqual(rooms.map(({ hidden, children }) => [hidden, children.length]), [[true, 0], [false, 0], [false, 1]]);
    assert.deepEqual(chat.rows().map((row) => has(row, "cv-has-avatars")), [false, true, true]);
});

test("the find looks through what is drawn here, and marks it", async () => {
    const joined = { type: "memberEvent", memberEvent: { id: "j", kind: "joined", subjectName: "Fox" } };
    const chat = await shown([joined, { type: "thought", message: { id: "t", role: "agent", text: "fox" } }]);
    globalThis.CSS = { highlights: new Map() };
    globalThis.Highlight = class extends Set {};
    const markedWords = async (query) => {
        chat.store.find.query = query;
        chat.store.find.settle();
        await settled();
        return [...CSS.highlights.get("rt-find-match")]
            .map(({ startContainer: { data }, startOffset, endOffset }) => data.slice(startOffset, endOffset));
    };
    await markedWords("fox");
    assert.equal(chat.store.find.hits.length, 1);
    assert.deepEqual([...CSS.highlights.get("rt-find-match")].map(({ startContainer, endOffset }) => [startContainer.data, endOffset]), [["Fox", 3]]);
    chat.store.state.append(file("f", { name: "my\u202Ecat.pdf", caption: "a **bat**" }));
    chat.store.state.append({ ...picture("p"), caption: "a rat" });
    for (const word of ["<U+202E>cat", "bat", "rat"]) assert.deepEqual(await markedWords(word), [word]);
    // A voice message shows no name, so nobody could be brought to one.
    chat.store.state.append(file("v", { kind: "voice", name: "gnu.m4a", caption: "gnu" }));
    assert.deepEqual([await markedWords("gnu"), chat.store.find.summary], [["gnu"], "1 of 1"]);
});

test("a name in a line cannot turn the words after it around", async () => {
    const event = (kind, fields) => ({ type: "memberEvent", memberEvent: { id: kind, kind, ...fields } });
    const chat = await shown([event("invited", { actorName: "\u202EAnn", subjectName: "Bob" }), event("renamed", { detail: "\u2067Club" }),
        event("roleChanged", {})]);
    const lines = chat.list.querySelectorAll(".cv-line");
    assert.deepEqual(chat.texts(), ["\u202EAnn invited Bob", "Someone changed the name to \u2067Club", "Someone is now updated"]);
    assert.deepEqual(lines.map((line) => line.querySelectorAll("bdi").map(textOf)),
        [["\u202EAnn", "Bob"], ["Someone", "\u2067Club"], ["Someone"]]);
});

test("a status is that of the user's own messages, and one that has failed is said inside a run too", async () => {
    const items = [own("a", { status: "failed" }), own("b", { status: "read" }), said("c", { status: "read" })];
    const chat = await shown(items);
    assert.deepEqual(chat.texts(), ["aFailed \u2013 tap to retry", "bRead", "c"]);
    const button = chat.one(".cv-failed");
    button.fire("click");
    await new Promise(setImmediate);
    assert.deepEqual([chat.store.items[0].message.status, chat.transport.commands], ["sending", ["resendMessage"]]);
    assert.equal(chat.texts()[0], "a");
    assert.deepEqual((await shown(items, { appearance: { showDeliveryStatus: false } })).texts(), ["a", "b", "c"]);
    const read = await shown(items, { readOnly: true });
    assert.deepEqual([read.texts()[0], read.list.querySelectorAll("button").length], ["aFailed", 0]);
});

test("the button of a message that has failed stays while other things change", async () => {
    const chat = await shown([own("a", { status: "failed" })]);
    const button = chat.one(".cv-failed");
    chat.store.state.append(said("b"));
    await settled();
    assert.ok(chat.one(".cv-failed") === button, "or the keyboard would lose it");
    const timed = await shown([own("a", { status: "failed", timestamp: at(0) })]);
    const [before] = timed.list.querySelectorAll(".cv-failed");
    timed.store.state.append(own("b", { timestamp: at(0.5) }));
    await settled();
    assert.equal(timed.texts()[0], "aFailed \u2013 tap to retry");
    assert.ok(timed.list.querySelectorAll(".cv-failed")[0] === before, "also when the time goes to a message after it");
});

test("the keyboard goes to the transcript when the button of a message that has failed goes", async () => {
    const chat = await shown([own("a", { status: "failed" })]);
    chat.one(".cv-failed").focus();
    chat.one(".cv-failed").fire("click");
    await settled();
    assert.ok(document.activeElement === chat.view.scroller);
    chat.store.state.update(0, own("a", { status: "failed" }));
    chat.one(".cv-failed").focus();
    chat.store.state.replaceAll([own("b")]);
    assert.ok(document.activeElement === chat.view.scroller, "and when it goes with all others");
});

test("a row whose place is the same is not touched", async () => {
    const items = [own("a", { timestamp: at(0) }), said("b", { senderID: "ann", timestamp: at(1) }), said("c", { senderID: "ann", timestamp: at(9) })];
    const chat = await shown(items, { participants: ROSTER });
    const labels = chat.rows().map((row) => {
        const counted = { count: 0 };
        const set = row.setAttribute.bind(row);
        row.setAttribute = (...given) => { counted.count += 1; return set(...given); };
        return counted;
    });
    chat.store.state.append(said("d", { senderID: "ann", timestamp: at(9.5) }));
    await settled();
    assert.deepEqual(labels.map(({ count }) => count > 0), [false, false, true], "only the one before the new message");
    assert.equal(chat.texts()[2], "Ann Leec", "without its time now");
});

test("an edited message says so, and a deleted one shows nothing of itself", async () => {
    const chat = await shown([said("a", { editedAt: at(1) }), own("b", { timestamp: at(0), editedAt: at(1) })]);
    assert.equal(chat.texts()[0], "a(edited)");
    assert.match(chat.texts()[1], /^b.+ \u00B7 \(edited\)$/);
    chat.store.find.query = "a";
    chat.store.find.settle();
    assert.equal(chat.store.find.hits.length, 1);
    chat.route({ event: "messageDeleted", itemID: "a" });
    await settled();
    assert.match(chat.texts()[0], /^Message deleted/);
    chat.store.state.update(0, said("a", { text: "back" }));
    await settled();
    assert.equal(chat.texts()[0], "back");
});

test("who the user is can become known later", async () => {
    const chat = await shown([said("a", { senderID: "me" })]);
    const isOwn = () => has(chat.rows()[0], "cv-own");
    assert.equal(isOwn(), false);
    chat.route({ event: "participantsChanged", participants: ROSTER });
    await settled();
    assert.equal(isOwn(), true);
});

test("a day and a name are drawn, and come at once with another conversation", async () => {
    const chat = await shown([]);
    chat.store.state.replaceAll([said("a", { timestamp: "2020-01-01T12:00:00Z" }),
        said("b", { senderName: "Ann", timestamp: "2020-02-01T12:00:00Z" })]);
    assert.match(chat.texts()[1], /2020Annb/);
    assert.equal(chat.list.querySelectorAll(".cv-day").filter(({ hidden }) => !hidden).length, 1);
});

test("an avatar has the initials, and the picture unless avatars are never loaded", async () => {
    const items = [said("a", { senderID: "ann" }), said("b", { senderID: "bob", avatarURL: "data:image/png;base64,AA==" }),
        said("c", { senderID: "3", senderName: " " }),
        said("d", { senderID: "4", senderName: "x", avatarURL: "file://server/a.png" }),
        said("e", { senderID: "5", senderName: "\u{1F98A}fox", avatarURL: "javascript:x" })];
    const seen = async (settings) => {
        const { list } = await shown(items, { appearance: { showAvatars: true }, participants: ROSTER, ...settings });
        return list.querySelectorAll(".cv-avatar").map((disc) => [disc.textContent + disc.children.map(textOf).join(""),
            ...disc.querySelectorAll("img").map(({ src }) => src.slice(0, 13))]);
    };
    const rest = [["B", "data:image/pn"], ["?"], ["X"], ["\u{1F98A}"]];
    const loaded = [["AL", "https://a.exa"], ...rest];
    assert.deepEqual(await seen({}), loaded);
    assert.deepEqual(await seen({ remoteAvatars: "automatic" }), loaded);
    assert.deepEqual(await seen({ remoteImages: "on-click" }), loaded, "the rule for the pictures of a message is not asked");
    assert.deepEqual(await seen({ remoteImages: "never" }), loaded);
    assert.deepEqual(await seen({ remoteAvatars: "never" }), [["AL"], ...rest]);
    assert.deepEqual(await seen({ remoteAvatars: "Never" }), [["AL"], ...rest], "a value that is not one of the two means never");

    const { list } = await shown(items, { appearance: { showAvatars: true }, participants: ROSTER });
    const [picture] = list.querySelectorAll("img");
    assert.equal(picture.referrerPolicy, "no-referrer");
    picture.fire("error");
    assert.deepEqual([list.querySelectorAll("img").length, list.querySelectorAll(".cv-avatar").length], [1, 5]);
});

test("a name has the same color as on the other platforms", async () => {
    const names = ["Ann Lee", "Bob", "", "\u00C9ric", "Alexandra Montgomery"];
    const items = names.map((senderName, index) => said(`m${index}`, { senderID: `${index}`, senderName }));
    const { list } = await shown(items, { appearance: { showAvatars: true } });
    assert.deepEqual(list.querySelectorAll(".cv-avatar").map(({ style }) => style.getPropertyValue("--cv-i-tint")),
        ["blue", "blue", "teal", "red", "orange"].map((name) => `var(--cv-i-${name})`), "as computed in Swift");
});

test("a picture stands on its side", async () => {
    const chat = await shown([{ type: "image", id: "i", role: "local", image: { url: "https://a.example/p.png", alt: "A cat" } }]);
    assert.ok(has(chat.rows()[0], "cv-own"));
    assert.match(chat.texts()[0], /A cat/);
    assert.equal(chat.list.querySelectorAll("img").length, 0, "and is not in the row before it has loaded");
});

// MARK: - Files and captions

test("a caption is in one box with its picture, and a picture alone has none", async () => {
    const chat = await shown([picture("i", { caption: "a **caption** ![x](https://b.example/x.png)" })], { remoteImages: "never" });
    const isBox = () => chat.list.querySelectorAll(".cv-bubble").length === 1;
    assert.ok(isBox());
    assert.match(chat.texts()[0], /A cat.*a caption .*b\.example/s);
    const frame = chat.list.querySelectorAll(".cv-picture")[0];
    chat.store.state.update(0, picture("i", { caption: "" }));
    assert.deepEqual([isBox(), /caption/.test(chat.texts()[0]), chat.list.querySelectorAll(".cv-picture")[0] === frame], [false, false, true]);
});

test("a file has its name, the size its sender says, and its caption", async () => {
    const files = [file("a", { sizeBytes: 12_345, caption: "for *you*" }), file("b", { sizeBytes: -1 }), file("c", { name: "gpj.\u202Eexe" }),
        file("d", { transferStatus: "pending", sizeBytes: 5 }), file("e", { transferStatus: "cancelled" })];
    const chat = await shown(files);
    assert.deepEqual(chat.texts(), ["a.txt12 KBfor you\n", "a.txt", "gpj.<U+202E>exe", "a.txt5 bytes \u00B7 Waiting\u2026", "a.txtCanceled"]
        .map((text) => text.trim()));
    assert.deepEqual(chat.list.querySelectorAll(".cv-file-name").map(({ dir }) => dir), files.map(() => "ltr"));
    assert.equal(chat.list.querySelectorAll("a").length, 0);
    const parts = [".cv-file-detail", ".cv-file-transfer"].map((name) => chat.list.querySelectorAll(name)[1].hidden);
    assert.deepEqual(parts, [true, true], "what is empty takes no room");
    const caption = () => chat.list.querySelectorAll(".cv-sent-caption");
    const [before] = caption()[0].children;
    chat.store.state.update(0, file("a", { sizeBytes: 9, caption: "for *you*" }));
    assert.ok(caption()[0].children[0] === before, "or a selection in it would go");
    chat.store.state.update(0, file("a"));
    assert.equal(caption().length, 0);
});

test("only an address of the web opens, once the file has arrived, and its server is named", async () => {
    const chat = await shown([]);
    const linkOf = (url, more) => {
        chat.store.state.replaceAll([file("a", { url, ...more })]);
        const [link] = chat.list.querySelectorAll("a");
        return link && [link.href, link.target, link.rel, textOf(chat.one(".cv-file-detail"))];
    };
    const opens = (href, host) => [href, "_blank", "noopener noreferrer", host];
    assert.deepEqual(linkOf("https://f.example/a.txt"), opens("https://f.example/a.txt", "f.example"));
    assert.deepEqual(linkOf("HTTP://bank.example@f.example:81/a"), opens("http://f.example:81/a", "f.example:81"));
    assert.deepEqual(linkOf("https://me:secret@f.example/a"), opens("https://f.example/a", "f.example"));
    for (const url of ["file:///etc/hosts", "javascript:alert(1)", "data:text/html,x", "blob:https://f.example/1", "mailto:a@b.c", "a.txt",
        "//f.example/a", undefined]) {
        assert.equal(linkOf(url), undefined, url);
    }
    for (const transferStatus of ["pending", "transferring", "failed", "cancelled"]) {
        assert.equal(linkOf("https://f.example/a.txt", { transferStatus }), undefined, transferStatus);
    }
});

test("a transfer shows how far it has come, and can be canceled where the transport can do it", async () => {
    const chat = await shown([file("a", { transferStatus: "transferring", progress: 0.256, sizeBytes: 1000 })]);
    const [bar] = chat.list.querySelectorAll(".cv-progress");
    const seen = () => [textOf(chat.one(".cv-file-detail")), bar.children[0].style.width, bar.getAttribute("aria-valuenow")];
    assert.deepEqual(seen(), ["1 KB \u00B7 25%", "25%", "25"]);
    const button = chat.one(".cv-file-cancel");
    for (const [progress, shownPart] of [[0.9, "90%"], [7, "100%"], [-1, "0%"]]) {
        chat.route({ event: "fileProgress", itemID: "a", transferStatus: "transferring", progress });
        assert.deepEqual(seen().slice(0, 2), [`1 KB \u00B7 ${shownPart}`, shownPart]);
    }
    assert.ok(chat.one(".cv-file-cancel") === button, "or the keyboard would lose it");
    assert.ok(has(chat.list, "cv-can-cancel"));
    button.fire("click");
    assert.deepEqual(chat.transport.commands, ["cancelFileTransfer"]);
    chat.store.state.set({ capabilities: {} });
    assert.ok(!has(chat.list, "cv-can-cancel"));
    chat.route({ event: "fileProgress", itemID: "a", transferStatus: "completed" });
    assert.equal(chat.texts()[0], "a.txt1 KB");
});

test("a transfer that has failed can be tried again, and not in a conversation that is only shown", async () => {
    const chat = await shown([file("a", { transferStatus: "failed" })]);
    assert.equal(chat.texts()[0], "a.txtTransfer failed \u2013 tap to retry");
    chat.one("button").fire("click");
    await new Promise(setImmediate);
    assert.deepEqual([chat.transport.commands, chat.store.items[0].file.transferStatus], [["resendMessage"], "transferring"]);
    const read = await shown([file("a", { transferStatus: "failed" }), file("b", { transferStatus: "transferring" })], { readOnly: true });
    assert.deepEqual([read.texts(), read.list.querySelectorAll("button").length], [["a.txtTransfer failed", "a.txt0%"], 0]);
});

/** Voice messages, and the sounds that were asked for. */
async function withVoices(...items) {
    const sounds = [];
    globalThis.Audio = class {
        currentTime = 0;
        listeners = {};
        constructor(address) { Object.assign(this, { address, isOn: false, isFetching: true }); sounds.push(this); }
        addEventListener(name, listener) { this.listeners[name] = listener; }
        play() { this.isOn = true; return new Promise((_, reject) => { this.reject = reject; }); }
        pause() { this.isOn = false; }
        removeAttribute() { this.address = undefined; }
        load() { this.isFetching = this.address !== undefined; } // without a source the download stops, as in a browser
        go(currentTime) { this.currentTime = currentTime; this.listeners.timeupdate(); }
    };
    const chat = await shown(items);
    chat.sounds = sounds;
    chat.on = () => sounds.map(({ isOn }) => isOn);
    chat.buttons = () => chat.list.querySelectorAll("button");
    chat.press = (index) => chat.buttons()[index].fire("click");
    return chat;
}
const voice = (id, fields) => file(id, { kind: "voice", durationSeconds: 65, url: `https://f.example/${id}.m4a`, ...fields });

test("a voice message is loaded and heard after a click, one at a time", async () => {
    const chat = await withVoices(voice("a"), voice("b", { durationSeconds: undefined }));
    const [button] = chat.buttons();
    assert.deepEqual([chat.texts(), chat.sounds.length], [["1:05 \u00B7 f.example", "Voice message \u00B7 f.example"], 0]);
    assert.equal(button.getAttribute("aria-label"), "Play, loads from f.example");
    chat.press(0);
    assert.deepEqual([chat.sounds[0].address, chat.on(), button.getAttribute("aria-label")], ["https://f.example/a.m4a", [true], "Stop"]);
    chat.sounds[0].duration = 60;
    chat.sounds[0].go(30.9);
    assert.equal(chat.texts()[0], "0:30 / 1:05 \u00B7 f.example");
    assert.equal(chat.list.querySelectorAll(".cv-progress")[0].children[0].style.width, "52%", "of the length it really has");
    chat.press(1);
    assert.deepEqual([chat.on(), chat.texts()[0], button.getAttribute("aria-label")],
        [[false, true], "1:05 \u00B7 f.example", "Play, loads from f.example"]);
    chat.sounds[0].go(31);
    assert.equal(chat.texts()[0], "1:05 \u00B7 f.example", "what is heard no more says nothing more");
    chat.sounds[1].go(2);
    assert.equal(chat.texts()[1], "0:02 \u00B7 f.example");
    chat.press(1);
    assert.deepEqual([chat.on(), chat.sounds.length, chat.sounds[1].address], [[false, false], 2, undefined], "a second click stops it");
    assert.deepEqual(chat.sounds.map(({ isFetching }) => isFetching), [false, false], "and what is still to be loaded is not");
    chat.press(0);
    chat.sounds[2].listeners.ended();
    assert.deepEqual([chat.on().at(-1), button.getAttribute("aria-label")], [false, "Play, loads from f.example"]);
});

test("a voice message that cannot be played says so, until it is tried again", async () => {
    const chat = await withVoices(voice("a"));
    chat.press(0);
    chat.sounds[0].reject(new Error("no"));
    await settled();
    assert.equal(chat.texts()[0], "1:05 \u00B7 f.example \u00B7 Cannot be played");
    chat.press(0);
    assert.equal(chat.texts()[0], "1:05 \u00B7 f.example");
    chat.sounds[0].listeners.error();
    assert.deepEqual(chat.on(), [false, true], "an old sound does not end the new one");
    chat.press(0);
    chat.sounds[1].reject(new Error("stopped"));
    await settled();
    assert.equal(chat.texts()[0], "1:05 \u00B7 f.example", "to stop it is no failure");
    chat.press(0);
    chat.sounds[2].listeners.error();
    chat.store.state.update(0, voice("a", { url: "https://f.example/other.m4a" }));
    assert.equal(chat.texts()[0], "1:05 \u00B7 f.example", "nor is it one of another file");
});

test("a voice message without an address of the web, or on its way, has no button to hear it", async () => {
    const chat = await withVoices(voice("a", { url: "file:///a.m4a" }), voice("b", { url: undefined, durationSeconds: -5 }),
        voice("c", { transferStatus: "failed" }));
    assert.deepEqual(chat.texts(), ["1:05", "Voice message", "1:05Transfer failed \u2013 tap to retry"]);
    assert.equal(chat.list.querySelectorAll("button").length, 1);
});

test("a voice message is not heard any more when its row, its file or the chat goes", async () => {
    const chat = await withVoices(voice("a"), voice("b"));
    const last = () => chat.on().at(-1);
    chat.press(0);
    chat.store.state.append(said("c"));
    chat.store.state.update(1, voice("b", { caption: "x" }));
    chat.store.state.update(0, voice("a", { caption: "x" }));
    assert.equal(last(), true);
    chat.store.state.update(0, voice("a", { url: "https://f.example/other.m4a" }));
    assert.equal(last(), false);
    chat.press(0);
    chat.store.state.remove(0);
    assert.equal(last(), false);
    chat.press(0);
    chat.view.removed();
    assert.equal(last(), false);
    chat.press(0);
    chat.store.state.replaceAll([]);
    assert.deepEqual([last(), chat.sounds.length], [false, 4]);
});

// MARK: - Older messages

/** A chat with a layout: each row has 100 points and 20 for its name, the line above them 25, and the view 400. */
async function laidOut(count, properties) {
    const chat = await shown([], properties);
    chat.scroller = chat.view.scroller;
    const line = () => chat.scroller.children.filter((node) => has(node, "cv-earlier"));
    const heightOf = (row) => 100 + (row.querySelectorAll(".cv-sender").some(({ hidden }) => !hidden) ? 20 : 0);
    const topOf = (rows) => line().length * 25 + rows.reduce((height, row) => height + heightOf(row), 0);
    const content = () => topOf(chat.rows());
    let place = 0;
    chat.scroller.clientHeight = 400;
    Object.defineProperty(chat.scroller, "scrollTop", {
        configurable: true, get: () => place, set: (top) => { place = Math.max(0, Math.min(top, content() - chat.scroller.clientHeight)); },
    });
    Object.defineProperty(chat.scroller, "scrollHeight", { configurable: true, get: () => Math.max(chat.scroller.clientHeight, content()) });
    chat.overflow = "auto";
    globalThis.getComputedStyle = () => ({ overflowY: chat.overflow });
    const topOfRow = (row) => topOf(chat.rows().slice(0, chat.rows().indexOf(row))) - place;
    chat.topOf = (id) => topOfRow(chat.rows()[chat.store.items.findIndex(({ message }) => message.id === id)]);
    const { insertBefore } = chat.list;
    chat.list.insertBefore = (row, next) => {
        const box = (top, height) => ({ top, height, bottom: top + height });
        const inside = (node) => node.children.forEach((child) => { child.getBoundingClientRect = () => box(0, 0); inside(child); });
        inside(row);
        row.getBoundingClientRect = () => (row.hidden ? box(0, 0) : box(topOfRow(row), heightOf(row))); // display: none
        chat.wasAnchored = has(chat.scroller, "cv-scroller-anchored");
        return insertBefore.call(chat.list, row, next);
    };
    chat.scroller.getBoundingClientRect = () => ({ top: 0 });
    chat.list.getBoundingClientRect = () => ({ top: line().length * 25 - place });
    chat.frame = () => page.resized(chat.scroller);
    chat.scrollTo = (top) => { chat.scroller.scrollTop = top; chat.scroller.fire("scroll"); };
    chat.isLoading = () => line().length === 1;
    chat.page = (first, length, hasMore = true) => chat.route({ event: "historyPage", hasMore, items: messages(first, length) });
    chat.asked = () => chat.transport.commands.filter((name) => name === "loadEarlier").length;
    chat.store.state.set({ connectionState: "connected" });
    for (const item of messages(100, count)) chat.store.state.append(item);
    await settled();
    return chat;
}
const messages = (first, length) => Array.from({ length }, (_, index) => said(`m${first + index}`, { senderID: "ann", senderName: "Ann" }));

const BROWSERS = ["a browser", "a browser that never keeps the place"];
for (const browser of BROWSERS) test(`older messages are asked for near the top, in ${browser}`, async (t) => {
    if (browser !== "a browser") globalThis.CSS = { supports: () => false };
    t.after(() => { delete globalThis.CSS; });
    const chat = await laidOut(10);
    chat.frame();
    assert.deepEqual([chat.scroller.scrollTop, chat.asked()], [620, 0]);
    chat.scrollTo(201);
    assert.equal(chat.asked(), 0);
    chat.scrollTo(200);
    assert.deepEqual([chat.asked(), chat.isLoading(), chat.scroller.scrollTop], [1, true, 225], "the line comes above what is read");
    const before = chat.topOf("m102");
    chat.page(90, 10);
    assert.deepEqual([chat.topOf("m102"), chat.isLoading(), chat.rows().length], [before, false, 20]);
    assert.deepEqual([chat.wasAnchored, has(chat.scroller, "cv-scroller-anchored")], [false, true], "or the browser would move it too");
    chat.frame();
    assert.deepEqual([chat.asked(), chat.topOf("m102")], [1, before], "the top is far again");
    chat.scrollTo(0);
    assert.deepEqual([chat.asked(), chat.scroller.scrollTop], [2, 0], "at the very top the line is seen");
    const first = chat.topOf("m91");
    chat.page(89, 1);
    assert.equal(chat.topOf("m91"), first, "also there, where a browser would not do it");
    assert.equal(chat.asked(), 2, "not before it is drawn");
    chat.frame();
    assert.equal(chat.asked(), 3, "a short page leaves the top near");
    chat.route({ event: "historyPage", hasMore: false, items: [] });
    chat.frame();
    assert.deepEqual([chat.asked(), chat.isLoading()], [3, false]);
});

test("a chat that does not fill its view asks for older messages, and stays at its end", async () => {
    const chat = await laidOut(2);
    chat.overflow = "visible";
    chat.frame();
    assert.equal(chat.asked(), 0, "its stylesheet is still to come");
    chat.overflow = "auto";
    chat.frame();
    assert.equal(chat.asked(), 1);
    chat.page(90, 10);
    chat.frame();
    assert.deepEqual([chat.scroller.scrollTop, chat.asked(), has(chat.scroller, "cv-scroller-anchored")], [820, 1, false]);
    const hidden = await laidOut(2);
    hidden.scroller.clientHeight = 0;
    hidden.frame();
    assert.equal(hidden.asked(), 0, "nobody sees it");
});

test("a page that brings nothing is not followed by another request, also when the view moves for its line", async () => {
    const chat = await laidOut(10);
    chat.frame();
    chat.scrollTo(100);
    assert.deepEqual([chat.asked(), chat.scroller.scrollTop], [1, 125]);
    chat.route({ event: "historyPage", hasMore: true, items: [] });
    assert.equal(chat.scroller.scrollTop, 100, "the line has gone");
    chat.scroller.fire("scroll"); // as a browser does for that move
    chat.frame();
    chat.scrollTo(110);
    assert.equal(chat.asked(), 1);
    chat.scrollTo(300);
    chat.scrollTo(100);
    assert.equal(chat.asked(), 2, "until the reader comes near the top again");
    chat.route({ event: "historyPage", hasMore: true, items: messages(100, 2) });
    chat.scroller.fire("scroll");
    chat.frame();
    assert.equal(chat.asked(), 2, "items that are there already are nothing either");
    chat.route({ event: "connectionStateChanged", state: "offline" });
    chat.route({ event: "connectionStateChanged", state: "connected" });
    assert.equal(chat.asked(), 3, "or the connection comes back");
    chat.page(90, 1);
    assert.equal(chat.scroller.scrollTop, 200, "the top is near still");
    chat.frame();
    assert.equal(chat.asked(), 4, "or a page has come");
});

test("another conversation is asked for, also when it begins with the same message", async () => {
    const chat = await laidOut(2);
    chat.frame();
    chat.route({ event: "historyPage", hasMore: true, items: [] });
    chat.frame();
    assert.equal(chat.asked(), 1);
    chat.store.restore({ items: messages(100, 2) }, {});
    chat.frame();
    assert.equal(chat.asked(), 2);
});

test("a view that is not shown does not ask, and asks again when it is", async () => {
    const chat = await laidOut(10);
    chat.frame();
    chat.scrollTo(100);
    chat.route({ event: "historyPage", hasMore: true, items: [] });
    chat.scroller.clientHeight = 0;
    chat.frame();
    chat.route({ event: "connectionStateChanged", state: "offline" });
    chat.route({ event: "connectionStateChanged", state: "connected" });
    assert.equal(chat.asked(), 1, "nobody sees it, and the place of a reader could not be kept");
    chat.scroller.clientHeight = 400;
    chat.frame();
    assert.equal(chat.asked(), 2);
});

test("what is read stays in its place when the row after the first is one that is not drawn", async () => {
    const chat = await laidOut(0);
    chat.store.state.append(said("m100"));
    chat.store.state.append({ type: "thought", message: { id: "t", role: "agent", text: "hm" } });
    for (const item of messages(101, 9)) chat.store.state.append(item);
    await settled();
    chat.frame();
    chat.scrollTo(150);
    const before = chat.topOf("m103");
    chat.page(90, 10);
    assert.equal(chat.topOf("m103"), before);
});

test("a single message that is longer than the view stays in its place too", async () => {
    const chat = await laidOut(1);
    chat.scroller.clientHeight = 50;
    chat.frame();
    chat.scrollTo(10);
    const before = chat.topOf("m100");
    chat.page(90, 10);
    assert.equal(chat.topOf("m100"), before);
});

test("the line for older messages goes with the connection and with the conversation, and an agent's chat has none", async () => {
    const chat = await laidOut(10);
    chat.store.state.set({ capabilities: { ...chat.store.status.capabilities, reportsConnectionState: true } });
    const offline = { event: "connectionStateChanged", state: "offline" };
    for (const action of [() => chat.route(offline), () => chat.store.restore({ items: messages(1, 9) }, {})]) {
        chat.route({ event: "connectionStateChanged", state: "connected" });
        chat.frame();
        chat.scrollTo(100);
        assert.ok(chat.isLoading());
        action();
        assert.ok(!chat.isLoading());
    }
    const single = await laidOut(10, { appearance: { alignment: "single" } });
    single.frame();
    single.scrollTo(0);
    assert.equal(single.asked(), 0);
});

// MARK: - Typing

test("who is typing is shown at the end, before the sign that an answer is awaited", async () => {
    const chat = await shown([said("a")]);
    const typing = (senderID, senderName, isTyping = true) => ({ event: "typingChanged", isTyping, senderID, senderName });
    const last = () => textOf(chat.rows().at(-1));
    chat.route(typing("x"));
    assert.equal(chat.rows().length, 2);
    assert.equal(last(), "", "only the dots");
    chat.route(typing("ann", "Ann"));
    assert.equal(last(), "Ann is typing\u2026");
    chat.route(typing("bob", "\u202EBob"));
    assert.equal(last(), "Ann and \u202EBob are typing\u2026");
    assert.deepEqual(chat.list.querySelectorAll("bdi").length, 2);
    chat.route(typing("cy", "Cy"));
    assert.equal(last(), "Several people are typing\u2026");
    chat.store.state.append(said("b"));
    await settled();
    assert.equal(last(), "Several people are typing\u2026");
    chat.store.state.set({ awaitingReply: true });
    chat.scheduler.advance(2_000);
    chat.route(typing("cy", "Cy", false), typing("bob", "", false), typing("ann", "", false), typing("x", "", false));
    assert.equal(chat.list.querySelectorAll(".cv-typing").length, 0);
    chat.route(typing("ann", "Ann"));
    assert.ok(has(chat.rows().at(-2), "cv-typing"));
    chat.store.state.append(said("c"));
    assert.ok(has(chat.rows().at(-2), "cv-typing"), "and what comes goes before both");
});

test("in the other alignment nothing of this is drawn", async () => {
    const chat = await shown([own("a", { status: "failed", timestamp: at(0) })], { appearance: { alignment: "single" } });
    chat.route({ event: "typingChanged", isTyping: true, senderID: "x" });
    assert.deepEqual([chat.texts(), has(chat.list, "cv-dual")], [["Youa"], false]);
});
