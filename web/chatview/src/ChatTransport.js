// The contract between a chat and what is on its other end: an agent, a server, other people. A transport is the only
// part that knows a wire protocol. It turns what arrives into events and carries out commands, so everything above it is
// the same for all of them. A port of the contract in ChatTransport.swift of the ChatView package. No DOM.
//
// WRITING A TRANSPORT
//
// Extend ChatTransport, and register a factory under a protocol name before the first chat is made:
//
//     registerTransport("my-protocol", (config, logger) => new MyTransport(config.settings, logger));
//
// The host selects it at run time through the channel `config`: { protocol: "my-protocol", transport: { ... } }, and
// `config.settings` is a copy of that `transport` object, as JSON. Throw from the factory when a setting is missing: the
// chat then waits for a more complete configuration. `logger.log(message, level)` takes the level "error", "warning",
// "info", "debug" or "verbose".
//
// Life of a transport:
//
//  1. reserveIDs(ids) and primeHistory(messages), before start when the chat already has a transcript. Both are called
//     again whenever a transcript is restored, always before the next prompt.
//  2. start(emit), once. Keep `emit`. Send `sessionReady` when prompts can be answered.
//  3. send(command), any number of times, also before start has finished: keep a prompt until it can be sent.
//  4. stop(), once, also when start was never called. Close connections and clear every timer; a promise that waits for
//     an answer must settle or be dropped. Nothing is sent after it. A stopped transport is not started again; the chat
//     makes a new one.
//
// Events:
//
//  - emit(event) may be called at any time, also from within start and send. The chat gets the events in the order they
//    were sent, one at a time, and never before the caller has returned.
//  - After stop(), emit does nothing. A reply that arrives late cannot reach the chat's next session, so a transport need
//    not check for it.
//  - An event that does not have the form below is dropped with a warning.
//  - Report a problem with an `error` event. An exception from start, send, primeHistory or reserveIDs, or a promise of
//    theirs that rejects, is logged and shown as one. One from stop is only logged.
//
// Ids: an item's id is unique in the whole transcript, thoughts and tool calls included, also across sessions. A
// transport that counts its own ids ("agent-1") begins again at 1 in each session, so it has to skip those reserveIDs
// names. An event with a used id changes that item instead of adding one, and is dropped when the item is of another kind.
// A toolCall with the id of one that has ended is a new one all the same: the chat gives it an id of its own, and what
// follows under the transport's id belongs to it.
//
// THE EVENTS, `{ event: name, ...fields }`; `?` marks a field that may be absent. The types in <> are those of
// ChatModel.js, and ChatView's Fixtures/README.md describes them.
//
//   sessionReady            sessionID, configOptions: [{ id, name, category?, currentValue, options: [{ value, name, description? }] }]
//   sessionInfo             sessionInfo: { sessionId, agentName?, agentVersion?, protocolVersion?, agentPid?, canLoadSession, canPrime, resumed }
//   sessionEvent            sessionEvent: <SessionEvent>; a boundary the transport noticed, kept in the transcript
//   messageStart            itemID, role
//   messageDelta            itemID, text; the next piece of the message
//   messageEnd              itemID, stopReason?; with a reason the whole turn is over, without one only this message is
//   thoughtDelta            itemID, text; a thought has no start or end, it is over when another item begins
//   toolCall                toolCall: <ToolCallModel>
//   toolCallUpdate          update: { id, and any of title, kind, status, contentText, diff, rawInput, rawOutput }
//   permissionRequest       request: { id, toolCallID?, title, options: [{ id, name, kind }] }; answered by a permissionResponse,
//                           or ended by a cancel. With the id of one that waits it takes the place of that one
//   permissionResolved      requestID; answered elsewhere, or timed out
//   plan                    plan: [<PlanEntry>]; the whole plan each time
//   usage                   usage: <UsageInfo>; the latest counts
//   currentModeChanged      modeID
//   commandsAvailable       commands: [{ name, description }]; all of them each time, names without the slash
//   configOptionsChanged    configOptions; all of them each time, also as the answer to setConfigOption
//   image                   itemID, role, image: <ChatImage>
//   system                  text; a notice, kept in the transcript
//   transientSystem         text; a notice of this session only, not given to the host to save
//   error                   message, recoverable
//   resumeCheckpoint        sessionID, afterSeq; only between turns: what the host has saved reaches this far
//
//   Between people:
//   messageReceived         message: <ChatMessage>; adds it, or replaces the one with its id. Sent again, it changes nothing
//   messageIDConfirmed      localID, serverID; before any event that names the serverID
//   messageStatusChanged    itemID, status
//   messageStatusWatermark  status, upToItemID; for every own message up to that one
//   reactionsChanged        itemID, reactions: [<Reaction>]; all of them each time
//   messageEdited           itemID, newText, editedAt
//   messageDeleted          itemID
//   imageAdded, fileAdded   item: <ChatImageItem>, file: <ChatFile>; adds it, or replaces the one with its id
//   fileProgress            itemID, progress?, transferStatus
//   memberEvent, callEvent  memberEvent: <MemberEvent>, callEvent: <CallEvent>
//   typingChanged           isTyping, senderID?, senderName?
//   participantsChanged     participants: [<Participant>]; all of them each time
//   historyPage             items: [<ChatItem>], hasMore; older items, the oldest first. Those the chat has are left out
//   connectionStateChanged  state: "connecting", "connected", "reconnecting" or "offline"
//
// THE COMMANDS, `{ command: name, ...fields }`. Ignore those of a capability the transport does not have, and any you do
// not know.
//
//   prompt                  text; answered by events that end with a messageEnd that has a stopReason
//   cancel                  the turn is to end now: send its messageEnd with the stopReason "cancelled". The chat has dropped
//                           the permission requests that were open and answers none of them: end them yourself, as
//                           canceled or rejected, where the other end waits for an answer
//   permissionResponse      requestID, optionID?; without an option the request was dismissed
//   setConfigOption         optionID, value; confirm with configOptionsChanged, the chat shows nothing before that
//   sendMessage             text, replyTo?, localID; in place of prompt, with `replies` or `messageIdentity`. It has no
//                           turn: the chat waits for no messageEnd. `replyTo` can be a localID the server has not
//                           confirmed yet
//   toggleReaction          itemID, emoji, add
//   editMessage             itemID, newText
//   deleteMessage           itemID
//   resendMessage           itemID; a message whose status is "failed". It can be one this transport has never seen, sent
//                           through another one or in an earlier session: answer with the status "failed" if you cannot
//   markRead                upToItemID
//   loadEarlier             beforeItemID, limit; answered by a historyPage. `beforeItemID` is the first item in the chat,
//                           which can be a localID the server has not confirmed yet. The chat asks again after a lost
//                           connection ("reconnecting" or "offline"), so a page can come twice
//   setTyping               isTyping
//   cancelFileTransfer      itemID

