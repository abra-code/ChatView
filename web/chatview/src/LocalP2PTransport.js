// The `local-p2p` transport: a conversation between people without a wire, from a script, for demos and tests. It has
// everything there is between people: names, reactions, an edit, a picture, a file, a voice message, older messages, and
// somebody who answers. A port of LocalP2PTransport.swift of the ChatView package.
//
// Settings: `scenario` is "people" (the default: two of them) or "group" (four, with a member who joins, a new name and a
// missed call). `stepMs` is the time of one step of the script, 700 by default. With 0 all of it happens at once, and
// nobody writes before the user does.
//
// What happens while the chat is open has the time of the clock, as the user's own messages have.
//
// OTHERWISE THAN IN SWIFT: a reaction leaves those of the others. A page of older messages ends at the item the chat asks
// for, so one that is asked for twice is the same. Ids that the transcript has already are not used again.

import { firstCharacters } from "./ChatDiffView.js";
import { ChatScheduler } from "./ChatScheduler.js";
import { formatTimestamp, parseTimestamp } from "./ChatTimestamp.js";
import { ChatTransport } from "./ChatTransport.js";
import { sampleImage } from "./LocalChatTransport.js";

const THUMB = "\u{1F44D}";
const HEART = "\u2764\uFE0F";
const PEER = { senderID: "alex", senderName: "Alex" };
const HISTORY_LENGTH = 200;

export class LocalP2PTransport extends ChatTransport {
    #isGroup;
    #step;
    #scheduler;
    #emit = null;
    #count = 0;
    #reserved = new Set();
    #reactions = new Map(); // by the id of the item
    #waiting = new Set();   // the keys of the timers

    constructor(config, scheduler = new ChatScheduler()) {
        super();
        const settings = typeof config?.settings === "object" && config.settings !== null ? config.settings : {};
        this.#isGroup = settings.scenario === "group";
        this.#step = Number.isFinite(settings.stepMs) ? Math.max(0, Math.trunc(settings.stepMs)) : 700;
        this.#scheduler = scheduler;
    }

    get capabilities() {
        return {
            paging: true, typing: true, reactions: true, editing: true, deletion: true, replies: true, readReceipts: true,
            fileTransfer: true, messageIdentity: true, reportsConnectionState: true,
        };
    }

