// What a chat shows: its items and the values beside them (the status). Only the store changes it. No DOM.
//
// HOW THE VIEW LEARNS OF A CHANGE
//
// A listener is called for every change, right after it, with one of these:
//
//   { kind: "added", index, count }     items were put in before what was at `index`: at the end, or older ones at the top
//   { kind: "updated", index }          the item at `index` is another object now
//   { kind: "removed", index }          the item that was at `index` is gone
//   { kind: "replaced" }                another conversation: draw everything anew
//   { kind: "renamed", from, to }       the item with the id `from` has the id `to` from now on. It comes before the "updated"
//                                       or, when the item `to` was there already, the "removed" that carries it out
//   { kind: "status", name }            status[name] has another value
//
// A view that keeps one row for each item, in the same order, can follow with no look at the other items, so a long
// transcript costs no more than a short one. Changes name a place and not an id, since a faulty transport can use an id
// twice. Streamed text comes at most 20 times a second (ChatTurns.js).
//
// Items and status values are never changed in place: an update is a new object, so `===` tells whether a row is up to
// date. A listener draws, or notes what to draw in the next frame. It must not call the store.

import { errorText } from "./ChatTransport.js";

const INITIAL_STATUS = {
    isConfigured: false,      // there is a transport; the composer waits for it
    isStreaming: false,       // the turn has begun to answer
    awaitingReply: false,     // a message was sent and its turn has not ended; with isStreaming false, nothing came yet
    pendingPermissions: [],   // requests to answer, the oldest first; the card shows that one
    plan: [],
    usage: undefined,
    configOptions: [],
    availableCommands: [],
    sessionInfo: undefined,
    contextState: "synced",   // or "pending" or "fresh": what the agent knows (AgentContext.js)
    capabilities: {},         // those of the transport (ChatTransport.js), each true or absent
    title: undefined,         // of the transcript that was loaded

    // Between people
    participants: [],         // [<Participant>]
    typingParticipants: [],   // [{ id, name? }]
    hasEarlier: true,         // false when the transport has said that there are no older items
    isLoadingEarlier: false,
    connectionState: "connecting", // counts only with the capability reportsConnectionState
};

export class ChatState {
    #items = [];
    #status = { ...INITIAL_STATUS };
    #askedCalls = new Set();
    #listeners = new Set();
    #logger;

    constructor(logger) {
        this.#logger = logger;
    }

    /** The items in order, `<ChatItem>` of ChatModel.js. The list itself, not a copy: do not change it. */
    get items() {
        return this.#items;
    }

    get status() {
        return this.#status;
    }

    /**
     * Whether a permission was asked for this tool call since it is shown, answered or not. Its card shows more of its
     * texts from then on, and the find looks through as much.
     */
    wasAsked(id) {
        return this.#askedCalls.has(id);
    }

    /** Calls `listener(change)` from now on. Returns a function that ends it. */
    subscribe(listener) {
        this.#listeners.add(listener);
        return () => this.#listeners.delete(listener);
    }

    append(item) {
        this.#items.push(item);
        this.#notify({ kind: "added", index: this.#items.length - 1, count: 1 });
    }

    insert(index, items) {
        if (items.length === 0) return;
        // Not splice(index, 0, ...items): a very long list is too much for the arguments of a call.
        this.#items = [...this.#items.slice(0, index), ...items, ...this.#items.slice(index)];
        this.#notify({ kind: "added", index, count: items.length });
    }

    remove(index) {
        this.#items.splice(index, 1);
        this.#notify({ kind: "removed", index });
    }

    update(index, item) {
        this.#items[index] = item;
        this.#notify({ kind: "updated", index });
    }

    /** Tells that an id is another one from now on, for who keeps ids. */
    rename(from, to) {
        this.#notify({ kind: "renamed", from, to });
    }

    /** Shows another conversation. */
    replaceAll(items) {
        this.#items = [...items];
        this.#askedCalls.clear();
        this.#rememberAsked();
        this.#notify({ kind: "replaced" });
    }

    /** Sets status values together. One that stays the same is no change, and neither is an empty list for another. */
    set(values) {
        const changed = Object.keys(values).filter((name) => {
            const [before, after] = [this.#status[name], values[name]];
            return before !== after && !(Array.isArray(after) && after.length === 0 && before.length === 0);
        });
        Object.assign(this.#status, values);
        this.#rememberAsked();
        for (const name of changed) this.#notify({ kind: "status", name });
    }

    #rememberAsked() {
        for (const { toolCallID } of this.#status.pendingPermissions) if (toolCallID !== undefined) this.#askedCalls.add(toolCallID);
    }

    #notify(change) {
        for (const listener of this.#listeners) {
            try {
                listener(change);
            } catch (error) {
                this.#logger.log(`Chat: a listener failed on "${change.name ?? change.kind}": ${errorText(error)}`, "error");
            }
        }
    }
}
