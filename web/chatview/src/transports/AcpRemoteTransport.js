// The `acp-remote` transport: an agent on another computer, or on this one, behind a chatview-acp-bridge. A port of
// ACPRemoteTransport.swift of the ChatView package. A page that wants it imports it before the first chat is made:
//
//     import "./chatview/src/transports/AcpRemoteTransport.js";
//
// Settings: `url` (required: wss, or ws to this computer or a private network, or a path on the server of the page),
// `token`, `session` ("new" by default, "latest", or the id of one), `cwd` (the folder of a new session), `resumeAfterSeq`
// (with the id of a session: the number of the last resumeCheckpoint, so that only what came later is sent) and
// `handshakeTimeoutSeconds` (15 by default, 0 for no limit).
//
// THE TOKEN lets who has it run programs on the computer of the bridge. The bridge does not look at which page connects.
//
// A CONNECTION IS NOT THE SESSION. Connections come and go within one conversation (AcpRemoteLink.js), and the agent works
// on meanwhile. The bridge numbers all it sends in a session, and after a reconnect it sends what came after the last number
// seen here, the replay. So a turn is never over because a connection is: the end comes with the replay. The ids of messages
// are made from the numbers, and are the same on every device, except in a chat that shows more than one session (#idMark).

import { AcpRemoteError, bridgeAddress } from "./AcpRemoteConnection.js";
import { AcpRemoteLink, PageVisibility } from "./AcpRemoteLink.js";
import {
    contentText, integerOf, readCommands, readConfigOptions, readPermissionOptions, readPlan, readToolCall, readToolCallOfPermission,
    readToolCallUpdate, readUsage,
} from "./AcpRemoteWire.js";
import { isObject } from "../ChatModel.js";
import { ChatScheduler } from "../ChatScheduler.js";
import { ChatTransport } from "../ChatTransport.js";
import { registerTransport } from "../ChatTransportRegistry.js";

const NEW = "new", LATEST = "latest";
const NOT_SENT = "Not connected to the agent bridge; message not sent";
const REMEMBERED_ANSWERS = 64;
const SHORTEST_TOKEN = 8;
const LONGEST_STOP_WAIT = 10_000;

export class AcpRemoteTransport extends ChatTransport {
    #logger;
    #scheduler;
    #link;
    #emit = null;
    #selector;
    #folder;
    #connection = null; // while it is connected and the session is taken up

    // The session
    #sessionID;
    #isOwnSession = false; // begun here
    #options = [];
    #agent = {}; // what the bridge says about it
    #lastSeq = 0; // of what has been handled
    #replayEnd = 0; // the last number there was when the session was taken up
    #isReplaying = false;
    #early = null; // what comes before the chat knows the session
    #toldCheckpoint = 0;
    #hasToldEnd = false;
    #knownIDs = new Set(); // of the transcript, in its order, and those made here
    // Ends the ids of the items of this session. Every session counts from 1, so without it they could be those of another
    // session in the same transcript: "-<session>" where there was one before, and "-r1", "-r2" when this one has begun anew.
    #idMark = "";
    #markedSession; // the session the mark is for: chosen once, also when the first connection is lost before the session is told

    // Turns, by the numbers of the bridge
    #activeTurn = null;
    #lastEndedTurn = 0;
    // The prompts of which the bridge has not told yet, by their echo keys: { turn, sentOn, isStopped }. The key comes back
    // with the number of the turn, also when the answer to the prompt was lost.
    #prompts = new Map();
    // What Stop was pressed for, until it is over: one of these prompts, or `{ turn }`. The bridge ends whatever runs, so the
    // cancel goes out only while this very turn does, and again after a reconnect: `cancelSentOn` is the connection it went
    // out on. `before` is an earlier one, for a turn that has not ended yet.
    #stopped = null;
    #promptWaiters = []; // the `resolve` of each prompt that is held back

