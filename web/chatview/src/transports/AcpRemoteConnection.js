// One WebSocket to a chatview-acp-bridge, and what goes over it: JSON-RPC 2.0, one message in each text frame. Both ends
// ask and both answer. A port of ACPRemoteConnection.swift of the ChatView package. No DOM.
//
// A connection is used once. When it has closed, everything that waits for an answer fails, and AcpRemoteLink.js makes
// another. Its errors name neither the address nor the token.

import { pageAddress } from "./PageAddress.js";
import { readObject } from "../ChatModel.js";
import { ChatSecrets } from "./ChatSecrets.js";
import { isPrivateAddress } from "./PrivateAddress.js";

const MESSAGE_LIMIT = 16 * 1024 * 1024; // the bridge has the same
const ERROR_LIMIT = 8192;
const CHECK_INTERVAL = 30_000;
const SILENCE_LIMIT = 30_000;
const CLOSED = "The connection to the agent bridge was closed";

/** `code` is absent when the connection failed, and present when the message was refused, by the bridge or here. */
export class AcpRemoteError extends Error {
    constructor(message, code) {
        super(message);
        this.code = code;
    }
}

/**
 * The URL in a setting, which is a ws or wss address, or a path on the server of the page. Throws without naming it. The
 * token lets who has it run programs on the computer of the bridge, so it goes to a public address over wss only.
 */
export function bridgeAddress(text) {
    if (typeof text !== "string" || text.trim() === "") throw new Error("the acp-remote transport requires a 'url' setting");
    // "//name" is another server and no path. The browser drops line ends and tabs inside.
    const url = /^(?:wss?:\/\/|\/(?![/\\]))[^\t\r\n]*$/i.test(text.trim()) ? resolved(text.trim()) : null;
    if (!url) throw new Error("the url of acp-remote is not valid; it has to look like wss://bridge.example/acp");
    if (url.username !== "" || url.password !== "") {
        throw new Error("the url of acp-remote has a user name or a password in it; use the 'token' setting");
    }
    if (url.protocol === "ws:" && !isPrivateAddress(url)) {
        throw new Error("acp-remote does not use ws to a public address, where others on the way could read the token; use wss");
    }
    url.hash = "";
    return url;
}

function resolved(text) {
    try {
        const url = new URL(text, pageAddress());
        if (url.protocol === "http:") url.protocol = "ws:";
        if (url.protocol === "https:") url.protocol = "wss:";
        return /^wss?:$/.test(url.protocol) ? url : null;
    } catch {
        return null;
    }
}

const isOnHTTPS = () => new URL(pageAddress()).protocol === "https:";

/** Whether every browser refuses this address to the page. Some allow ws to the own computer in a page over https. */
export function isRefusedByBrowser(url) {
    return url.protocol === "ws:" && isOnHTTPS() && !/^(?:localhost|127\.[\d.]+|\[::1\])$/.test(url.hostname);
}

export class AcpRemoteConnection {
    #url;
    #secrets;
    #scheduler;
    #logger;
    #onNotification;
    #onRequest;
    #onClose;
    #socket = null;
    #hasOpened = false;
    #isClosed = false;
    #unsent = []; // until the socket is open
    #waiting = new Map(); // by the id of the request: { resolve, reject }
    #lastID = 0;

    /**
     * `onNotification(method, params)`. `onRequest(method, params)` returns the result, or a promise of it, and undefined
     * for a method it does not know. `onClose(error)` comes once, however the connection ends.
     */
    constructor({ url, token, scheduler, logger, onNotification, onRequest, onClose }) {
        this.#url = url;
        this.#secrets = new ChatSecrets(token, url);
        this.#scheduler = scheduler;
        this.#logger = logger;
        this.#onNotification = onNotification;
        this.#onRequest = onRequest;
        this.#onClose = onClose;
    }

    get isClosed() {
        return this.#isClosed;
    }