import { decodeEvent } from "./ChatModel.js";

/** The base of a transport: one that does nothing. See WRITING A TRANSPORT above. */
export class ChatTransport {
    /**
     * What the transport can do between people, each true or absent. The chat shows a feature only when its document
     * asks for it too. It is read once, when the transport is attached.
     *
     *   paging, typing, reactions, editing, deletion, replies, fileTransfer
     *   readReceipts            carries out markRead, and sends the status of messages
     *   messageIdentity         the server gives a sent message its id. Until messageIDConfirmed, the message is named by
     *                           the localID it was sent with, a failed one included
     *   reportsConnectionState  the composer waits for the state "connected"
     */
    get capabilities() {
        return {};
    }

    /** Begins the session. `emit(event)` sends an event to the chat. May return a promise. */
    start(emit) {}

    /** Carries out a command. May return a promise; the chat does not wait for it before the next command. */
    send(command) {}

    /** Ends the session. May return a promise. */
    stop() {}

    /**
     * Replaces what the other end is to know of the conversation by these messages, `[<ChatMessage>]`; none is a new
     * start. For a protocol where the client sends the history. In the middle of a turn, a "cancel" comes first. `condense`, `{ keepRecentTurns?, maxDigestTokens?,
     * backend? }`, asks for a summary of the older part; who cannot make one sends everything, never a part.
     */
    primeHistory(messages, condense) {}

