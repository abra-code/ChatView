// The turns of an agent in the transcript: streamed messages and thoughts, tool calls, permission requests, the plan and
// the values beside it, notices and errors. A part of the store (ChatStore.js): it changes the store's state by the events
// of the transport, tells the host, and knows what is still open. A port of the turn half of ChatStore.swift's `route`.
//
// Handlers call the host in the middle of their work, when they close a thought. If the host answers by switching the
// transport or closing the chat, that has already closed everything the turn left open, so the handler stops. It sees this
// by the store's sessionNumber.
//
// Two items never have one id, whatever the transport does: a view finds its rows by them, and a host what it has saved.
// What comes for an id that is there goes on in its place, and is dropped when the item is of another kind. Only a tool
// call can be another one with the id of one that has ended, as some transports count them anew in each turn: it gets an
// id of its own.

import { encodeItem, itemID, wellFormed } from "./ChatModel.js";

const FLUSH = "chat.text";
const FLUSH_DELAY = 50;

export class ChatTurns {
    #store;
    // The whole text so far of each message and thought that is arriving, by id. The items follow it 20 times a second,
    // however fast the pieces come, as each time costs the view a look at the whole Markdown.
    #texts = new Map();
    #flushWaits = false;
    #thoughtsOfTurn = new Set(); // the ids of its thoughts: only these can go on after something has closed them
    #toolCallIDs = new Map(); // the id of the item, by that of the transport, where they differ

    constructor(store) {
        this.#store = store;
    }

