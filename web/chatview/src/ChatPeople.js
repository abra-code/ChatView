// The events and commands between people: messages, pictures and files that arrive whole, their status, reactions, edits,
// calls and members, who is typing, older history, and the state of the connection. A part of the store (ChatStore.js),
// which the view calls as `store.people`. A port of the person-to-person half of ChatStore.swift.
//
// A command goes out only when the document asks for its feature (`features`) and the transport has the capability. The
// transcript does not change before the transport confirms the command with an event.
//
// Handlers that call the host look afterwards at whether the session and the conversation are the same (`markPlace`).

import { encodeItem, itemContent, itemID, stamped, withFields } from "./ChatModel.js";
import { fileExcerpt, imageExcerpt } from "./ChatText.js";
import { firstCharacters } from "./ChatDiffView.js";

const TYPING_EXPIRY = 10_000;   // for a sender whose "stopped typing" got lost
const TYPING_INTERVAL = 4_000;  // between two signals that the user is typing
const READ_MARK_DELAY = 2_000;
const READ_MARK = "chat.readMark";
const typingKey = (sender) => `chat.typing.${sender}`;

const PAGE_LENGTH = 50;
const EXCERPT_LENGTH = 200;

// A message moves up these steps. "failed" is not one of them: a watermark neither sets it nor takes it away.
const DELIVERY = ["sending", "sent", "delivered", "read"];

export class ChatPeople {
    #store;
    #turns;
    #isAtBottom = true;
    #isNearTop = false;
    #isActive = true;
    #lastReadMark;
    #typingSentAt; // undefined while the user is not typing

    constructor(store, turns) {
        this.#store = store;
        this.#turns = turns;
    }