    /** The ids of every item in the transcript, which the transport must not give to a new one. */
    reserveIDs(ids) {}
}

/**
 * A transport in use by a chat, for one session. It keeps the promises made to both: the events come in order, one at a
 * time and never inside a call to the transport, and none comes after stop.
 *
 * The store makes one for each transport and drops it with stop(), so an event of a replaced transport has no way to it.
 */
export class TransportSession {
    #transport;
    #onEvent;
    #logger;
    #isOpen = true;
    #isStarted = false;
    #waiting = [];

    constructor(transport, onEvent, logger) {
        this.#transport = transport;
        this.#onEvent = onEvent;
        this.#logger = logger;
    }

    /** The flags the transport sets to true, read again each time. */
    get capabilities() {
        const flags = {};
        try {
            const given = this.#transport.capabilities;
            if (typeof given !== "object" || given === null) return flags;
            for (const name of CAPABILITIES) {
                if (Object.hasOwn(given, name) && given[name] === true) flags[name] = true;
            }
        } catch (error) {
            // Read when the transport is attached: a throw would leave the chat half attached.
            this.#logger.log(`Chat transport: capabilities failed: ${errorText(error)}`, "error");
            return {};
        }
        return flags;
    }

    primeHistory(messages, condense) {
        this.#call("primeHistory", messages, condense);
    }

    reserveIDs(ids) {
        this.#call("reserveIDs", ids);
    }

    /** Starts the transport; a second call does nothing. */
    start() {
        if (this.#isStarted) return Promise.resolve();
        this.#isStarted = true;
        return this.#call("start", (event) => this.#receive(event));
    }

    send(command) {
        return this.#call("send", command);
    }

    /** Ends the session. Events that wait are dropped, and so is one whose handler calls this and those after it. */
    async stop() {
        if (!this.#isOpen) return;
        this.#isOpen = false;
        this.#waiting = [];
        try {
            await this.#transport.stop();
        } catch (error) {
            this.#logger.log(`Chat transport: stop failed: ${errorText(error)}`, "warning");
        }
    }

    async #call(method, ...argumentList) {
        if (!this.#isOpen) return;
        try {
            await this.#transport[method](...argumentList);
        } catch (error) {
            if (!this.#isOpen) return;
            const message = errorText(error);
            this.#logger.log(`Chat transport: ${method} failed: ${message}`, "error");
            this.#receive({ event: "error", message, recoverable: true });
        }
    }

    #receive(given) {
        if (!this.#isOpen) return;
        // Read at once: the transport may change the object after this. The chat gets a copy of the known fields.
        const event = decodeEvent(given);
        if (!event) {
            this.#logger.log(`Chat transport: dropping an event that cannot be read (${describe(given)})`, "warning");
            return;
        }
        this.#waiting.push(event);
        if (this.#waiting.length === 1) queueMicrotask(() => this.#deliver());
    }

    #deliver() {
        // The list grows while it is read: an event sent meanwhile is added to it and comes last.
        // Emptied also when the logger throws, or no later event would be delivered.
        const events = this.#waiting;
        try {
            for (let index = 0; index < events.length && this.#isOpen; index += 1) {
                try {
                    this.#onEvent(events[index]);
                } catch (error) {
                    this.#logger.log(`Chat: handling the event "${events[index].event}" failed: ${errorText(error)}`, "error");
                }
            }
        } finally {
            this.#waiting = [];
        }
    }
}

const CAPABILITIES = ["paging", "typing", "reactions", "editing", "deletion", "replies", "fileTransfer", "readReceipts",
    "messageIdentity", "reportsConnectionState"];

const describe = (event) => (typeof event?.event === "string" ? `"${event.event}"` : "no event name");

/** The text of a thrown value, which may be no Error: a string, a symbol, an object without toString. */
export function errorText(error) {
    try {
        return String(error?.message ?? error);
    } catch {
        return Object.prototype.toString.call(error);
    }
}
