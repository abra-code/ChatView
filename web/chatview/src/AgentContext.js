// What the agent knows of the conversation on screen. A transport is given the conversation when it is attached and when
// another one is loaded, as the host asks (`prime` in ChatChannels.js), and again before the next message when a turn did
// not end well: the agent may then hold half of an answer that the transcript does not show in the same way. Once too
// often does no harm; a difference nobody notices does.
//
// contextState in the status: "synced", the agent knows what is shown; "pending", it will with the next message; "fresh",
// it began anew by the user's choice, and is not told of what stands above.

import { encodeItem, itemID } from "./ChatModel.js";

export class AgentContext {
    #state;
    #beingSent = new Set();
    #prime = "resume";       // "resume", "fresh" or "deferred"
    #condense;               // asked for with the conversation on screen
    #known = [];             // what the agent was told or has said itself, as `lines` has it; undefined: not certain
    #knownCondense;
    #endIsOld = false;       // the turn that ends next is one of a conversation that is gone

    constructor(state) {
        this.#state = state;
    }

    /** Gives a new session the conversation so far. */
    begin(session) {
        this.#known = [];
        this.#endIsOld = false;
        this.#introduce(session);
    }

    /**
     * Another conversation is shown. `directive` has `prime` and `condense` for it. `session` may be absent: the next one
     * is given it by `begin`. `isInTurn` tells whether the agent was at work, for the conversation that is gone.
     */
    restored({ prime, condense }, session, isInTurn) {
        this.#prime = prime;
        this.#condense = condense;
        if (isInTurn) {
            this.#endIsOld = true;
            this.#known = undefined;
            session?.send({ command: "cancel" });
        }
        if (session) this.#introduce(session);
    }

    /** The host has added an item. A message is one the agent has not seen; a line about the session is not for it. */
    itemAdded(item) {
        if (this.#state.status.contextState !== "fresh" && lines([item]).length > 0) this.#state.set({ contextState: "pending" });
    }

    /** Brings the agent up to date if it is not; before the next message. */
    sync(session) {
        if (this.#state.status.contextState !== "pending") return;
        if (!this.#isKnown()) this.#tell(session);
        this.#state.set({ contextState: "synced" });
    }

    /**
     * A message is to be sent, or, with `sent`, has been. In between the host is told of it, and may answer with another
     * transport or conversation. The agent gets the message as its prompt, so it must not be in the history too.
     */
    sending(message) {
        this.#beingSent.add(message);
    }

    sent(message) {
        this.#beingSent.delete(message);
    }

    turnEnded(stopReason) {
        if (this.#endIsOld) {
            this.#endIsOld = false;
            return;
        }
        const isSynced = this.#state.status.contextState === "synced";
        const isWhole = stopReason !== "cancelled" && stopReason !== "error";
        this.#known = isSynced && isWhole ? lines(this.#state.items) : undefined;
        if (isSynced && !isWhole) this.#state.set({ contextState: "pending" });
    }

    #introduce(session) {
        // Every id, not only those of messages: a transport may count thoughts and tool calls together with them.
        session.reserveIDs(this.#state.items.map(itemID));
        if (this.#prime === "resume") {
            this.#tell(session);
            this.#state.set({ contextState: "synced" });
        } else if (this.#prime === "fresh") {
            session.primeHistory([]);
            this.#known = [];
            this.#state.set({ contextState: lines(this.#history()).length === 0 ? "synced" : "fresh" });
        } else {
            // The user may have looked at others and come back to the one the agent has.
            this.#state.set({ contextState: this.#isKnown() ? "synced" : "pending" });
        }
    }

    #tell(session) {
        const history = this.#history();
        session.primeHistory(history.filter(({ type }) => type === "message").map((item) => encodeItem(item).message), this.#condense);
        this.#known = lines(history);
        this.#knownCondense = this.#condense;
    }

    // The request for a summary counts as well: to ask for one is a change, though the messages are the same.
    #isKnown() {
        const current = lines(this.#history());
        return this.#known?.length === current.length && current.every((line, index) => line === this.#known[index])
            && JSON.stringify(this.#knownCondense) === JSON.stringify(this.#condense);
    }

    #history() {
        if (this.#beingSent.size === 0) return this.#state.items;
        // By id and text: the host may have loaded another conversation meanwhile, which has its own "user-1".
        const isBeingSent = ({ id, text }) => [...this.#beingSent].some((sent) => sent.id === id && sent.text === text);
        return this.#state.items.filter(({ type, message }) => type !== "message" || !isBeingSent(message));
    }
}

/** What counts for an agent: who said what, the user or the agent. One text for each message. */
const lines = (items) => items
    .filter(({ type, message }) => type === "message" && (message.role === "local" || message.role === "agent") && message.text !== "")
    .map(({ message }) => `${message.role} ${message.text}`);