    open() {
        try {
            this.#socket = new WebSocket(this.#url);
        } catch { // its message has the address
            this.close(new AcpRemoteError(this.#unreachable()));
            return;
        }
        this.#socket.onopen = () => {
            this.#hasOpened = true;
            for (const text of this.#unsent.splice(0)) this.#socket.send(text);
        };
        this.#socket.onmessage = ({ data }) => this.#receive(data);
        this.#socket.onclose = () => this.close(new AcpRemoteError(this.#hasOpened ? CLOSED : this.#unreachable()));
    }

    /** Ends the connection. The first reason counts. */
    close(error = new AcpRemoteError(CLOSED)) {
        if (this.#isClosed) return;
        this.#isClosed = true;
        this.#scheduler.cancel("acp-check");
        this.#scheduler.cancel("acp-silence");
        if (this.#socket) {
            this.#socket.onopen = this.#socket.onmessage = this.#socket.onclose = null;
            this.#socket.close();
        }
        const waiting = [...this.#waiting.values()];
        this.#waiting.clear();
        for (const { reject } of waiting) reject(error);
        this.#onClose(error);
    }

    // MARK: - What goes out

    /** Asks the bridge. Fails with an AcpRemoteError. */
    request(method, params) {
        return new Promise((resolve, reject) => {
            this.#lastID += 1;
            const id = this.#lastID;
            if (this.#isClosed) {
                reject(new AcpRemoteError(CLOSED));
            } else if (this.#send({ id, method, params })) {
                this.#waiting.set(id, { resolve, reject });
            } else {
                reject(new AcpRemoteError("The message is longer than 16 MB, which the agent bridge does not take", "too long"));
            }
        });
    }

    notify(method, params) {
        this.#send({ method, params });
    }

    // False for a message that is too long: the bridge would close the connection.
    #send(message) {
        const text = JSON.stringify({ jsonrpc: "2.0", ...message });
        if (isTooLong(text)) return false;
        if (this.#isClosed) return true;
        if (this.#hasOpened) this.#socket.send(text);
        else this.#unsent.push(text);
        return true;
    }

    // MARK: - What comes in

    #receive(data) {
        this.#scheduler.cancel("acp-silence"); // whatever it is, somebody is there
        if (typeof data !== "string") return; // the bridge sends text only
        if (isTooLong(data)) {
            this.close(new AcpRemoteError("The agent bridge has sent a message longer than 16 MB"));
            return;
        }
        const message = readObject(data);
        if (!message) {
            this.#logger.log("acp-remote: dropping a message that cannot be read", "warning");
        } else if (typeof message.method !== "string") {
            this.#receiveAnswer(message);
        } else if (message.id === undefined) {
            this.#onNotification(message.method, objectOf(message.params));
        } else {
            this.#answer(message);
        }
    }

    #receiveAnswer({ id, error, result }) {
        // Whom the bridge does not let in it tells so without the id of the request, and closes the connection.
        if (id === null && error?.code === -32000) {
            this.close(this.#errorOf(error));
            return;
        }
        const waiting = this.#waiting.get(id);
        this.#waiting.delete(id);
        if (!waiting) this.#logger.log("acp-remote: an answer to no request of this connection", "warning");
        else if (error) waiting.reject(this.#errorOf(error));
        else waiting.resolve(objectOf(result));
    }

    #errorOf({ code, message }) {
        const text = typeof message === "string" && message !== "" ? message : "The agent bridge reports an error";
        // The bridge does not repeat the token. A server in between might.
        return new AcpRemoteError(this.#secrets.removedFrom(text.slice(0, ERROR_LIMIT), text.length > ERROR_LIMIT), code ?? 0);
    }

    async #answer({ id, method, params }) {
        let result;
        try {
            result = await this.#onRequest(method, objectOf(params));
        } catch (error) { // without an answer the bridge would wait
            this.#logger.log(`acp-remote: a request of the bridge failed here (${error?.name})`, "error");
            this.#send({ id, error: { code: -32603, message: "internal error" } });
            return;
        }
        this.#send(result === undefined ? { id, error: { code: -32601, message: "method not found" } } : { id, result });
    }

    // MARK: - Whether somebody is still there

    /** From now on, looks every 30 seconds. A connection can end without a word, as when a phone changes its network. */
    keepChecking() {
        this.#scheduler.schedule("acp-check", CHECK_INTERVAL, () => {
            this.check();
            this.keepChecking();
        });
    }

    /**
     * Closes the connection unless something comes within 30 seconds. A page cannot send the pings of WebSocket. This
     * request is one the bridge does not know: it says so at once, without a line in its log and without the agent.
     */
    check() {
        if (this.#isClosed) return;
        this.#scheduler.schedule("acp-silence", SILENCE_LIMIT, () => this.close(new AcpRemoteError("The agent bridge does not answer any more")));
        this.request("bridge/ping", {}).catch(() => {});
    }

    // The browser tells a page nothing about the reason, so that it cannot look around in the network of its user.
    #unreachable() {
        const reasons = ["The agent bridge cannot be reached"];
        if (new URL(pageAddress()).host !== this.#url.host) reasons.push("the content policy of the page does not allow it (connect-src)");
        if (this.#url.protocol === "ws:" && isOnHTTPS()) reasons.push("the browser does not let a page that came over https use ws");
        return reasons.join(", or ");
    }
}

const objectOf = (value) => readObject(value) ?? {};

// A character has at most three bytes for each of its units.
const isTooLong = (text) => text.length > MESSAGE_LIMIT || (text.length * 3 > MESSAGE_LIMIT && new TextEncoder().encode(text).length > MESSAGE_LIMIT);
