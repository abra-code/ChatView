// The store of one chat: it holds what is shown, gives the events of the transport to the part they belong to, and turns
// what the user does into commands. A port of ChatStore.swift of the ChatView package. No DOM: the view reads `items` and
// `status`, and follows them with `subscribe` (ChatState.js).
//
//   ChatState.js      the items and the status, and who is told of a change
//   ChatHostEvents.js events and entries to the host
//   ChatTurns.js      the events of a turn
//   ChatPeople.js     events and commands between people; the view calls it as `people`
//   ChatChannels.js   what the host gives at run time: the transport, a transcript, items; the view calls it as `channels`
//   ChatFind.js       what the reader looks for, and the hits; the view calls it as `find`
//   AgentContext.js   what the agent has been told of the conversation
//
// `state`, `host`, `context`, `hasSession`, `sessionNumber`, `markPlace`, `attach`, `close`, `command`, `whenSettled`, `restore`,
// `addFromHost`, `nextID` and `reserveNumbers` are for these parts, not for the view.

import { AgentContext } from "./AgentContext.js";
import { ChatChannels } from "./ChatChannels.js";
import { ChatFind } from "./ChatFind.js";
import { ChatHostEvents } from "./ChatHostEvents.js";
import { encodeItem, itemContent, itemID, wellFormed } from "./ChatModel.js";
import { ChatPeople } from "./ChatPeople.js";
import { ChatScheduler } from "./ChatScheduler.js";
import { ChatState } from "./ChatState.js";
import { formatTimestamp, parseTimestamp } from "./ChatTimestamp.js";
import { TransportSession } from "./ChatTransport.js";
import { ChatTurns } from "./ChatTurns.js";

const HOUR = 3_600_000;

export class ChatStore {
    #session = null;
    #leavingSession = null; // one that is being replaced or closed, while the host is told of what that interrupts
    #waitingToSend = [];    // what is to go to the transport after it
    #sessionNumber = 0;
    #restoreNumber = 0; // counts the conversations that took the place of another
    #lastNumber = 0;
    #turns;
    #handlers;