    /** What to do for each event, by its name. */
    handlers = {
        sessionReady: ({ sessionID, configOptions }) => {
            this.#store.state.set({ configOptions });
            this.#store.logger.log(`Chat session ready: ${sessionID}`, "verbose");
        },
        sessionInfo: ({ sessionInfo }) => {
            this.#store.state.set({ sessionInfo });
            this.#store.host.entry("session", sessionInfo.sessionId, sessionInfo);
        },
        sessionEvent: ({ sessionEvent }) => this.#add({ type: "sessionEvent", sessionEvent }, sessionEvent.id),

        messageStart: ({ itemID, role }) => {
            if (!this.#closeThoughts()) return;
            if (!this.#open("message", itemID, role)) return;
            if (role !== "local") this.#store.state.set({ isStreaming: true });
        },
        messageDelta: ({ itemID, text }) => this.#receiveText("message", itemID, text),
        messageEnd: ({ itemID, stopReason }) => this.#endMessage(itemID, stopReason),
        thoughtDelta: ({ itemID, text }) => {
            if (this.#surfaces.thoughts !== "hidden") this.#receiveText("thought", itemID, text);
        },

        toolCall: ({ toolCall }) => {
            if (!this.#closeThoughts() || this.#surfaces.toolCalls === "hidden") return;
            this.#beginToolCall(toolCall);
        },
        toolCallUpdate: ({ update }) => {
            if (this.#surfaces.toolCalls === "hidden") return;
            const id = this.#shownID(update.id);
            const index = this.#toolCallIndex(id);
            if (index < 0) {
                this.#store.logger.log(`Chat tool_call_update for unknown call '${update.id}'; ignoring`, "verbose");
                return;
            }
            this.#updateToolCall(index, { ...update, id });
        },

        permissionRequest: ({ request }) => {
            if (!this.#closeThoughts()) return;
            const { pendingPermissions } = this.#store.state.status;
            const shown = request.toolCallID === undefined ? request : { ...request, toolCallID: this.#shownID(request.toolCallID) };
            // One with an id that waits is asked anew, in the place of the first: an answer names only the id.
            const isAskedAnew = pendingPermissions.some(({ id }) => id === shown.id);
            const waiting = isAskedAnew ? pendingPermissions.map((one) => (one.id === shown.id ? shown : one)) : [...pendingPermissions, shown];
            this.#store.state.set({ pendingPermissions: waiting, isStreaming: true });
            this.#store.host.emit({ event: "toolApprovalRequested" });
        },
        // Answered on another device, or timed out. The request may be from before this chat was attached.
        permissionResolved: ({ requestID }) => this.dropPermission(requestID),

        plan: ({ plan }) => {
            if (this.#surfaces.plan === "hidden") return;
            this.#store.state.set({ plan });
            this.#store.host.entry("plan", undefined, plan);
        },
        usage: ({ usage }) => {
            this.#store.state.set({ usage });
            this.#store.host.entry("usage", undefined, usage);
        },
        currentModeChanged: ({ modeID }) => {
            const { configOptions } = this.#store.state.status;
            const mode = configOptions.find(({ id, category }) => category === "mode" || id === "mode");
            if (!mode) {
                this.#store.logger.log(`Chat current_mode_update '${modeID}' with no mode option; ignoring`, "verbose");
                return;
            }
            this.#store.state.set({
                configOptions: configOptions.map((option) => (option === mode ? { ...mode, currentValue: modeID } : option)),
            });
        },
        commandsAvailable: ({ commands }) => this.#store.state.set({ availableCommands: commands }),
        configOptionsChanged: ({ configOptions }) => this.#store.state.set({ configOptions }),

        system: ({ text }) => {
            const id = this.#store.nextID("system");
            this.#add({ type: "system", id, text }, id);
        },
        // Shown and not saved. The same sentence can come once for each new start of the context; once is enough.
        transientSystem: ({ text }) => {
            const last = this.#store.state.items.at(-1);
            if (last?.type === "system" && last.text === text) return;
            this.#store.state.append({ type: "system", id: this.#store.nextID("system"), text });
        },
        error: ({ message }) => {
            const id = this.#store.nextID("error");
            this.#store.state.set({ awaitingReply: false }); // some transports send no messageEnd after an error
            this.#add({ type: "error", id, text: message }, id, "error");
        },
        resumeCheckpoint: ({ sessionID, afterSeq }) => this.#store.host.resumeCheckpoint(sessionID, afterSeq),
    };

    /** Forgets the text that was arriving for a message that has now come whole (ChatPeople.js), so none replaces it. */
    dropText(id) {
        this.#texts.delete(id);
    }

    /** The text that is arriving goes with its message, which has another id now. */
    moveText(id, newID) {
        const text = this.#texts.get(id);
        this.#texts.delete(id);
        if (text !== undefined) this.#texts.set(newID, text);
    }

    dropPermission(requestID) {
        const { pendingPermissions } = this.#store.state.status;
        const others = pendingPermissions.filter(({ id }) => id !== requestID);
        if (others.length < pendingPermissions.length) this.#store.state.set({ pendingPermissions: others });
    }

    /** The turn is to end, and nobody is asked any more. */
    dropPermissions() {
        this.#store.state.set({ pendingPermissions: [] });
    }

    /**
     * Closes what a turn left open when nobody will end it, as its transport goes: messages and thoughts keep the text that
     * has arrived, tool calls fail with `reason`. In the order of the transcript, which is the order a host saves them in.
     */
    interrupt(reason) {
        // By id, and looked at again each time: an entry reaches the host, which may change the items meanwhile. What it
        // brings back complete must not be closed a second time.
        const open = this.#store.state.items.filter((item) => this.#isOpen(item)).map((item) => ({
            isToolCall: item.type === "toolCall", id: (item.toolCall ?? item.message).id,
        }));
        for (const { isToolCall, id } of open) {
            const index = isToolCall ? this.#toolCallIndex(id) : this.#textIndex(id);
            const item = this.#store.state.items[index];
            if (!item || !this.#isOpen(item)) continue;
            if (isToolCall) {
                this.#updateToolCall(index, { status: "failed", contentText: item.toolCall.contentText || reason });
            } else {
                this.#closeText(index);
                if (item.type === "message") this.#store.host.emit({ event: "messageFinalized" });
            }
        }
    }

    /** Forgets the turn: no text waits, no timer runs, nobody is waited for. */
    reset() {
        this.#texts.clear();
        this.#toolCallIDs.clear();
        this.#thoughtsOfTurn.clear();
        this.#store.scheduler.cancel(FLUSH);
        this.#flushWaits = false;
        this.#store.state.set({ isStreaming: false, awaitingReply: false, pendingPermissions: [] });
    }

    // MARK: - Text that arrives in pieces

    /**
     * Begins a message or thought, or begins the one with this id anew in its place: it shows its old text until there is
     * a new one. Returns whether it has.
     */
    #open(type, id, role, text = "") {
        const index = this.#indexOf(id);
        const item = this.#store.state.items[index];
        if (item && item.type !== type) {
            this.#store.logger.log(`Chat: a ${type} has the id '${id}' of a ${item.type}; ignoring`, "verbose");
            return false;
        }
        this.#texts.set(id, text);
        if (item) this.#store.state.update(index, { type, message: { ...item.message, isStreaming: true } });
        else this.#store.state.append({ type, message: { id, role, text: "", isStreaming: true } });
        return true;
    }

    #receiveText(type, id, piece) {
        const text = this.#texts.get(id);
        if (text === undefined) { // the first piece of a thought, or of a message without a messageStart, or a late one
            const item = this.#store.state.items[this.#indexOf(id)];
            // A thought has no end of its own. One that a permission request has closed, for example, goes on in its turn.
            const goesOn = item?.type === "thought" && type === "thought" && this.#thoughtsOfTurn.has(id);
            if (item?.type === type && !goesOn) {
                this.#store.logger.log(`Chat: text for the ${type} '${id}', which is complete; ignoring`, "verbose");
                return;
            }
            if (!this.#open(type, id, "agent", goesOn ? item.message.text + piece : piece)) return;
            if (type === "thought") this.#thoughtsOfTurn.add(id);
            this.#store.state.set({ isStreaming: true });
        } else {
            this.#texts.set(id, text + piece);
        }
        if (this.#flushWaits) return;
        this.#flushWaits = true;
        this.#store.scheduler.schedule(FLUSH, FLUSH_DELAY, () => this.#flush());
    }

    #flush() {
        this.#flushWaits = false;
        for (const [id, text] of this.#texts) {
            const index = this.#textIndex(id);
            const item = this.#store.state.items[index];
            // Without a text the message has begun anew, and shows its old one.
            if (item && text !== "" && item.message.text !== text) this.#store.state.update(index, { ...item, message: { ...item.message, text } });
        }
    }

    #endMessage(id, stopReason) {
        const session = this.#store.sessionNumber;
        if (!this.#closeThoughts()) return;
        this.#closeText(this.#textIndex(id));
        this.#texts.delete(id);
        this.#store.host.emit({ event: "messageFinalized" });
        // Without a reason only this message is over. After a switch, the end of the old turn says nothing about the new one.
        if (stopReason === undefined || session !== this.#store.sessionNumber) return;
        this.#thoughtsOfTurn.clear();
        this.#store.state.set({ isStreaming: false, awaitingReply: false, pendingPermissions: [] });
        this.#store.context.turnEnded(stopReason);
    }

    /** Gives a message or thought all its text, now, and tells the host. */
    #closeText(index) {
        const item = this.#store.state.items[index];
        if (!item) return;
        const { isStreaming, ...message } = item.message;
        const text = this.#texts.get(message.id);
        this.#texts.delete(message.id);
        if (text) message.text = wellFormed(text); // it is saved now, and half a character cannot be
        const closed = { type: item.type, message };
        this.#store.state.update(index, closed);
        // A thought that is closed already was sent then: a messageEnd may name it too.
        if (item.type === "thought" && !isStreaming) return;
        this.#store.host.entry(item.type, message.id, encodeItem(closed));
    }

    /**
     * Closes the open thoughts: a thought has no end of its own, it is over when something else begins. False when the
     * host has answered by switching the transport or closing the chat, and the caller has nothing left to do.
     */
    #closeThoughts() {
        const session = this.#store.sessionNumber;
        const { state } = this.#store;
        for (let index = 0; index < state.items.length; index += 1) {
            const { type, message } = state.items[index];
            if (type === "thought" && message.isStreaming) this.#closeText(index);
        }
        return session === this.#store.sessionNumber;
    }

    // MARK: - Items

    /** Adds a complete item and tells the host. */
    #add(item, id, event) {
        this.#store.state.append(item);
        if (event) this.#store.host.emit({ event });
        this.#store.host.entry(item.type, id, encodeItem(item));
    }

    #beginToolCall(toolCall) {
        const { state, logger } = this.#store;
        let id = this.#shownID(toolCall.id);
        let index = this.#indexOf(id);
        const before = state.items[index];
        if (before && before.type !== "toolCall") {
            logger.log(`Chat: a toolCall has the id '${id}' of a ${before.type}; ignoring`, "verbose");
            return;
        }
        // The card may also be one that the chat has given this id to, for another call of the transport.
        const isOthers = !this.#toolCallIDs.has(toolCall.id) && [...this.#toolCallIDs.values()].includes(id);
        if (before && (!this.#isOpen(before) || isOthers)) {
            const ids = new Set(state.items.map(itemID));
            let number = 2;
            while (ids.has(`${toolCall.id}-${number}`)) number += 1;
            id = `${toolCall.id}-${number}`;
            index = -1;
            this.#toolCallIDs.set(toolCall.id, id);
        }
        const shown = { ...toolCall, id };
        if (index < 0) state.append({ type: "toolCall", toolCall: shown });
        else state.update(index, { type: "toolCall", toolCall: shown });
        state.set({ isStreaming: true });
        this.#reportToolCall(shown);
    }

    #shownID(id) {
        return this.#toolCallIDs.get(id) ?? id;
    }

    #updateToolCall(index, changes) {
        const toolCall = { ...this.#store.state.items[index].toolCall, ...changes };
        this.#store.state.update(index, { type: "toolCall", toolCall });
        this.#reportToolCall(toolCall);
    }

    // Again for each update after the end: some agents send the status first and the output later.
    #reportToolCall(toolCall) {
        if (toolCall.status !== "completed" && toolCall.status !== "failed") return;
        this.#store.host.entry("toolCall", toolCall.id, encodeItem({ type: "toolCall", toolCall }));
    }

    #isOpen({ type, message, toolCall }) {
        if (type === "toolCall") return toolCall.status === "pending" || toolCall.status === "in_progress";
        return message?.isStreaming === true;
    }

    #indexOf(id) {
        return this.#store.state.items.findIndex((item) => itemID(item) === id);
    }

    #textIndex(id) {
        return this.#store.state.items.findIndex(({ type, message }) => (type === "message" || type === "thought") && message.id === id);
    }

    #toolCallIndex(id) {
        return this.#store.state.items.findIndex(({ type, toolCall }) => type === "toolCall" && toolCall.id === id);
    }

    get #surfaces() {
        return this.#store.configuration.surfaces;
    }
}
