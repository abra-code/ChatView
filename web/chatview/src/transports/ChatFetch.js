// One request of a transport, whose answer is read as it arrives. In place of ChatHTTPClient.swift and what stands behind it
// in the ChatView package. No DOM.
//
// The next piece of an answer is asked for when the last one has been used, so a server that is faster than the chat waits.
//
// A failure says what a person can do about it, and neither the address nor what was sent. The browser tells a page the same
// for every reason a request fails, so that a page cannot look around in the network of its user. The text names those that
// are possible.

import { pageAddress } from "./PageAddress.js";

const SILENCE_LIMIT = 120_000;
const MAXIMUM_LINE_LENGTH = 16 * 1024 * 1024;

export class ChatFetch {
    #url;
    #scheduler;
    #controller = new AbortController();
    #isSilent = false;
    #body = null;

    constructor(url, scheduler) {
        this.#url = url;
        this.#scheduler = scheduler;
    }

    /** Sends the request, and returns the status of the answer. `options` are the method, headers and body of `fetch`. */
    async send(options) {
        const response = await this.#answer(fetch(this.#url, {
            ...options,
            // The key is all that says who the user is.
            credentials: "omit",
            referrerPolicy: "no-referrer",
            cache: "no-store",
            // The key and the conversation go to the server the host has named and to no other. "error" refuses too, but
            // then a redirect cannot be told from a server that is not there.
            redirect: "manual",
            signal: this.#controller.signal,
        }), () => this.#unreachable());
        this.#body = response.body;
        // A browser hides the status of a redirect, but not of one without a Location, and Node hides none.
        if (response.type === "opaqueredirect" || (response.status >= 300 && response.status < 400)) {
            this.stop(); // nobody reads what came with it, and the connection would stay open
            throw new Error("the server redirects to another address, which is not followed");
        }
        return response.status;
    }

    /** The lines of the answer as they arrive, without the empty ones. */
    async *lines() {
        const splitter = new ChatLineSplitter();
        for await (const piece of this.#pieces()) yield* splitter.add(piece);
        yield* splitter.finish();
    }

    /** The first `limit` bytes of the answer as text, or what has arrived before the end or a failure. */
    async text(limit) {
        const decoder = new TextDecoder();
        let text = "";
        let left = limit;
        try {
            for await (const piece of this.#pieces()) {
                // Of a character that the limit cuts, the decoder keeps the part it has.
                text += decoder.decode(piece.subarray(0, left), { stream: true });
                left -= piece.length;
                if (left <= 0) break;
            }
        } catch {
            // What has arrived is the answer.
        }
        return text;
    }

    /** Ends the request. What waits for it fails. */
    stop() {
        this.#controller.abort();
    }

    async *#pieces() {
        const reader = this.#body?.getReader();
        if (!reader) return;
        try {
            for (;;) {
                const { done, value } = await this.#answer(reader.read(), () => "the connection ended before the answer was complete");
                if (done) return;
                yield value;
            }
        } finally {
            reader.cancel().catch(() => {}); // it has failed already, or has been read to its end
        }
    }

    // What the browser says of a failure is left out: it can hold the address.
    async #answer(promise, reason) {
        this.#scheduler.schedule(this, SILENCE_LIMIT, () => {
            this.#isSilent = true;
            this.stop();
        });
        try {
            return await promise;
        } catch {
            throw new Error(this.#isSilent ? `the server has sent nothing for ${SILENCE_LIMIT / 1000} seconds` : reason());
        } finally {
            this.#scheduler.cancel(this);
        }
    }

    #unreachable() {
        const page = new URL(pageAddress());
        const reasons = ["the server cannot be reached"];
        if (page.origin !== this.#url.origin) {
            reasons.push("it does not allow this page to use it (CORS)", "the content policy of the page does not allow the server (connect-src)");
        }
        if (page.protocol === "https:" && this.#url.protocol === "http:") {
            reasons.push("the browser does not let a page that came over https use a server on http");
        }
        return reasons.join(", or ");
    }
}

/**
 * Cuts pieces of UTF-8 into lines at LF, CR LF or CR, as server-sent events do, and at nothing else. A piece can end inside
 * a line and inside a character. Empty lines are left out, and with them the one between a CR and its LF.
 */
export class ChatLineSplitter {
    #decoder = new TextDecoder();
    #maximumLength;
    #parts = []; // of the line whose end is not there yet
    #length = 0;

    constructor(maximumLength = MAXIMUM_LINE_LENGTH) {
        this.#maximumLength = maximumLength;
    }

    add(piece) {
        return this.#split(this.#decoder.decode(piece, { stream: true }));
    }

    /** The last line, when the text does not end with a line end. */
    finish() {
        return this.#split(`${this.#decoder.decode()}\n`);
    }

    #split(text) {
        const [rest, ...lines] = text.split(/[\r\n]/);
        const whole = [];
        this.#hold(rest);
        for (const line of lines) {
            if (this.#length > 0) whole.push(this.#parts.join(""));
            this.#parts = [];
            this.#length = 0;
            this.#hold(line);
        }
        return whole;
    }

    #hold(text) {
        this.#length += text.length;
        if (this.#length > this.#maximumLength) throw new Error(`the answer has a line longer than ${this.#maximumLength / (1024 * 1024)} MB`);
        if (text !== "") this.#parts.push(text);
    }
}