    /**
     * `configuration` is that of ChatConfiguration.js, with `emitsEntryEvents` true for a host that saves the
     * conversation, and `attachEnabled` for one that can attach files. `onHostEvent(event)` gets the events of ChatHostEvents.js.
     */
    constructor({ configuration, logger, onHostEvent, scheduler = new ChatScheduler() }) {
        this.configuration = configuration;
        this.logger = logger;
        this.scheduler = scheduler;
        this.state = new ChatState(logger);
        this.host = new ChatHostEvents(onHostEvent, configuration.emitsEntryEvents === true, logger);
        this.context = new AgentContext(this.state);
        this.#turns = new ChatTurns(this);
        this.people = new ChatPeople(this, this.#turns);
        this.channels = new ChatChannels(this);
        this.find = new ChatFind(this.state, scheduler);
        this.#handlers = new Map(Object.entries({ ...this.#turns.handlers, ...this.people.handlers }));
    }

    get items() {
        return this.state.items;
    }

    get status() {
        return this.state.status;
    }

    subscribe(listener) {
        return this.state.subscribe(listener);
    }

    // MARK: - The transport

    /**
     * Another number for each transport, and after `close`. Whoever calls the host in the middle of its work compares it
     * before and after: when it changed, the turn it worked on is over.
     */
    get sessionNumber() {
        return this.#sessionNumber;
    }

    /**
     * A function that says whether the session and the conversation are still those of now. For whoever calls the host in the
     * middle of work with the items: it may have switched the transport, or shown another conversation.
     */
    markPlace() {
        const [session, restore] = [this.#sessionNumber, this.#restoreNumber];
        return () => session === this.#sessionNumber && restore === this.#restoreNumber;
    }

    get hasSession() {
        return this.#session !== null;
    }

    /** Sends a command to the transport, if there is one. */
    command(command) {
        this.#session?.send(command);
    }

    /**
     * Runs `action`, which sends something the user wrote. When this happens from inside a switch or close, the transport
     * there still is would not carry it out, so `action` waits for the next one, or for there being none.
     */
    whenSettled(action) {
        if (this.#isLeaving) {
            this.#waitingToSend.push(action);
        } else {
            action();
        }
    }

    get #isLeaving() {
        return this.#session !== null && this.#session === this.#leavingSession;
    }

    #sendWaiting() {
        // One at a time: an action can tell the host, which may switch or close again, and that sends the others.
        while (this.#waitingToSend.length > 0) this.#waitingToSend.shift()();
    }

    /** Begins with a transport, the first one or one after `close`; when there is one still, replaces it. */
    attach(transport) {
        if (this.#session) {
            this.replaceTransport(transport);
        } else {
            this.#begin(transport);
        }
    }

    /** Goes on with another transport. The turn that this interrupts is closed first, so the new one is told of it too. */
    replaceTransport(transport) {
        this.#sessionNumber += 1;
        const session = this.#sessionNumber;
        this.#leavingSession = this.#session;
        this.#turns.interrupt("The conversation was handed to another agent before this finished.");
        // The host was told of what was closed, and has asked for yet another transport, or closed the chat. That is later.
        if (session !== this.#sessionNumber) {
            new TransportSession(transport, () => {}, this.logger).stop(); // it may hold something already
            return;
        }
        this.#turns.reset();
        this.people.reset();
        this.state.set({ plan: [], usage: undefined, hasEarlier: true });
        this.#begin(transport);
    }

    // The transport is given the conversation so far. What the last one offered is not on offer any more.
    #begin(transport) {
        this.#session?.stop();
        this.#sessionNumber += 1;
        this.#session = new TransportSession(transport, (event) => this.route(event), this.logger);
        this.state.set({
            isConfigured: true, capabilities: this.#session.capabilities, sessionInfo: undefined, configOptions: [], availableCommands: [],
        });
        this.context.begin(this.#session);
        this.#session.start();
        this.people.began();
        this.#sendWaiting();
    }

    /** Ends the session, with every timer. The transcript stays, and `attach` goes on with it. */
    close() {
        this.#sessionNumber += 1;
        this.#leavingSession = this.#session;
        this.#turns.interrupt("The conversation was closed before this finished.");
        this.#turns.reset();
        this.people.reset(); // hasEarlier stays: the same conversation goes on
        this.#session?.stop();
        this.#session = null;
        this.state.set({ isConfigured: false, capabilities: {}, sessionInfo: undefined });
        this.#sendWaiting();
    }

    /** Applies an event of the transport. */
    route(event) {
        const handler = this.#handlers.get(event.event);
        if (handler) {
            handler(event);
        } else {
            this.logger.log(`Chat: the event "${event.event}" is not supported; ignoring`, "verbose");
        }
    }

    // MARK: - What the host adds

    /**
     * Shows a transcript of ChatModel.js in place of what is there. `directive` is `{ prime, condense }` of ChatChannels.js.
     * The transport stays, and so does what it is doing: an event it sends goes into the new transcript.
     */
    restore({ items, plan, usage, title, participants = [] }, directive) {
        this.#restoreNumber += 1;
        const isInTurn = this.status.isStreaming || this.status.awaitingReply;
        this.#turns.reset();
        this.people.restored();
        this.state.replaceAll(items);
        this.state.set({ plan, usage, title, participants });
        this.reserveNumbers(items);
        this.context.restored(directive, this.#session, isInTurn);
    }

    /** Adds an item the host has given. It is told of none, since it has it. */
    addFromHost(item) {
        this.reserveNumbers([item]);
        this.state.append(item);
        if (!this.#session) return; // the next one is given the conversation
        this.#session.reserveIDs([itemID(item)]);
        this.context.itemAdded(item);
    }

    // MARK: - What the user does

    /** Adds the user's message, with the time of sending, and sends it. `replyTo` is the id of the item it answers, where replies are possible. */
    send(given, replyTo) {
        const text = wellFormed(given);
        const timestamp = this.#momentOfSending();
        const lead = this.channels.placeLead(timestamp); // first, so that the agent is told of a message among them
        if (this.#session && !this.#isLeaving) this.context.sync(this.#session);
        const id = this.nextID("user");
        const item = { type: "message", message: { id, role: "local", text, timestamp } };
        if (this.status.capabilities.readReceipts) item.message.status = "sending";
        const quote = replyTo !== undefined && this.people.canReply ? this.people.replyReference(replyTo) : undefined;
        if (quote) item.message.replyTo = quote;
        this.state.append(item);
        const isSamePlace = this.markPlace();
        const restore = this.#restoreNumber;
        this.context.sending(item.message);
        this.host.emit({ event: "send" });
        this.host.emit({ event: "messageFinalized" });
        // The host may have shown another conversation, which does not have the message, and must not save it there.
        if (restore === this.#restoreNumber) {
            this.host.entry("message", id, encodeItem(item), lead.length > 0 ? { lead: lead.map(encodeItem) } : undefined);
        }
        this.whenSettled(() => {
            // Another transport or transcript that waits for the next message to tell the agent: this is the one.
            if (!isSamePlace() && this.#session) this.context.sync(this.#session);
            this.context.sent(item.message);
            this.#transmit(item, quote && replyTo);
        });
    }

    // The time of now, but not earlier than the newest one in the transcript that is at most an hour ahead: a clock that is a
    // little off must not put the message on the day before. A time further ahead does not count, or one item dated far in the
    // future would date every message after it.
    #momentOfSending() {
        const now = this.scheduler.now();
        let moment = now;
        for (const item of [...this.items, ...this.channels.waitingItems]) {
            const time = parseTimestamp(itemContent(item).timestamp);
            if (time !== null && time <= now + HOUR) moment = Math.max(moment, time);
        }
        return formatTimestamp(moment);
    }

    #transmit(item, replyTo) {
        const { id: localID, text } = item.message;
        // Without a transport nobody will answer: none was attached, or the host has closed the chat, here or before.
        // After a switch, the new transport gets the prompt.
        if (!this.#session) {
            this.people.markUnsent(item);
            return;
        }
        const { messageIdentity, replies, readReceipts } = this.status.capabilities;
        const isReply = replyTo !== undefined && replies === true;
        if (messageIdentity || isReply) {
            // Between people a message has no turn that would end, so there is nothing to wait for.
            this.command(isReply ? { command: "sendMessage", text, replyTo, localID } : { command: "sendMessage", text, localID });
        } else {
            this.state.set({ awaitingReply: true });
            this.command({ command: "prompt", text });
        }
        // It was added for a transport that reports how far a message has come. This one, after a switch, does not.
        if (!readReceipts) this.people.dropSending(item);
    }

    /** The user wants to send a file. Called from inside of their click, or the browser would open no file dialog for the host. */
    askToAttach() {
        this.host.emit({ event: "attach" });
    }

    /** Asks the transport to end the turn. */
    stop() {
        const session = this.#sessionNumber;
        // At once: no option may answer after the cancel. The transport ends its open requests itself (ChatTransport.js).
        this.#turns.dropPermissions();
        this.host.emit({ event: "stop" });
        // If the host has switched the transport, the turn is over and the new session has nothing to cancel.
        if (session === this.#sessionNumber) this.command({ command: "cancel" });
    }

    /** Chooses an option of the session. The status changes when the transport confirms it. */
    setConfigOption(optionID, value) {
        this.command({ command: "setConfigOption", optionID, value });
    }

    /** Answers a permission request with one of its options, or dismisses it without one. */
    respondToPermission(requestID, optionID) {
        this.#turns.dropPermission(requestID);
        this.command({ command: "permissionResponse", requestID, optionID });
    }

    /** An id for an item the chat itself adds: "user-1", "system-2", "error-3". */
    nextID(kind) {
        this.#lastNumber += 1;
        return `${kind}-${this.#lastNumber}`;
    }

    /** Leaves out the numbers of such ids in these items, which were given by an earlier session or another device. */
    reserveNumbers(items) {
        for (const item of items) {
            const number = /^(?:user|system|error)-(\d{1,15})$/.exec(itemID(item))?.[1] ?? 0;
            this.#lastNumber = Math.max(this.#lastNumber, Number(number));
        }
    }
}