    start(emit) {
        this.#emit = emit;
        emit({ event: "sessionReady", sessionID: "local-p2p", configOptions: [] });
        this.#emit?.({ event: "participantsChanged", participants: this.#isGroup ? [...PEOPLE, ...OTHERS] : PEOPLE });
        this.#emit?.({ event: "connectionStateChanged", state: "connected" });
        for (const event of seed(this.#isGroup)) {
            const { id, reactions } = event.message ?? event.item ?? event.file ?? event.memberEvent ?? event.callEvent;
            if (reactions) this.#reactions.set(id, reactions);
            if (!this.#reserved.has(id)) this.#emit?.(event); // a chat that comes back into the page has it still
        }
        if (this.#step > 0) this.#play([2, () => this.#peerTypes(true)], [1, () => this.#peerWrites("Anyway - talk later!")]);
    }

    send(command) {
        if (!this.#emit) return;
        const { itemID } = command;
        switch (command.command) {
            case "prompt": // of a chat that sends no ids of its own
                this.#answer(command.text, this.#newID("user"));
                break;
            case "sendMessage":
                this.#answer(command.text, command.localID);
                break;
            case "toggleReaction":
                this.#react(itemID, command.emoji, command.add);
                break;
            case "editMessage":
                this.#emit?.({ event: "messageEdited", itemID, newText: command.newText, editedAt: this.#now() });
                break;
            case "deleteMessage":
                this.#emit?.({ event: "messageDeleted", itemID });
                break;
            case "resendMessage":
                this.#emit?.({ event: "messageStatusChanged", itemID, status: "sending" });
                this.#play([1, () => this.#emit?.({ event: "messageStatusWatermark", status: "delivered", upToItemID: itemID })]);
                break;
            case "loadEarlier": {
                const page = historyPage(command.beforeItemID, command.limit);
                this.#play([1, () => this.#emit?.({ event: "historyPage", ...page })]);
                break;
            }
            case "cancelFileTransfer":
                this.#emit?.({ event: "fileProgress", itemID, transferStatus: "cancelled" });
                break;
            default: // markRead and setTyping: nobody is there to see it
        }
    }

    stop() {
        for (const key of this.#waiting) this.#scheduler.cancel(key);
        this.#waiting.clear();
        this.#emit = null;
    }

    reserveIDs(ids) {
        for (const id of ids) this.#reserved.add(id);
    }

    // MARK: The script

    /** Each `[steps, action]` after the one before it, until somebody stops it, which can be from inside of an event. */
    #play([steps, action], ...rest) {
        if (!this.#emit) return;
        const next = () => {
            action();
            if (rest.length > 0) this.#play(...rest);
        };
        if (this.#step === 0) return next();
        const key = Symbol("step");
        this.#waiting.add(key);
        this.#scheduler.schedule(key, steps * this.#step, () => {
            this.#waiting.delete(key);
            next();
        });
    }

    // The message has the id of the server first, and only that one from then on.
    #answer(text, localID) {
        const itemID = this.#newID("srv");
        const status = (name) => this.#emit?.({ event: "messageStatusChanged", itemID, status: name });
        this.#emit?.({ event: "messageIDConfirmed", localID, serverID: itemID });
        this.#play(
            [1, () => status("sent")],
            [1, () => { status("delivered"); this.#peerTypes(true); }],
            [2, () => this.#peerWrites(answerTo(text))],
            [1, () => this.#emit?.({ event: "messageStatusWatermark", status: "read", upToItemID: itemID })],
        );
    }

    #peerTypes(isTyping) {
        this.#emit?.({ event: "typingChanged", isTyping, ...PEER });
    }

    #peerWrites(text) {
        this.#peerTypes(false);
        this.#emit?.({ event: "messageReceived", message: peerMessage(this.#newID("peer"), text, this.#now()) });
    }

    #react(itemID, emoji, add) {
        const before = this.#reactions.get(itemID) ?? [];
        const others = before.map((one) => (one.emoji === emoji && one.mine ? { ...one, count: one.count - 1, mine: false } : one));
        const reactions = !add ? others : others.some((one) => one.emoji === emoji)
            ? others.map((one) => (one.emoji === emoji ? { ...one, count: one.count + 1, mine: true } : one))
            : [...others, { emoji, count: 1, mine: true }];
        this.#reactions.set(itemID, reactions.filter(({ count }) => count > 0));
        this.#emit?.({ event: "reactionsChanged", itemID, reactions: this.#reactions.get(itemID) });
    }

    #newID(prefix) {
        do this.#count += 1; while (this.#reserved.has(`${prefix}-${this.#count}`));
        return `${prefix}-${this.#count}`;
    }

    #now() {
        return formatTimestamp(this.#scheduler.now());
    }
}

// MARK: - What the script says

const PEOPLE = [{ id: "me", name: "You", isSelf: true }, { id: PEER.senderID, name: PEER.senderName }];
const OTHERS = [{ id: "sam", name: "Sam" }, { id: "jordan", name: "Jordan" }];

// The conversation from before has always the same times, so that pictures of a demo can be compared.
const BASE = parseTimestamp("2026-07-10T15:00:00Z");
const stamp = (daysAgo, minute) => formatTimestamp(BASE - daysAgo * 86_400_000 + minute * 60_000);

const peerMessage = (id, text, timestamp, more) => ({ id, role: "remote", text, isStreaming: false, ...PEER, timestamp, ...more });
const ownMessage = (id, text, timestamp, more) => ({ id, role: "local", text, isStreaming: false, senderID: "me", timestamp, ...more });

function answerTo(text) {
    if (text.includes("?")) return "Good question - let me check and get back to you.";
    return `Got it: \u201C${firstCharacters(text.trim(), 80)}\u201D. Sounds good!`;
}

function seed(isGroup) {
    const message = (value) => ({ event: "messageReceived", message: value });
    const file = (value) => ({ event: "fileAdded", file: { role: "remote", ...PEER, transferStatus: "completed", ...value } });
    const onlyGroup = (...events) => (isGroup ? events : []);
    return [
        ...onlyGroup({ event: "memberEvent", memberEvent: { id: "ev-join-1", timestamp: stamp(1, 0), kind: "joined", subjectName: "Sam" } }),
        message(peerMessage("seed-1", "Hey! Are we still on for tomorrow?", stamp(1, 1))),
        message(peerMessage("seed-2", "I found a great spot for lunch.", stamp(1, 1), { reactions: [{ emoji: THUMB, count: 1, mine: true }] })),
        {
            event: "imageAdded",
            item: {
                id: "photo-1", role: "remote", ...PEER, timestamp: stamp(1, 2), image: { ...sampleImage("lunch-spot"), alt: "The lunch spot" },
                caption: "This one - the patio is *great*.", reactions: [{ emoji: HEART, count: 1, mine: true }],
            },
        },
        message(ownMessage("seed-3", "Yes! Sounds perfect.", stamp(0, 0), { status: "read" })),
        message(ownMessage("seed-4", "Let me double-check the time.", stamp(0, 1), { status: "delivered", editedAt: stamp(0, 2) })),
        ...onlyGroup(
            { event: "callEvent", callEvent: { id: "call-1", timestamp: stamp(0, 3), kind: "missedIncoming", isVideo: true } },
            {
                event: "memberEvent",
                memberEvent: { id: "ev-rename-1", timestamp: stamp(0, 4), kind: "renamed", actorName: PEER.senderName, detail: "Weekend Trip" },
            },
        ),
        file({
            id: "file-1", timestamp: stamp(0, 5), name: "itinerary.pdf", sizeBytes: 284_160, url: "https://example.test/itinerary.pdf", kind: "file",
            caption: "Saturday's itinerary, draft 2",
        }),
        file({
            id: "voice-1", timestamp: stamp(0, 6), name: "voice-message.m4a", sizeBytes: 51_200, url: "https://example.test/voice.m4a", kind: "voice",
            durationSeconds: 14, reactions: [{ emoji: HEART, count: 1, mine: false }],
        }),
    ];
}

// 200 older messages of both, over five days: hist-0 is the oldest. The page ends before one of them, or with the newest.
function historyPage(beforeItemID, limit) {
    const number = /^hist-(\d{1,3})$/.exec(beforeItemID)?.[1] ?? HISTORY_LENGTH;
    const end = Math.min(Number(number), HISTORY_LENGTH);
    const start = Math.max(0, end - limit);
    const items = Array.from({ length: end - start }, (_, offset) => {
        const index = start + offset;
        const [id, text] = [`hist-${index}`, `Earlier message #${index + 1}`];
        const timestamp = stamp(6 - Math.floor(index / 40), index % 40);
        const message = index % 2 === 1 ? ownMessage(id, text, timestamp, { status: "read" }) : peerMessage(id, text, timestamp);
        return { type: "message", message };
    });
    return { items, hasMore: start > 0 };
}
