// The way to a chatview-acp-bridge that lasts longer than one connection: it connects, shows the token, has the session
// taken up, and does so again when the connection is lost. A port of the connecting half of ACPRemoteTransport.swift of the
// ChatView package.
//
// WHEN IT TRIES AGAIN: after half a second, then after twice as long each time, up to 30 seconds, and each time a little
// more or less, so that many pages do not come back at one moment. Only while the page is shown or a turn runs: a page in
// the background needs no connection for a conversation that rests. When the page is shown again, it tries at once.
//
// It gives up when trying again cannot help: the token is refused, the session is not there, or the browser does not let
// this page use the address.

import { AcpRemoteConnection, AcpRemoteError, isRefusedByBrowser } from "./AcpRemoteConnection.js";

const FIRST_WAIT = 500;
const LONGEST_WAIT = 30_000;
const STEADY_AFTER = 30_000; // a connection that lost its bridge earlier than this counts as another failed try
const TOKEN_REFUSED = -32000;
const HOPELESS = [TOKEN_REFUSED, -32001, -32002]; // the latter two: no such session, and one that has ended

/** Whether the page is shown, and when it is shown again. */
export class PageVisibility {
    get isShown() {
        return globalThis.document?.visibilityState !== "hidden";
    }

    /** Calls `action` each time the page is shown again, until the returned function is called. */
    onShown(action) {
        const page = globalThis.document;
        const listener = () => { if (this.isShown) action(); };
        page?.addEventListener("visibilitychange", listener);
        return () => page?.removeEventListener("visibilitychange", listener);
    }
}

export class AcpRemoteLink {
    #options;
    #connection = null; // the one in use
    #attempt = null; // the one that is being made: { connection, end }
    #retries = 0;
    #connectedAt = null; // for the first time not yet
    #hasFailed = false; // since it was last connected
    #isOver = false; // stopped or given up
    #stopWatching = () => {};

    /**
     * `options`: `url` (a URL), `token`, `handshakeTimeout` (milliseconds, 0 for none), `scheduler`, `logger`, `page`
     * (a PageVisibility), and what the owner does:
     *
     *   establish(connection, handshake)  takes up the session; may return a promise, and fails by throwing
     *   onNotification, onRequest         as for AcpRemoteConnection
     *   isTurnRunning()                   whether the agent is at work, as far as is known
     *   onState(state)                    "connecting", "connected", "reconnecting" or "offline"
     *   onError(message, recoverable)     for people
     *   onLost()                          the connection in use has gone. Comes before the state
     */
    constructor(options) {
        this.#options = options;
    }

    start() {
        const { url, page, onState } = this.#options;
        if (isRefusedByBrowser(url)) {
            this.#giveUp("A page that came over https can use the agent bridge over wss only");
            return undefined;
        }
        this.#stopWatching = page.onShown(() => this.#pageIsShown());
        onState("connecting");
        return this.#connect();
    }

    stop() {
        this.#end();
        this.#connection?.close();
        this.#attempt?.connection.close();
        this.#connection = null;
    }

    /** Resolves when no connection is being made: at once, or when the one under way is ready or has failed. */
    async whenDecided() {
        await this.#attempt?.end;
    }

    // MARK: - Connecting

    #connect() {
        const { url, token, scheduler, logger, onNotification, onRequest } = this.#options;
        const connection = new AcpRemoteConnection({
            url, token, scheduler, logger, onNotification, onRequest,
            onClose: (error) => { if (this.#connection === connection) this.#isLost(error); },
        });
        const end = this.#shakeHands(connection).then(() => this.#isReady(connection), (error) => this.#failed(connection, error));
        this.#attempt = { connection, end };
        return end;
    }

    async #shakeHands(connection) {
        const { token, handshakeTimeout, scheduler, establish } = this.#options;
        if (handshakeTimeout > 0) {
            scheduler.schedule("acp-handshake", handshakeTimeout, () => connection.close(
                new AcpRemoteError(`The agent bridge did not respond within ${handshakeTimeout / 1000} seconds`)));
        }
        connection.open();
        let handshake;
        try {
            const clientInfo = { name: "ChatView", title: "ChatView", version: "0.3.0" };
            handshake = await connection.request("initialize", { protocolVersion: 1, bridgeToken: token, clientInfo });
        } catch (error) {
            // Later the same code can come from the agent, when nobody has signed in to it.
            throw error.code === TOKEN_REFUSED ? new AcpRemoteError("The agent bridge has refused the token", TOKEN_REFUSED) : error;
        }
        await establish(connection, handshake);
    }

    #isReady(connection) {
        const { scheduler, onState } = this.#options;
        if (connection.isClosed) { // just now
            this.#failed(connection, new AcpRemoteError("The connection to the agent bridge was closed"));
            return;
        }
        scheduler.cancel("acp-handshake");
        this.#attempt = null;
        this.#connection = connection;
        this.#connectedAt = scheduler.elapsed();
        this.#hasFailed = false;
        connection.keepChecking();
        onState("connected");
    }

    #failed(connection, error) {
        const { scheduler, logger, onState, onError } = this.#options;
        scheduler.cancel("acp-handshake");
        this.#attempt = null;
        connection.close();
        if (this.#isOver) return;
        if (HOPELESS.includes(error.code)) {
            this.#giveUp(error.message);
            return;
        }
        // Said once. After a lost connection the chat shows already that there is none.
        const isFirst = !this.#hasFailed;
        this.#hasFailed = true;
        if (isFirst && this.#connectedAt === null) {
            onError(error.message, true);
            onState("reconnecting");
        }
        logger.log(`acp-remote: could not connect: ${error.message}`, isFirst ? "warning" : "verbose");
        this.#tryLater();
    }

    #isLost(error) {
        const { scheduler, logger, onLost, onState } = this.#options;
        this.#connection = null;
        if (this.#isOver) return;
        if (scheduler.elapsed() - this.#connectedAt >= STEADY_AFTER) this.#retries = 0;
        logger.log(`acp-remote: ${error.message}`, "info");
        onLost();
        onState("reconnecting");
        this.#tryLater();
    }

    #giveUp(message) {
        this.#end();
        this.#options.onError(message, false);
        this.#options.onState("offline");
    }

    #end() {
        this.#isOver = true;
        this.#stopWatching();
        this.#options.scheduler.cancel("acp-reconnect");
        this.#options.scheduler.cancel("acp-handshake");
    }

    // MARK: - Trying again

    #tryLater() {
        const wait = Math.min(FIRST_WAIT * 2 ** this.#retries, LONGEST_WAIT) * (0.8 + 0.4 * Math.random());
        this.#retries += 1;
        this.#options.scheduler.schedule("acp-reconnect", wait, () => {
            // Otherwise #pageIsShown goes on.
            if (this.#options.page.isShown || this.#options.isTurnRunning()) this.#connect();
        });
    }

    #pageIsShown() {
        if (this.#connection) {
            this.#connection.check(); // the computer may have slept
        } else if (!this.#attempt) {
            this.#options.scheduler.cancel("acp-reconnect");
            this.#retries = 0;
            this.#connect();
        }
    }
}
