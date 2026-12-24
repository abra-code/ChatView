// The `openai-sse` transport: a server with the chat completions API of OpenAI, as llama-server, mlx_lm.server and many
// others have it. A port of OpenAIChatTransport.swift of the ChatView package. A page that wants it imports it before the
// first chat is made:
//
//     import "./chatview/src/transports/OpenAIChatTransport.js";
//
// Settings: `baseURL` (required, such as "http://127.0.0.1:8080/v1", or a path on the server of the page, such as "/v1"),
// `model` ("auto" by default: the first one the server lists), `apiKey`, `systemPrompt`, and `params`, which go into each
// request as they are ({ "temperature": 0.8 }; a `max_tokens` of 0 is left out).
//
// THE KEY can be read by everyone who can open the page, whatever the page does with it. So a public page needs a server of
// its own in between, which checks who is asking and adds the key (`baseURL: "/v1"`). `apiKey` is for a page that only you
// can open, or for a key the user types in. No key, address or path is in a log or an error of this transport.
//
// The server remembers nothing, so the whole conversation goes along each time and is kept here. A tool that the model
// calls is shown and not run.

import { pageAddress } from "./PageAddress.js";
import { ChatFetch } from "./ChatFetch.js";
import { readObject } from "../ChatModel.js";
import { ChatScheduler } from "../ChatScheduler.js";
import { ChatSecrets } from "./ChatSecrets.js";
import { ChatTransport, errorText } from "../ChatTransport.js";
import { registerTransport } from "../ChatTransportRegistry.js";
import { ERROR_LIMIT, errorInAnswer, eventData, firstModel, readableArguments, readChunk, refusalText, requestBody } from "./OpenAIWire.js";
import { isPrivateAddress } from "./PrivateAddress.js";

const AUTO = "auto";
const REFUSAL_LIMIT = 8192;
const MODEL_LIST_LIMIT = 16 * 1024 * 1024;
const WIRE_ROLES = { local: "user", remote: "user", agent: "assistant", system: "system" };
const TOOL_NOTICE = "The model requested tool call(s); the openai-sse transport renders them but does not execute them. "
    + "Use an agent transport (e.g. \"acp\") for tool execution.";

export class OpenAIChatTransport extends ChatTransport {
    #logger;
    #scheduler;
    #chatURL;
    #modelsURL;
    #apiKey;
    #secrets;
    #systemPrompt;
    #params;
    #model; // a promise from start on: a prompt that comes before the server has named its model waits for it
    #modelRequest = null;
    #conversation = []; // as the server gets it: [{ role, content }]
    #turnCount = 0;
    #turn = null; // the one that runs. One that is not here any more tells nothing
    #emit = null;