    // The permission requests, by their keys. The bridge asks again after a reconnect.
    #answers = new Map(); // given, and not confirmed yet: an option's id, or null
    #askers = new Map(); // { params, resolves } of the requests that wait for the user
    #shownKeys = new Set();

    #openMessage = null; // { id, role }
    #openThoughtID = null;

    constructor(config, logger, scheduler = new ChatScheduler(), page = new PageVisibility()) {
        super();
        const settings = isObject(config?.settings) ? config.settings : {};
        const url = bridgeAddress(settings.url);
        if (settings.allowInsecure === true) {
            logger.log("acp-remote: allowInsecure has no effect on the web; ws goes to private addresses only", "warning");
        }
        const token = typeof settings.token === "string" ? settings.token.trim() : "";
        // It could not be kept out of messages, as it can be a part of any word, and it can be guessed. The bridge takes one
        // that somebody has chosen, and makes much longer ones itself.
        if (token !== "" && token.length < SHORTEST_TOKEN) {
            throw new Error(`the token of acp-remote has less than ${SHORTEST_TOKEN} characters; give the bridge a long random one`);
        }
        this.#logger = logger;
        this.#scheduler = scheduler;
        this.#selector = typeof settings.session === "string" && settings.session !== "" ? settings.session : NEW;
        this.#folder = typeof settings.cwd === "string" ? settings.cwd : undefined;
        this.#lastSeq = this.#firstCursor(settings.resumeAfterSeq);
        this.#link = new AcpRemoteLink({
            url, token,
            handshakeTimeout: handshakeTimeout(settings.handshakeTimeoutSeconds),
            scheduler, logger, page,
            establish: (connection, handshake) => this.#establish(connection, handshake),
            isTurnRunning: () => this.#activeTurn !== null || this.#prompts.size > 0,
            onNotification: (method, params) => {
                if (this.#early) this.#early.push({ take: () => this.#take(method, params) });
                else this.#take(method, params);
            },
            onRequest: (method, params) => {
                if (method !== "session/request_permission" || typeof params.requestKey !== "string") return undefined;
                if (!this.#early) return this.#askPermission(params);
                return new Promise((resolve, reject) => this.#early.push({
                    isRequest: true, take: () => this.#askPermission(params).then(resolve, reject),
                }));
            },
            onState: (state) => this.#tell({ event: "connectionStateChanged", state }),
            onError: (message, recoverable) => this.#tell({ event: "error", message, recoverable }),
            onLost: () => {
                this.#connection = null; // and a cancel that went out on it was perhaps not heard
                this.#releasePrompts();
                // The bridge asks again what nobody has seen, unless it is settled by then.
                for (const key of this.#askers.keys()) if (!this.#shownKeys.has(key)) this.#askers.delete(key);
            },
        });
    }

    // A number of another session would skip a part of this one.
    #firstCursor(given) {
        if (given === undefined || given === null) return 0;
        if (this.#selector === NEW || this.#selector === LATEST) {
            this.#logger.log(`acp-remote: ignoring resumeAfterSeq with session '${this.#selector}'; it needs the id of a session`, "warning");
            return 0;
        }
        if (integerOf(given) >= 0) return given;
        this.#logger.log("acp-remote: ignoring a resumeAfterSeq that is no number of the bridge", "warning");
        return 0;
    }

    get capabilities() {
        return { reportsConnectionState: true };
    }

    start(emit) {
        this.#emit = emit;
        return this.#link.start();
    }

    stop() {
        this.#emit = null;
        this.#connection = null;
        this.#link.stop(); // open permission requests get no answer: that a page goes away says nothing about them
        this.#releasePrompts();
    }

    send(command) {
        if (!this.#emit) return undefined;
        switch (command.command) {
            case "prompt":
                return this.#sendPrompt(command.text);
            case "cancel":
                this.#cancel();
                break;
            case "permissionResponse":
                this.#answerPermission(command.requestID, command.optionID ?? null);
                break;
            case "setConfigOption":
                return this.#setOption(command.optionID, command.value);
            default: // no capabilities between people, so no other command is meant for it
        }
        return undefined;
    }

    // Added to those given before: the store gives an item from the host on its own.
    reserveIDs(ids) {
        for (const id of ids) this.#knownIDs.add(id);
    }

    #tell(event) {
        this.#emit?.(event);
    }

    // MARK: - The session

    async #establish(connection, handshake) {
        this.#agent = handshake;
        this.#early = [];
        const target = this.#sessionID ?? (this.#selector === LATEST ? await this.#latestSession(connection) : this.#selector);
        if (target === NEW) await this.#beginSession(connection);
        else await this.#attach(connection, target);
        if (connection.isClosed) throw new AcpRemoteError("The connection to the agent bridge was closed");
        this.#connection = connection;
        this.#isReplaying = true;
        this.#settleStop();
        const early = this.#early;
        this.#early = null;
        for (const { take } of early) take();
        this.#lookForReplayEnd();
    }

    // The bridge lists the one used last first.
    async #latestSession(connection) {
        const { sessions } = await connection.request("bridge/sessions", {});
        const known = Array.isArray(sessions) ? sessions.filter((session) => typeof session?.sessionId === "string") : [];
        return (known.find(({ state }) => state === "live") ?? known[0])?.sessionId ?? NEW;
    }

    async #beginSession(connection) {
        const result = await connection.request("session/new", this.#folder === undefined ? {} : { cwd: this.#folder });
        if (typeof result.sessionId !== "string") throw new AcpRemoteError("The agent bridge has begun a session without an id");
        this.#isOwnSession = true;
        if (this.#marks().length > 0) this.#idMark = `-${result.sessionId}`;
        this.#markedSession = result.sessionId;
        this.#announce(result.sessionId, result, false);
    }

    async #attach(connection, sessionID) {
        const isKnown = this.#sessionID !== undefined;
        if (this.#markedSession !== sessionID) {
            this.#idMark = this.#markInTranscript(sessionID);
            this.#markedSession = sessionID;
        }
        const attach = () => connection.request("bridge/attach", { sessionId: sessionID, afterSeq: this.#lastSeq });
        let result = await attach();
        if ((integerOf(result.latestSeq) ?? 0) < this.#lastSeq) {
            this.#logger.log("acp-remote: the session has fewer entries than were seen before; reading it from its beginning", "warning");
            this.#beginAnew();
            this.#early = this.#early.filter(({ isRequest }) => isRequest); // the entries come again
            result = await attach();
        }
        this.#replayEnd = integerOf(result.latestSeq) ?? 0;
        this.#activeTurn = integerOf(result.activeTurn) ?? null;
        this.#announce(sessionID, result, isKnown);
        if (result.state === "ended") this.#tellEnd(result.endedReason);
    }

    // The session is not what it was: its numbers, those of its turns, and the keys of its questions begin at 1 again. What is
    // shown stays, and what comes gets other ids.
    #beginAnew() {
        if (this.#activeTurn !== null) { // nobody will tell how it has ended
            const itemID = this.#openMessage?.id ?? `acpr-turn-${this.#lastSeq}${this.#idMark}`;
            this.#tell({ event: "messageEnd", itemID, stopReason: "error" });
            this.#openMessage = null;
        }
        this.#closeOpenItems();
        this.#lastSeq = this.#toldCheckpoint = this.#lastEndedTurn = 0;
        this.#activeTurn = null;
        for (const prompt of this.#prompts.values()) prompt.turn = prompt.before = undefined; // the replay tells whether it has arrived
        if (![...this.#prompts.values()].includes(this.#stopped)) this.#stopped = null;
        // An answer would otherwise be taken for that to another question with the same key.
        for (const key of this.#shownKeys) this.#tell({ event: "permissionResolved", requestID: key });
        for (const answers of [this.#answers, this.#askers, this.#shownKeys]) answers.clear();
        const [, base] = /^(.*?)(?:-r\d+)?$/s.exec(this.#idMark);
        const marks = new Set(this.#marks());
        for (let number = 1; marks.has(this.#idMark); number += 1) this.#idMark = `${base}-r${number}`;
    }

    // The chat hears of the session before anything that happened in it.
    #announce(sessionID, result, resumed) {
        const options = readConfigOptions(result);
        if (options.length > 0) this.#options = options;
        this.#sessionID = sessionID;
        this.#tell({ event: "sessionReady", sessionID, configOptions: this.#options });
        const { agentInfo, agentCapabilities, protocolVersion } = this.#agent;
        const sessionInfo = {
            sessionId: sessionID, resumed,
            canLoadSession: agentCapabilities?.loadSession === true,
            canPrime: agentCapabilities?.sessionPrime === true,
        };
        // The number of the agent's process is left out: it is one on another computer.
        if (typeof agentInfo?.name === "string") sessionInfo.agentName = agentInfo.name;
        if (typeof agentInfo?.version === "string") sessionInfo.agentVersion = agentInfo.version;
        if (integerOf(protocolVersion) !== undefined) sessionInfo.protocolVersion = protocolVersion;
        this.#tell({ event: "sessionInfo", sessionInfo });
    }

    #tellEnd(reason) {
        if (this.#hasToldEnd) return;
        this.#hasToldEnd = true;
        const why = typeof reason === "string" ? reason : "unknown";
        this.#tell({ event: "error", message: `The remote agent session has ended (${why})`, recoverable: false });
    }

    async #setOption(configId, value) {
        if (!this.#connection) return;
        try {
            const change = { sessionId: this.#sessionID, configId, type: "select", value };
            const options = readConfigOptions(await this.#connection.request("session/set_config_option", change));
            if (options.length === 0) return;
            this.#options = options;
            this.#tell({ event: "configOptionsChanged", configOptions: options });
        } catch (error) {
            this.#logger.log(`acp-remote: the option was not set: ${error.message}`, "warning");
        }
    }

    // MARK: - Turns

    // It is not kept for a later connection: a message that goes out minutes after it was written surprises.
    async #sendPrompt(text) {
        const echoKey = newKey();
        const prompt = { turn: undefined, sentOn: null, isStopped: false };
        this.#prompts.set(echoKey, prompt);
        await this.#link.whenDecided();
        await this.#whenItMayGo(echoKey, prompt);
        if (prompt.isStopped) return;
        const connection = this.#connection;
        if (!connection) {
            this.#prompts.delete(echoKey);
            this.#tell({ event: "error", message: NOT_SENT, recoverable: true });
            return;
        }
        prompt.sentOn = connection;
        try {
            const given = { sessionId: this.#sessionID, prompt: [{ type: "text", text }], echoKey };
            const { turn } = await connection.request("session/prompt", given);
            this.#turnBegins(integerOf(turn), prompt);
            this.#settleStop();
        } catch (error) {
            if (error.code === undefined) return; // the connection was lost, and the replay tells whether the prompt has arrived
            this.#prompts.delete(echoKey);
            if (this.#stopped === prompt) this.#forgetStop();
            this.#tell({ event: "error", message: error.message, recoverable: true });
        }
    }

    // Told twice for a prompt from here, and in any order with its end. Of a replayed one, the attach has said whether its
    // turn still runs: its end can come later in the replay, and a Stop would go out for nothing running, or for a later turn.
    #turnBegins(turn, prompt, isReplayed = false) {
        if (turn === undefined) return;
        if (prompt) prompt.turn = turn;
        if (!isReplayed && turn > this.#lastEndedTurn) this.#activeTurn = Math.max(this.#activeTurn ?? 0, turn);
    }

    #cancel() {
        const prompt = [...this.#prompts.values()].at(-1);
        // The turn that runs is not that of the prompt, and its questions are not ended by this Stop.
        const isOthers = prompt !== undefined && prompt.turn === undefined && this.#activeTurn !== null;
        if (!isOthers) this.#endOpenPermissions();
        if (prompt?.sentOn === null) {
            this.#takeBackPrompts();
            if (isOthers) this.#showPermissionsAgain();
            return;
        }
        if (prompt) prompt.isStopped = true;
        if (!prompt && this.#activeTurn === null) return;
        // The cancel is out already. Another could end the turn that begins after this one.
        const turn = prompt ? prompt.turn : this.#activeTurn;
        if (this.#isStopSent && turn !== undefined && this.#stopped.turn === turn) return;
        if (isOthers && this.#stopped !== prompt) prompt.before = this.#stopped;
        this.#stopped = prompt ?? { turn: this.#activeTurn };
        this.#settleStop();
    }

    get #isStopSent() {
        return this.#connection !== null && this.#stopped?.cancelSentOn === this.#connection;
    }

    // All that wait, and not only the last one: the others would begin a turn after the Stop.
    #takeBackPrompts() {
        for (const [echoKey, prompt] of [...this.#prompts]) {
            if (prompt.sentOn !== null) continue;
            prompt.isStopped = true;
            this.#prompts.delete(echoKey);
            this.#tell({ event: "messageEnd", itemID: `acpr-prompt-${echoKey}`, stopReason: "cancelled" });
        }
        this.#releasePrompts();
    }

    // Sends the cancel if it is known that the stopped turn runs, and forgets it if it is known that it does not.
    #settleStop() {
        const stopped = this.#stopped;
        if (!stopped || this.#isStopSent || !this.#connection) return;
        // The bridge has not said yet whether it takes the prompt. Another turn can run, also one nobody here knows of. The
        // answer to the prompt tells, or its bridge/user_message, or the replay when the connection was lost since.
        if (stopped.turn === undefined && (stopped.sentOn === this.#connection || this.#isReplaying)) return;
        if (stopped.turn !== undefined && stopped.turn === this.#activeTurn) {
            this.#connection.notify("session/cancel", { sessionId: this.#sessionID });
            stopped.cancelSentOn = this.#connection;
            this.#stopIsSent();
        } else {
            this.#forgetStop();
        }
    }

    #stopIsSent() {
        this.#releasePrompts(); // from now on they wait for a limited time
        for (const key of [...this.#askers.keys()]) this.#decidePermission(key);
    }

    // The bridge refuses a prompt while a turn runs, so one that comes after a Stop waits for the end of the stopped turn. It
    // waits no longer than LONGEST_STOP_WAIT once the cancel is out: the bridge may refuse it then, and the user reads why.
    // Before the cancel it never goes out, as the cancel would end its turn. A lost connection and a Stop end the wait.
    async #whenItMayGo(echoKey, prompt) {
        const timer = `acp-remote.prompt.${echoKey}`;
        let isLimited = false;
        let hasWaited = false;
        while (this.#connection && this.#stopped && !prompt.isStopped && !hasWaited) {
            if (this.#isStopSent && !isLimited) {
                isLimited = true;
                this.#scheduler.schedule(timer, LONGEST_STOP_WAIT, () => {
                    hasWaited = true;
                    this.#releasePrompts();
                });
            }
            await new Promise((resolve) => this.#promptWaiters.push(resolve));
        }
        this.#scheduler.cancel(timer);
    }

    #forgetStop() {
        const before = this.#stopped?.before;
        if (before && before.turn === this.#activeTurn) { // that one is to end still
            this.#stopped = before;
            // The bridge has heard it on this connection. Another cancel could end the turn that begins after this one.
            if (this.#isStopSent) this.#stopIsSent();
            else this.#settleStop();
            return;
        }
        this.#stopped = null;
        this.#releasePrompts();
        this.#showPermissionsAgain();
    }

    // Each looks again whether it may go, in the order they were written.
    #releasePrompts() {
        for (const resolve of this.#promptWaiters.splice(0)) resolve();
    }

    // At the end, everything that happened before the reconnect has come. A prompt that is not in it has never arrived.
    #lookForReplayEnd() {
        if (!this.#isReplaying || this.#lastSeq < this.#replayEnd) return;
        this.#isReplaying = false;
        for (const [echoKey, { turn, sentOn, isStopped }] of this.#prompts) {
            if (sentOn === null || sentOn === this.#connection || turn !== undefined) continue;
            this.#prompts.delete(echoKey);
            if (isStopped) this.#tell({ event: "messageEnd", itemID: `acpr-prompt-${echoKey}`, stopReason: "cancelled" });
            else this.#tell({ event: "error", message: NOT_SENT, recoverable: true });
        }
        this.#settleStop();
        if (this.#toldCheckpoint !== this.#lastSeq) this.#tellCheckpoint();
    }

    // What the host has saved by now, and this number, are of the same moment only while no turn runs, and no prompt of
    // this page is on its way: the saved transcript has that one, and its bridge/user_message would come again.
    #tellCheckpoint() {
        if (this.#activeTurn !== null || this.#prompts.size > 0 || this.#lastSeq === 0) return;
        this.#toldCheckpoint = this.#lastSeq;
        this.#tell({ event: "resumeCheckpoint", sessionID: this.#sessionID, afterSeq: this.#lastSeq });
    }

    // MARK: - Permissions

    // Resolves with the answer for the bridge. It is recorded at once: that it is settled can be the very next message.
    async #askPermission(params) {
        const { requestKey: key } = params;
        const answer = new Promise((resolve) => {
            this.#askers.set(key, { params, resolves: [...this.#askers.get(key)?.resolves ?? [], resolve] });
        });
        this.#decidePermission(key);
        return outcomeOf(await answer);
    }

    // Answers the request if the answer is known, and asks the user otherwise.
    #decidePermission(key) {
        if (this.#stopped && !this.#isStopSent) return; // until it is known whether the turn of the request is to end
        if (this.#stopped && !this.#answers.has(key)) this.#remember(key, null); // it is, and nobody is asked any more
        if (this.#answers.has(key)) this.#releaseAskers(key, this.#answers.get(key));
        else if (!this.#shownKeys.has(key)) this.#showPermission(key, this.#askers.get(key).params); // asked again, the card stays
    }

    // The chat drops all questions when Stop is pressed. Those of a turn that goes on come back.
    #showPermissionsAgain() {
        for (const key of [...this.#askers.keys()]) {
            this.#shownKeys.delete(key);
            this.#decidePermission(key);
        }
    }

    #showPermission(key, { toolCall, options }) {
        this.#shownKeys.add(key);
        const update = readToolCallOfPermission(toolCall);
        if (update) this.#tell({ event: "toolCallUpdate", update });
        const title = typeof toolCall?.title === "string" ? toolCall.title : "Allow this action?";
        const request = { id: key, title, options: readPermissionOptions(options) };
        if (typeof toolCall?.toolCallId === "string") request.toolCallID = toolCall.toolCallId;
        this.#tell({ event: "permissionRequest", request });
    }

    // Kept until the bridge confirms it, as the connection may be lost already. The first answer counts, for the bridge too:
    // an "allow" that comes after a Stop changes nothing.
    #answerPermission(key, optionID) {
        if (this.#answers.has(key)) return;
        if (this.#stopped && !this.#isStopSent) return; // if its turn goes on, it is asked again
        this.#remember(key, optionID);
        this.#releaseAskers(key, optionID);
    }

    // Also those with an answer that waits for a reconnect: an "allow" would go out before the cancel. The chat has dropped
    // the requests, but not one that is on its way to it.
    #endOpenPermissions() {
        for (const key of this.#shownKeys) {
            this.#remember(key, null);
            this.#releaseAskers(key, null);
            this.#tell({ event: "permissionResolved", requestID: key });
        }
    }

    #remember(key, optionID) {
        this.#answers.set(key, optionID);
        if (this.#answers.size > REMEMBERED_ANSWERS) this.#answers.delete(this.#answers.keys().next().value);
    }

    #releaseAskers(key, optionID) {
        const resolves = this.#askers.get(key)?.resolves ?? [];
        this.#askers.delete(key);
        for (const resolve of resolves) resolve(optionID);
    }

    // MARK: - What the bridge tells

    #take(method, params) {
        const seq = integerOf(params.seq);
        if (seq === undefined) {
            this.#logger.log("acp-remote: dropping a message without a number", "warning");
            return;
        }
        if (seq <= this.#lastSeq) return; // seen
        try {
            this.#handle(method, params, seq);
        } catch (error) { // what comes after it counts, and the end of the replay, for which others wait
            this.#logger.log(`acp-remote: message ${seq} could not be handled (${error?.name})`, "error");
        }
        this.#lastSeq = seq; // after it has been handled: what is behind this number is not sent again
        if (method === "bridge/turn_ended") this.#tellCheckpoint();
        this.#settleStop();
        this.#lookForReplayEnd();
    }

    #handle(method, params, seq) {
        switch (method) {
            case "session/update":
                this.#takeUpdate(isObject(params.update) ? params.update : {}, seq);
                break;
            case "bridge/user_message":
                this.#takePrompt(params, seq);
                break;
            case "bridge/turn_ended":
                this.#endTurn(params, seq);
                break;
            case "bridge/permission_resolved":
                this.#endPermission(params);
                break;
            case "bridge/session_ended":
                this.#closeOpenItems();
                this.#tellEnd(params.reason);
                break;
            default:
                this.#logger.log("acp-remote: ignoring a message of an unknown kind", "info");
        }
    }

    #takeUpdate(update, seq) {
        switch (update.sessionUpdate) {
            case "agent_message_chunk":
                this.#addText(contentText(update.content), "agent", seq);
                break;
            case "user_message_chunk":
                this.#addText(contentText(update.content), "local", seq);
                break;
            case "agent_thought_chunk":
                this.#addThought(contentText(update.content), seq);
                break;
            case "tool_call":
                this.#closeOpenItems();
                this.#tell({ event: "toolCall", toolCall: readToolCall(update) });
                break;
            case "tool_call_update":
                this.#tell({ event: "toolCallUpdate", update: readToolCallUpdate(update) });
                break;
            case "plan":
                this.#tell({ event: "plan", plan: readPlan(update) });
                break;
            case "usage_update": {
                const usage = readUsage(update);
                if (usage) this.#tell({ event: "usage", usage });
                break;
            }
            case "current_mode_update":
                if (typeof update.currentModeId === "string") this.#tell({ event: "currentModeChanged", modeID: update.currentModeId });
                break;
            case "available_commands_update":
                this.#tell({ event: "commandsAvailable", commands: readCommands(update) });
                break;
            default:
                this.#logger.log("acp-remote: ignoring a session update of an unknown kind", "info");
        }
    }

    // One from here is in the chat already. Otherwise it was written on another device, or here before the page was loaded.
    #takePrompt({ echoKey, turn, content }, seq) {
        const prompt = this.#prompts.get(echoKey);
        this.#prompts.delete(echoKey);
        this.#turnBegins(integerOf(turn), prompt, seq <= this.#replayEnd);
        const text = prompt ? "" : contentText(content);
        if (text === "") return;
        this.#closeOpenItems();
        const itemID = this.#itemID("m", seq);
        this.#tell({ event: "messageStart", itemID, role: "local" });
        this.#tell({ event: "messageDelta", itemID, text });
        this.#tell({ event: "messageEnd", itemID });
    }

    #endTurn({ turn, stopReason }, seq) {
        const ended = integerOf(turn) ?? this.#activeTurn ?? 0;
        this.#lastEndedTurn = Math.max(this.#lastEndedTurn, ended);
        if (this.#activeTurn !== null && this.#activeTurn <= ended) this.#activeTurn = null; // the replay has the ends of earlier ones
        if (this.#stopped?.turn <= ended) this.#forgetStop();
        const itemID = this.#openMessage?.id ?? this.#itemID("turn", seq);
        this.#openMessage = null;
        this.#openThoughtID = null;
        // For each turn, also one without a message: this is what lets the chat take the next prompt.
        this.#tell({ event: "messageEnd", itemID, stopReason: typeof stopReason === "string" ? stopReason : "end_turn" });
    }

    #endPermission({ requestKey: key, outcome }) {
        if (typeof key !== "string") return;
        this.#answers.delete(key);
        this.#shownKeys.delete(key);
        this.#releaseAskers(key, null); // answered on another device, or not in time
        this.#tell({ event: "permissionResolved", requestID: key });
        if (outcome === "timeout") this.#tell({ event: "system", text: "The permission request timed out and was declined" });
    }

    // MARK: - Messages in pieces

    #addText(text, role, seq) {
        // White space alone begins no message. Some agents send it before the first word.
        if (text === "" || (!this.#openMessage && text.trim() === "")) return;
        this.#openThoughtID = null;
        if (this.#openMessage?.role !== role) {
            this.#closeOpenItems();
            this.#openMessage = { id: this.#itemID("m", seq), role };
            this.#tell({ event: "messageStart", itemID: this.#openMessage.id, role });
        }
        this.#tell({ event: "messageDelta", itemID: this.#openMessage.id, text });
    }

    #addThought(text, seq) {
        if (text === "") return;
        const itemID = this.#openThoughtID ?? this.#itemID("t", seq);
        this.#closeOpenItems();
        this.#openThoughtID = itemID;
        this.#tell({ event: "thoughtDelta", itemID, text });
    }

    #closeOpenItems() {
        if (this.#openMessage) this.#tell({ event: "messageEnd", itemID: this.#openMessage.id });
        this.#openMessage = null;
        this.#openThoughtID = null;
    }

    // In a session that was begun here, no number comes twice: an id that is there is from another one, in a transcript that
    // the host has given meanwhile.
    #itemID(kind, seq) {
        let id = `acpr-${kind}-${seq}${this.#idMark}`;
        if (this.#isOwnSession && this.#knownIDs.has(id)) id += `-${this.#sessionID}`;
        this.#knownIDs.add(id);
        return id;
    }

    // Those of the ids that are there, in their order.
    #marks() {
        return [...this.#knownIDs].map((id) => /^acpr-[mt]-\d+(.*)$/s.exec(id)?.[1]).filter((mark) => mark !== undefined);
    }

    // A transcript does not tell which session it is from. If it has ids with the mark of this one, they go on. Otherwise
    // those without the name of a session are taken as from this one: the host has given both.
    #markInTranscript(sessionID) {
        const marks = this.#marks().reverse(); // the last counts, as the session may have begun anew
        return marks.find((mark) => mark === `-${sessionID}` || mark.startsWith(`-${sessionID}-r`))
            ?? marks.find((mark) => /^(?:-r\d+)?$/.test(mark)) ?? "";
    }
}

const outcomeOf = (optionID) => ({ outcome: optionID === null ? { outcome: "cancelled" } : { outcome: "selected", optionId: optionID } });

// crypto.randomUUID is only there in a page over https.
const newKey = () => Array.from(crypto.getRandomValues(new Uint8Array(16)), (byte) => byte.toString(16).padStart(2, "0")).join("");

// In milliseconds. 0 is no limit, and the longest is a day.
function handshakeTimeout(seconds) {
    if (typeof seconds !== "number") return 15_000;
    return seconds > 0 ? Math.min(seconds, 86_400) * 1000 : 0;
}

registerTransport("acp-remote", (config, logger) => new AcpRemoteTransport(config, logger));