    /** What to do for each event, by its name. */
    handlers = {
        messageReceived: ({ message }) => this.#receive({ type: "message", message }),
        imageAdded: ({ item }) => this.#receive({ type: "image", ...item }),
        image: ({ itemID: id, role, image }) => this.#receive({ type: "image", id, role, image }), // of an agent
        // An entry when it is new and when its transfer has ended, not for each step between.
        fileAdded: ({ file }) => this.#receive({ type: "file", file }, (isNew) => isNew || isOver(file)),
        memberEvent: ({ memberEvent }) => this.#receive({ type: "memberEvent", memberEvent }),
        callEvent: ({ callEvent }) => this.#receive({ type: "callEvent", callEvent }),

        messageIDConfirmed: ({ localID, serverID }) => this.#confirmID(localID, serverID),
        messageStatusChanged: ({ itemID: id, status }) => this.#change(id, ["message"], { status }),
        messageStatusWatermark: ({ status, upToItemID }) => this.#raiseStatus(status, upToItemID),
        reactionsChanged: ({ itemID: id, reactions }) => this.#change(id, ["message", "file", "image"], { reactions }),
        messageEdited: ({ itemID: id, newText, editedAt }) => this.#change(id, ["message"], { text: newText, editedAt }),
        // Without its text, so that a saved copy has none either.
        messageDeleted: ({ itemID: id }) => this.#change(id, ["message"], { deleted: true, text: "" }),
        fileProgress: ({ itemID: id, progress, transferStatus }) => {
            this.#change(id, ["file"], { progress, transferStatus }, isOver({ transferStatus }));
        },

        typingChanged: ({ isTyping, senderID, senderName }) => this.#setTyping(senderID ?? "anon", isTyping, senderName),
        participantsChanged: ({ participants }) => {
            this.#state.set({ participants });
            this.#store.host.entry("participants", undefined, participants);
        },
        historyPage: ({ items, hasMore }) => {
            // Pages can overlap, for example after the connection was lost, and a faulty one can name an item twice. By a
            // set, as a page can be long.
            const known = new Set(this.#state.items.map(itemID));
            const older = items.filter((item) => {
                const id = itemID(item);
                if (known.has(id)) return false;
                known.add(id);
                return true;
            });
            this.#store.reserveNumbers(older);
            this.#state.insert(0, older);
            this.#state.set({ hasEarlier: hasMore, isLoadingEarlier: false });
        },
        connectionStateChanged: ({ state }) => {
            // With the connection goes the answer to a request for older items, so the reader can ask again. A page that
            // comes after all is put in as always.
            const isLost = state === "reconnecting" || state === "offline";
            this.#state.set(isLost ? { connectionState: state, isLoadingEarlier: false } : { connectionState: state });
            if (this.#isNearTop) this.#loadEarlier();
        },
    };

    /** Forgets what belongs to the session that ends: its timers, who was typing, and the page it was to send. */
    reset() {
        this.#store.scheduler.cancel(READ_MARK);
        this.#typingSentAt = undefined;
        this.#forgetTypingAndPage();
        this.#state.set({ connectionState: "connecting" });
    }

    /** A transport has begun. One that does not report its connection is ready now, for a reader who is near the top. */
    began() {
        if (this.#isNearTop) this.#loadEarlier();
    }

    /**
     * Another conversation is shown, in the same session: the connection stays, and so does what the user is typing. A
     * read mark that waits looks for its item itself.
     */
    restored() {
        this.#lastReadMark = undefined;
        this.#isNearTop = false; // the view shows its end
        this.#forgetTypingAndPage();
        this.#state.set({ hasEarlier: true });
    }

    #forgetTypingAndPage() {
        for (const { id } of this.#state.status.typingParticipants) this.#store.scheduler.cancel(typingKey(id));
        this.#state.set({ typingParticipants: [], isLoadingEarlier: false });
    }

    // MARK: - What the user can do

    get canReact() {
        return this.#allows("reactions");
    }

    get canEdit() {
        return this.#allows("editing");
    }

    get canDelete() {
        return this.#allows("deletion");
    }

    get canReply() {
        return this.#allows("replies");
    }

    /** False while a transport that reports its connection has none; the composer waits. */
    get isConnectionReady() {
        const { capabilities, connectionState } = this.#state.status;
        return !capabilities.reportsConnectionState || connectionState === "connected";
    }

    /** Adds the user's reaction to a message, file or picture, or takes it back. */
    toggleReaction(id, emoji) {
        if (!this.canReact) return;
        const item = this.#state.items[this.#indexOf(id)];
        const isMine = item !== undefined && itemContent(item).reactions?.find((reaction) => reaction.emoji === emoji)?.mine === true;
        this.#store.command({ command: "toggleReaction", itemID: id, emoji, add: !isMine });
    }

    /** The text of a message as it can be edited now; undefined for what is no message. */
    textToEdit(id) {
        return this.#state.items[this.#indexOf(id)]?.message?.text;
    }

    editMessage(id, newText) {
        const text = newText.trim();
        if (this.canEdit && text !== "") this.#store.command({ command: "editMessage", itemID: id, newText: text });
    }

    deleteMessage(id) {
        if (this.canDelete) this.#store.command({ command: "deleteMessage", itemID: id });
    }

    /** Sends a message or file again whose status is "failed". */
    resend(id) {
        const item = this.#state.items[this.#indexOf(id)];
        if (!this.#store.hasSession || !item) return;
        let sending;
        if (item.type === "message" && item.message.status === "failed") {
            sending = this.#change(id, ["message"], { status: "sending" });
        } else if (item.type === "file" && item.file.transferStatus === "failed") {
            sending = this.#change(id, ["file"], { transferStatus: "transferring", progress: 0 }, false);
        } else {
            return;
        }
        this.#store.whenSettled(() => {
            if (this.#store.hasSession) {
                this.#store.command({ command: "resendMessage", itemID: id });
            } else {
                this.markUnsent(sending);
            }
        });
    }

    cancelFileTransfer(id) {
        if (this.#state.status.capabilities.fileTransfer) this.#store.command({ command: "cancelFileTransfer", itemID: id });
    }

    /** What a reply quotes of an item; undefined for one that cannot be quoted. */
    replyReference(id) {
        const item = this.#state.items[this.#indexOf(id)];
        const quote = item && QUOTES[item.type];
        if (!quote) return undefined;
        const reference = { itemID: id, excerpt: quote(itemContent(item)) };
        const senderName = this.#senderName(itemContent(item));
        return senderName === undefined ? reference : { ...reference, senderName };
    }

    // MARK: - What the view reports

    /**
     * Whether the reader is near the top. Asks for older items then, once, and as soon as there is a connection. To be
     * called again when a page was too short to move the reader away.
     */
    setNearTop(isNearTop) {
        this.#isNearTop = isNearTop;
        if (isNearTop) this.#loadEarlier();
    }

    #loadEarlier() {
        const { capabilities, hasEarlier, isLoadingEarlier } = this.#state.status;
        const [first] = this.#state.items;
        if (!capabilities.paging || !this.isConnectionReady || !hasEarlier || isLoadingEarlier || !first) return;
        this.#state.set({ isLoadingEarlier: true });
        this.#store.command({ command: "loadEarlier", beforeItemID: itemID(first), limit: PAGE_LENGTH });
    }

    /** Whether the end of the transcript is in view. A message counts as read only then. */
    setAtBottom(isAtBottom) {
        this.#isAtBottom = isAtBottom;
        this.#scheduleReadMark();
    }

    /** Whether the page is in front. A message counts as read only then. */
    setActive(isActive) {
        this.#isActive = isActive;
        this.#scheduleReadMark();
    }

    /** The user has typed; called for each change of a text that is not empty. */
    userTyped() {
        const now = this.#store.scheduler.elapsed();
        const isRecent = this.#typingSentAt !== undefined && now - this.#typingSentAt < TYPING_INTERVAL;
        if (!this.#state.status.capabilities.typing || isRecent) return;
        this.#typingSentAt = now;
        this.#store.command({ command: "setTyping", isTyping: true });
    }

    /** The user has sent or cleared the text, or left the field. */
    userStoppedTyping() {
        if (this.#typingSentAt === undefined) return;
        this.#typingSentAt = undefined;
        this.#store.command({ command: "setTyping", isTyping: false });
    }

    // MARK: - Items

    /**
     * For a message or file that was to be sent when the host closed the chat. Nobody will send it, so the user can try
     * again. Only the item as it was added, and with the status "sending": the host may have changed the
     * items as well, or loaded another conversation with its own "user-1".
     */
    markUnsent(item) {
        const index = this.#state.items.indexOf(item);
        if (index < 0) return;
        if (item.type === "file") {
            this.#changeAt(index, { transferStatus: "failed" }, false); // the host knows it as failed still
        } else if (item.message.status === "sending") {
            this.#changeAt(index, { status: "failed" });
        }
    }

    /** For a message that has gone to a transport which will not say how far it comes: "sending" would stay for good. */
    dropSending(item) {
        const index = this.#state.items.indexOf(item);
        if (index >= 0 && item.message.status === "sending") this.#changeAt(index, { status: undefined });
    }

    /**
     * Adds a complete item, or puts it in the place of the one with its id. The same item again, as after a lost
     * connection, changes nothing and is not told to the host a second time. One without a time keeps the time it has here,
     * such as that of sending.
     */
    #receive(given, hasEntry = () => true) {
        const id = itemID(given);
        let item = given;
        const index = this.#indexOf(id);
        if (index < 0) {
            this.#store.reserveNumbers([item]);
            this.#state.append(item);
        } else {
            const before = this.#state.items[index];
            if (before.type !== item.type) {
                this.#store.logger.log(`Chat: a ${item.type} has the id '${id}' of a ${before.type}; ignoring`, "verbose");
                return;
            }
            const { timestamp } = itemContent(before);
            if (timestamp !== undefined) item = stamped(given, timestamp);
            if (before.message?.isStreaming !== true && JSON.stringify(encodeItem(before)) === JSON.stringify(encodeItem(item))) return;
            this.#state.update(index, item);
        }
        // What has arrived in pieces under this id must not take the place of the whole message.
        if (item.type === "message") this.#turns.dropText(id);
        const isSamePlace = this.#store.markPlace();
        if (!LOG_ITEMS.includes(item.type)) this.#store.host.emit({ event: "messageFinalized" });
        // The host may have shown another conversation, which does not have it, and must not save it there.
        const isShown = this.#state.items[this.#indexOf(id)] === item;
        if (isShown && hasEntry(index < 0)) this.#store.host.entry(item.type, id, encodeItem(item), index < 0 ? undefined : { updated: true });
        if (isSamePlace()) this.#scheduleReadMark();
    }

    /** Changes fields of an item, if there is one of these types with the id, and returns the new item. */
    #change(id, types, fields, hasEntry = true) {
        const index = this.#indexOf(id);
        if (!types.includes(this.#state.items[index]?.type)) {
            this.#store.logger.log(`Chat: ${Object.keys(fields)} for unknown ${types.join(" or ")} '${id}'; ignoring`, "verbose");
            return undefined;
        }
        return this.#changeAt(index, fields, hasEntry);
    }

    #changeAt(index, fields, hasEntry = true) {
        const item = this.#state.items[index];
        const changed = withFields(item, fields);
        this.#state.update(index, changed);
        if (hasEntry) this.#store.host.entry(item.type, itemID(item), encodeItem(changed), { updated: true });
        return changed;
    }

    /** A sent message gets the id the server knows it by, and what refers to it follows. */
    #confirmID(localID, serverID) {
        if (localID === serverID) return;
        const index = this.#indexOf(localID);
        const item = this.#state.items[index];
        if (item?.type !== "message") {
            this.#store.logger.log(`Chat messageIDConfirmed for unknown id '${localID}'; ignoring`, "verbose");
            return;
        }
        const isSamePlace = this.#store.markPlace();
        this.#state.rename(localID, serverID);
        const changed = [];
        const delivered = this.#indexOf(serverID);
        if (delivered < 0) {
            this.#turns.moveText(localID, serverID);
            const renamed = { type: "message", message: { ...item.message, id: serverID } };
            this.#store.reserveNumbers([renamed]); // a server may count "user-2" too
            this.#state.update(index, renamed);
        } else {
            this.#turns.dropText(localID);
            // The server has delivered it as an item of its own already. That one keeps the time of sending, if it has none.
            const kept = this.#state.items[delivered];
            const { timestamp } = item.message;
            if (kept.message && kept.message.timestamp === undefined && timestamp !== undefined) {
                this.#state.update(delivered, stamped(kept, timestamp));
                changed.push(serverID);
            }
            this.#state.remove(index);
        }
        changed.push(...this.#answerTo(localID, serverID));
        // In both cases, for a host that has saved it under the first id.
        this.#store.host.entry("messageIdConfirmed", serverID, { localID, serverID });
        for (const id of new Set(changed)) {
            if (!isSamePlace()) return; // the host has switched the transport or the transcript
            this.#store.host.entry("message", id, encodeItem(this.#state.items[this.#indexOf(id)]), { updated: true });
        }
    }

    // The replies to a message with a new id quote it by that one. Returns their ids. All of them are changed before the host hears of any.
    #answerTo(from, to) {
        const ids = [];
        this.#state.items.forEach((item, index) => {
            const { replyTo } = item.message ?? {};
            if (replyTo?.itemID !== from) return;
            const changed = withFields(item, { replyTo: { ...replyTo, itemID: to } });
            this.#state.update(index, changed);
            ids.push(itemID(changed));
        });
        return ids;
    }

    /** The user's messages up to an item have come as far as `status`. */
    #raiseStatus(status, upToItemID) {
        const last = this.#indexOf(upToItemID);
        if (last < 0) {
            this.#store.logger.log(`Chat status watermark for unknown item '${upToItemID}'; ignoring`, "verbose");
            return;
        }
        const step = DELIVERY.indexOf(status);
        const isBelow = (item) => item?.type === "message" && DELIVERY.includes(item.message.status)
            && DELIVERY.indexOf(item.message.status) < step && this.#isOwn(item.message);
        // By id, and looked at again each time: each entry reaches the host, which may change the items.
        const isSamePlace = this.#store.markPlace();
        for (const id of this.#state.items.slice(0, last + 1).filter(isBelow).map(itemID)) {
            if (!isSamePlace()) return;
            const index = this.#state.items.findIndex((item) => itemID(item) === id && isBelow(item));
            if (index >= 0) this.#changeAt(index, { status });
        }
    }

    // MARK: - Who is typing

    #setTyping(id, isTyping, name) {
        const { typingParticipants } = this.#state.status;
        const index = typingParticipants.findIndex((participant) => participant.id === id);
        if (!isTyping) {
            this.#store.scheduler.cancel(typingKey(id));
            if (index >= 0) this.#state.set({ typingParticipants: typingParticipants.filter((participant) => participant.id !== id) });
            return;
        }
        this.#store.scheduler.schedule(typingKey(id), TYPING_EXPIRY, () => this.#setTyping(id, false));
        if (index < 0) {
            this.#state.set({ typingParticipants: [...typingParticipants, { id, name }] });
        } else if (typingParticipants[index].name !== name) {
            this.#state.set({ typingParticipants: typingParticipants.map((participant) => (participant.id === id ? { id, name } : participant)) });
        }
    }

    // MARK: - Read marks

    /** The host has added an item (ChatChannels.js). */
    itemArrived() {
        this.#scheduleReadMark();
    }

    // A little later, so that messages in quick succession give one mark, and not for a message that only flashed by.
    #scheduleReadMark() {
        if (!this.#canMarkRead) return;
        const last = this.#state.items.findLast((item) => QUOTES[item.type] && !this.#isOwn(itemContent(item)));
        const target = last && itemID(last);
        if (target === undefined || target === this.#lastReadMark) return;
        this.#store.scheduler.schedule(READ_MARK, READ_MARK_DELAY, () => {
            // The reader may have scrolled away or left the page since: then the message is not read.
            if (!this.#canMarkRead || this.#indexOf(target) < 0) return;
            this.#lastReadMark = target;
            this.#store.command({ command: "markRead", upToItemID: target });
        });
    }

    get #canMarkRead() {
        return this.#state.status.capabilities.readReceipts === true && this.#isAtBottom && this.#isActive;
    }

    // MARK: - Helpers

    get #state() {
        return this.#store.state;
    }

    #allows(feature) {
        return this.#store.configuration.features[feature] && this.#state.status.capabilities[feature] === true;
    }

    #indexOf(id) {
        return this.#state.items.findIndex((item) => itemID(item) === id);
    }

    #sender({ senderID }) {
        return senderID === undefined ? undefined : this.#state.status.participants.find(({ id }) => id === senderID);
    }

    #isOwn(content) {
        return content.role === "local" || this.#sender(content)?.isSelf === true;
    }

    #senderName(content) {
        return content.senderName ?? this.#sender(content)?.name;
    }
}

const isOver = ({ transferStatus }) => ["completed", "failed", "cancelled"].includes(transferStatus);

// Lines of a log rather than messages.
const LOG_ITEMS = ["memberEvent", "callEvent"];

const excerpt = (text) => firstCharacters(text.replaceAll("\n", " ").trim(), EXCERPT_LENGTH);

// What people send each other: the items that can be quoted and that count as read.
const QUOTES = {
    message: ({ text }) => excerpt(text),
    file: (file) => fileExcerpt(file, excerpt),
    image: (item) => imageExcerpt(item, excerpt),
};
