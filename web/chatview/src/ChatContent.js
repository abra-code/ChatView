// What a host gives a chat while it runs, kept by name: the ready content source of ChatView.js. ChatChannels.js says what each of
// the five values is. A host that has its own state can give the chat an object with the same `observe` functions instead.

const NAMES = ["config", "content", "append", "lead", "search"];

export class ChatContent {
    #values = new Map();
    #handlers = new Map(NAMES.map((name) => [name, new Set()]));

    /** `values` has the first ones, by name: `new ChatContent({ config: { protocol: "local" } })`. */
    constructor(values = {}) {
        for (const [name, value] of Object.entries(values ?? {})) this.set(name, value);
    }

    /**
     * Gives the chat another value. It hears of each one while it is in the page, and of the last one of each name when it
     * comes into the page. An empty value (undefined, null, "") is no value: a chat that has had the one before keeps it, but an
     * empty `lead` withdraws the items that wait, and an empty text of `search` ends the search (ChatChannels.js).
     */
    set(name, value) {
        const handlers = this.#handlers.get(name);
        if (!handlers) throw new TypeError(`ChatContent has no '${name}'; it has ${NAMES.join(", ")}`);
        this.#values.set(name, value);
        for (const handler of [...handlers]) handler(value);
    }

    get(name) {
        return this.#values.get(name);
    }

    // Each calls `handler` with the value there is now, and with each one that follows, until the function it returns is called.
    observeChatConfig(handler) { return this.#observe("config", handler); }
    observeChatContent(handler) { return this.#observe("content", handler); }
    observeChatAppend(handler) { return this.#observe("append", handler); }
    observeChatLead(handler) { return this.#observe("lead", handler); }
    observeChatSearch(handler) { return this.#observe("search", handler); }

    #observe(name, handler) {
        const handlers = this.#handlers.get(name);
        const own = (value) => handler(value); // the same handler can be given twice
        handlers.add(own);
        handler(this.#values.get(name));
        return () => { handlers.delete(own); };
    }
}