    constructor(config, logger, scheduler = new ChatScheduler()) {
        super();
        const settings = typeof config?.settings === "object" && config.settings !== null ? config.settings : {};
        const text = (name) => (typeof settings[name] === "string" ? settings[name].trim() : "");
        const base = baseAddress(text("baseURL"));
        this.#chatURL = addressOf(base, "/chat/completions");
        this.#modelsURL = addressOf(base, "/models");
        this.#apiKey = text("apiKey");
        // The browser would say so with the key in its message.
        if (/[^\x21-\x7e]/.test(this.#apiKey)) throw new Error("transport.apiKey has a character that no key can have, such as a space");
        this.#secrets = new ChatSecrets(this.#apiKey, base);
        this.#systemPrompt = typeof settings.systemPrompt === "string" ? settings.systemPrompt : "";
        this.#params = typeof settings.params === "object" && !Array.isArray(settings.params) ? settings.params : {};
        this.#model = text("model") || AUTO;
        this.#logger = logger;
        this.#scheduler = scheduler;
        if (this.#apiKey !== "" && base.protocol === "http:" && !isPrivateAddress(base)) {
            logger.log("openai-sse: the API key goes to a public address over http, where others on the way can read it; "
                + "use an https address if the server has one", "warning");
        }
    }

    async start(emit) {
        this.#emit = emit;
        this.#model = this.#model === AUTO ? this.#firstModel() : Promise.resolve(this.#model);
        const model = await this.#model;
        // One choice is shown as a text, without a menu.
        const option = { id: "model", name: "Model", category: "model", currentValue: model, options: [{ value: model, name: model }] };
        emit({ event: "sessionReady", sessionID: "openai-sse", configOptions: [option] });
    }

    send(command) {
        if (!this.#emit) return undefined;
        switch (command.command) {
            case "prompt":
                return this.#runTurn(command.text);
            case "cancel":
                this.#cancelTurn();
                break;
            case "setConfigOption":
                this.#logger.log("openai-sse: session options are read-only in this transport; ignoring setConfigOption", "verbose");
                break;
            default: // no capabilities and no permission requests, so no other command is meant for it
        }
        return undefined;
    }

    stop() {
        this.#dropTurn();
        this.#modelRequest?.stop();
        this.#emit = null;
    }

    // The turn that runs belongs to the conversation that is gone, and tells nothing of its end.
    primeHistory(messages) {
        this.#dropTurn();
        this.#conversation = messages.filter(({ text }) => text !== "").map(({ role, text }) => ({ role: WIRE_ROLES[role], content: text }));
    }

    // A message and the thought before it have the same number.
    reserveIDs(ids) {
        for (const id of ids) {
            const number = Number(/^openai-(?:msg|thought)-(\d{1,15})$/.exec(id)?.[1] ?? 0);
            this.#turnCount = Math.max(this.#turnCount, number);
        }
    }

    // MARK: - A turn

    async #runTurn(prompt) {
        this.#cancelTurn();
        this.#turnCount += 1;
        const turn = {
            messageID: `openai-msg-${this.#turnCount}`,
            thoughtID: `openai-thought-${this.#turnCount}`,
            request: new ChatFetch(this.#chatURL, this.#scheduler),
            content: "",
            toolCalls: new Map(),
            finishReason: "stop",
        };
        this.#turn = turn;
        this.#conversation.push({ role: "user", content: prompt });
        try {
            const model = await this.#model; // a turn that has ended meanwhile has stopped its request, which then fails at once
            const system = this.#systemPrompt === "" ? [] : [{ role: "system", content: this.#systemPrompt }];
            const status = await turn.request.send({
                method: "POST",
                headers: { ...this.#headers("text/event-stream"), "Content-Type": "application/json" },
                body: requestBody(model, [...system, ...this.#conversation], this.#params),
            });
            if (status !== 200) {
                const body = await turn.request.text(REFUSAL_LIMIT);
                // The decoder drops a byte order mark and a character that the limit cuts.
                const isCut = new TextEncoder().encode(body).length >= REFUSAL_LIMIT - 6;
                this.#failTurn(turn, this.#secrets.removedFrom(refusalText(status, body), isCut));
                return;
            }
            for await (const line of turn.request.lines()) {
                if (this.#turn !== turn) return;
                const data = eventData(line);
                if (data === "[DONE]") break;
                const chunk = data === null ? null : readObject(data);
                if (!chunk) continue;
                const failure = errorInAnswer(chunk);
                if (failure !== null) {
                    const message = this.#secrets.removedFrom(failure.slice(0, ERROR_LIMIT), failure.length > ERROR_LIMIT);
                    this.#failTurn(turn, `openai-sse: the server ended the answer with an error: ${message}`);
                    return;
                }
                this.#take(turn, readChunk(chunk));
            }
        } catch (error) {
            this.#failTurn(turn, `openai-sse request failed: ${errorText(error)}`);
            return;
        }
        if (this.#turn !== turn) return;
        this.#showToolCalls(turn);
        this.#endTurn(turn, turn.finishReason);
    }

    #take(turn, { content, reasoning, toolCalls, finishReason, usage }) {
        if (reasoning) this.#emit({ event: "thoughtDelta", itemID: turn.thoughtID, text: reasoning });
        if (content) {
            if (turn.content === "") this.#emit({ event: "messageStart", itemID: turn.messageID, role: "agent" });
            turn.content += content;
            this.#emit({ event: "messageDelta", itemID: turn.messageID, text: content });
        }
        // A call comes in pieces too. The index says which of them go together.
        for (const { index, id, name, argumentsText } of toolCalls) {
            const call = turn.toolCalls.get(index) ?? { id: `openai-tool-${index}`, name: "", argumentsText: "" };
            turn.toolCalls.set(index, { id: id || call.id, name: name || call.name, argumentsText: call.argumentsText + (argumentsText ?? "") });
        }
        if (usage) this.#emit({ event: "usage", usage });
        turn.finishReason = finishReason || turn.finishReason;
    }

    #showToolCalls(turn) {
        const calls = [...turn.toolCalls].sort(([a], [b]) => a - b).map(([, call]) => call);
        for (const { id, name, argumentsText } of calls) {
            const rawInput = readableArguments(argumentsText);
            this.#emit({ event: "toolCall", toolCall: {
                id, title: name || "Tool call", kind: "other", status: "completed", contentText: "", ...(rawInput === undefined ? {} : { rawInput }),
            } });
        }
        if (calls.length > 0) this.#emit({ event: "system", text: TOOL_NOTICE });
    }

    // What the user has asked stays in the conversation, and so does the part of the answer that was there.
    #cancelTurn() {
        const turn = this.#turn;
        if (!turn) return;
        this.#endTurn(turn, "cancelled");
        turn.request.stop();
    }

    #failTurn(turn, message) {
        if (this.#turn !== turn) return;
        // Asked again and again, a question nobody has answered would be there as often, and some servers refuse that.
        if (turn.content === "") this.#conversation.pop();
        this.#emit({ event: "error", message, recoverable: true });
        this.#endTurn(turn, "error");
    }

    #endTurn(turn, stopReason) {
        this.#turn = null;
        if (turn.content !== "") this.#conversation.push({ role: "assistant", content: turn.content });
        this.#emit({ event: "messageEnd", itemID: turn.messageID, stopReason });
    }

    #dropTurn() {
        const turn = this.#turn;
        this.#turn = null;
        turn?.request.stop();
    }

    // MARK: - Requests

    async #firstModel() {
        const request = new ChatFetch(this.#modelsURL, this.#scheduler);
        this.#modelRequest = request;
        let reason = "it lists none";
        try {
            const status = await request.send({ headers: this.#headers("application/json") });
            const model = status === 200 ? firstModel(await request.text(MODEL_LIST_LIMIT)) : undefined;
            if (model) return model;
            if (status !== 200) reason = `HTTP ${status}`;
        } catch (error) {
            reason = errorText(error);
        }
        request.stop();
        if (this.#emit) {
            this.#logger.log(`openai-sse: could not get a model from the server (${reason}); sending 'auto' (local servers ignore the model field)`, "warning");
        }
        return AUTO;
    }

    #headers(accept) {
        return { Accept: accept, ...(this.#apiKey === "" ? {} : { Authorization: `Bearer ${this.#apiKey}` }) };
    }
}

// Throws without the address, which can hold a password or a key.
function baseAddress(text) {
    if (text === "") {
        throw new Error("transport.baseURL (the OpenAI-compatible endpoint, e.g. \"http://127.0.0.1:8080/v1\") is required for protocol \"openai-sse\"");
    }
    // Without its scheme, "127.0.0.1:8080/v1" would be a file beside the page.
    // "//name" and "/\name" are another server, and not a path on this one. The browser drops line ends and tabs inside.
    const url = /^(?:https?:\/\/|\/(?![/\\]))[^\t\r\n]*$/i.test(text) ? resolved(text) : null;
    if (!url || !/^https?:$/.test(url.protocol)) {
        throw new Error("transport.baseURL is not a valid URL; it has to look like http://127.0.0.1:8080/v1");
    }
    if (url.username !== "" || url.password !== "") {
        throw new Error("transport.baseURL has a user name or a password in it, which a browser does not send; use transport.apiKey");
    }
    return url;
}

function resolved(text) {
    try {
        return new URL(text, pageAddress());
    } catch {
        return null;
    }
}

// What follows a "?" stays at the end. Some servers want their version there.
function addressOf(base, path) {
    const url = new URL(base);
    url.pathname = url.pathname.replace(/\/+$/, "") + path;
    url.hash = "";
    return url;
}

registerTransport("openai-sse", (config, logger) => new OpenAIChatTransport(config, logger));
