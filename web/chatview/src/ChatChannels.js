// What the host gives a chat at run time, each by its channel: a transport, a transcript, single items. A part of
// the store (ChatStore.js), which the view calls as `store.channels`. A port of the channel half of ChatStore.swift.
//
//   config    { protocol?, transport? }: the transport to use, by its registered name ("local" when absent), and its
//             settings. Another one while the chat runs is a switch, and the conversation goes on. Data only, since it is
//             compared and copied as JSON
//   content   a transcript, which takes the place of the one on screen. Two keys beside those of a transcript say what
//             the agent is told of it (AgentContext.js):
//               prime     true or absent: all of it, now. false: nothing, it begins anew. "defer": all of it, with the
//                         next message, so that looking through old conversations costs nothing
//               condense  true or { keepRecentTurns?, maxDigestTokens?, backend? }: a summary of the older part
//   append    one item, added at the end
//   lead      items that wait for the user's next message and are placed in front of it: the whole list each time. An
//             empty value withdraws them
//   search    a text to look for (ChatFind.js), as from the host's own search field: its hits are marked, and the find bar
//             shows it unless `showFindBar` is false. An empty one ends it. The reader can close the bar: the same text again
//             does not open it, before there was another
//
// Each value is an object, its JSON text, or the bytes of that; `lead` is an array, or text with one item on each line. A
// value that is already applied changes nothing, so the host can give all of them again at any time. One that cannot be
// read is ignored with a warning, which comes once for as long as the value stays.
//
// The host is not sent an entry for what it gave. An item placed by `lead` is the exception: it is in the entry of its
// message, since only the chat knows when it was placed.

import {
    decodeItem, decodeTranscript, encodeItem, encodeTranscript, isBytes, isObject, itemID, ownValue, readObject, readText, sortedJSON, stamped,
} from "./ChatModel.js";
import { transportRegistry } from "./ChatTransportRegistry.js";

// In this order at the start: a transport that comes after the transcript is given it once.
const CHANNELS = ["content", "append", "lead", "config"];

export class ChatChannels {
    #store;
    #isActive = false;
    #hasStarted = false;
    #refused = new Map();     // the last value of each channel that could not be read, as text
    #config;                  // the one in use
    #loaded;                  // the last transcript, with its directive
    #appended = new Set();    // ids given by `append` since then
    #waiting = [];            // the items of `lead`
    #sought;                  // the last value of `search`
    #placed = new Set();      // the ids that were among them when a message was sent: the channel still holds these

    constructor(store) {
        this.#store = store;
    }

    /** The chat appears, for the first time or again. `values` has what each channel holds now, by its name. */
    start(values = {}) {
        this.#isActive = true;
        this.#store.find.resume();
        if (!this.#hasStarted) {
            this.#hasStarted = true;
            this.#loadInitialContent();
        }
        for (const name of [...CHANNELS, "search"]) this.receive(name, ownValue(values, name));
        // Again after `stop`: with the transport it had, when the host has given no other.
        if (this.#isActive && this.#config && !this.#store.hasSession) this.#connect(this.#config);
    }

    /** The chat goes away: ends the session, and ignores what the host gives until `start`. The transcript stays. */
    stop() {
        this.#isActive = false; // first: closing tells the host of what was open, and it may answer with a configuration
        this.#store.find.pause(); // no timer stays
        this.#store.close();
    }

    /** The host has given a channel this value. */
    receive(name, value) {
        if (this.#isActive && name === "search") this.#search(value);
        if (!this.#isActive || !CHANNELS.includes(name)) return;
        if (isEmpty(value)) {
            this.#refused.delete(name);
            if (name === "lead") this.#waiting = [];
            return;
        }
        const read = orNull(() => READERS[name](value));
        const unreadableCount = read ? read.unreadableCount ?? 0 : 1;
        if (unreadableCount === 0) {
            this.#refused.delete(name);
        } else {
            this.#warnOnce(name, value, unreadableCount);
        }
        if (read) this.#apply[name](read);
    }

    /** The items that wait for the next message. */
    get waitingItems() {
        return this.#waiting;
    }

    /**
     * Adds the waiting items to the transcript, for the message that comes next, and returns them as they are there.
     * `moment` is the timestamp of that message. The host gave them when it learned of them, but they belong to this moment.
     */
    placeLead(moment) {
        const waiting = this.#waiting;
        this.#waiting = [];
        const placed = [];
        for (const item of waiting) {
            const id = itemID(item);
            this.#placed.add(id);
            if (this.#hasItem(id)) continue;
            const dated = stamped(item, moment);
            this.#store.addFromHost(dated);
            placed.push(dated);
        }
        return placed;
    }

    #apply = {
        config: (config) => {
            // A viewer of saved conversations has no transport.
            if (this.#store.configuration.readOnly) return;
            if (config.key !== this.#config?.key || !this.#store.hasSession) this.#connect(config);
        },
        content: (content) => {
            if (this.#loaded && isSameContent(content, this.#loaded)) return;
            this.#load(content);
        },
        append: (item) => {
            const id = itemID(item);
            // By id, so that a corrected version of a line is no second line.
            if (this.#appended.has(id) || this.#hasItem(id)) return;
            this.#appended.add(id);
            this.#store.addFromHost(item);
            this.#store.people.itemArrived();
        },
        lead: ({ items, unreadableCount }) => {
            // Nothing readable is no list, so it does not withdraw the one that waits.
            if (items.length === 0 && unreadableCount > 0) return;
            this.#waiting = items.filter((item) => !this.#placed.has(itemID(item)) && !this.#hasItem(itemID(item)));
        },
    };

    #search(value) {
        if (value === undefined || value === null || value === this.#sought) return;
        if (typeof value !== "string") {
            this.#warnOnce("search", value, 1);
            return;
        }
        this.#refused.delete("search");
        this.#sought = value;
        const { find, configuration } = this.#store;
        if (value.trim() === "") {
            find.dismiss();
            return;
        }
        find.query = value;
        if (configuration.showFindBar) find.present(false); // the keyboard stays in the field of the host
    }

    // Its own copy of the settings: neither the host nor the transport can change what the next one is compared with.
    #connect(config) {
        const { protocol, transport: settings } = JSON.parse(config.key);
        const transport = transportRegistry.make(protocol, settings, this.#store.logger);
        if (!transport) return; // not complete yet: what there is stays, and the chat waits for another
        // Before the switch, which tells the host of what it interrupts. The host may give the same configuration again
        // from inside that, which is then no other, or a new one, which is then the last.
        this.#config = config;
        this.#store.attach(transport);
    }

    #load(content) {
        this.#loaded = content;
        this.#appended.clear(); // of the conversation that goes. What waits, and what was placed, is the host's: it stays
        const { transcript, prime, condense } = content;
        const { unreadableItemCount, unreadableFields } = transcript;
        if (unreadableItemCount > 0) {
            this.#warn(`restored a transcript with ${unreadableItemCount} unreadable item(s); each is shown in place as an error row`);
        }
        if (unreadableFields.length > 0) {
            this.#warn(`restored a transcript without its ${unreadableFields.join(", ")}, which could not be read`);
        }
        this.#store.restore(transcript, { prime, condense });
    }

    // The transcript in the document itself, for previews and tests.
    #loadInitialContent() {
        const { initialContent } = this.#store.configuration;
        if (initialContent === undefined) return;
        const read = orNull(() => READERS.content(initialContent));
        if (read) {
            this.#load({ transcript: read.transcript, prime: "resume" });
        } else {
            this.#warn("properties.content is not a decodable transcript; ignoring");
        }
    }

    #hasItem(id) {
        return this.#store.items.some((item) => itemID(item) === id);
    }

    #warnOnce(name, value, count) {
        const text = describe(value);
        if (this.#refused.get(name) === text) return;
        this.#refused.set(name, text);
        this.#warn(`${name} channel: ${count} value(s) that are not ${EXPECTED[name]}; ignored`);
    }

    #warn(text) {
        this.#store.logger.log(`Chat ${text}`, "warning");
    }
}

const EXPECTED = {
    config: "a configuration", content: "a decodable transcript", append: "a decodable item", lead: "decodable items", search: "a text",
};

// MARK: - Reading what the host gives: each returns null for a value that cannot be read

const READERS = {
    config(value) {
        const given = readObject(value);
        if (!given) return null;
        const { protocol = "local", transport = {} } = { protocol: ownValue(given, "protocol"), transport: ownValue(given, "transport") };
        // Not `local` for a mistake: its made-up replies would look like those of an agent.
        if (typeof protocol !== "string" || !isObject(transport)) return null;
        return { key: sortedJSON({ protocol, transport: copyData(transport) }) };
    },
    content(value) {
        const given = readObject(value);
        const transcript = given && decodeTranscript(given);
        if (!transcript) return null;
        const prime = PRIME.get(ownValue(given, "prime")) ?? "resume";
        return { transcript, prime, condense: readCondense(ownValue(given, "condense")) };
    },
    append: decodeItem,
    lead(value) {
        const given = isBytes(value) ? readText(value) : value;
        // At "\n" alone: JSON text may have the other separators in a string as they are.
        const all = typeof given === "string" ? given.split("\n") : [given].flat();
        const parts = all.filter((part) => typeof part !== "string" || part.trim() !== "");
        const items = parts.map(decodeItem).filter(Boolean);
        return { items, unreadableCount: parts.length - items.length };
    },
};

const PRIME = new Map([[true, "resume"], [false, "fresh"], ["defer", "deferred"]]);

// A copy of what JSON can hold; throws for anything else, as a Map, a Date or a function would be lost or changed without
// a word. Each value is read once, so what is checked is what is copied, also when an object answers differently each time.
function copyData(value) {
    if (value === null || value === undefined || typeof value === "string" || typeof value === "boolean") return value;
    if (Number.isFinite(value)) return value;
    if (Array.isArray(value)) return Array.from(value, copyData);
    if (!isPlainObject(value)) throw new TypeError("not data");
    return Object.fromEntries(Object.entries(value).map(([key, part]) => [key, copyData(part)]));
}

// Every window has an Object of its own, so a plain object is one whose prototype has none.
function isPlainObject(value) {
    if (typeof value !== "object") return false;
    const prototype = Object.getPrototypeOf(value);
    return prototype === null || Object.getPrototypeOf(prototype) === null;
}

// Present is enough: an empty object asks for a summary too, and leaves the rest to the agent.
function readCondense(value) {
    if (value === true) return {};
    if (!isObject(value)) return undefined;
    const condense = {};
    for (const name of ["keepRecentTurns", "maxDigestTokens"]) {
        const number = ownValue(value, name);
        if (Number.isFinite(number)) condense[name] = Math.trunc(number);
    }
    // An empty one is a choice that was not made yet, not a summarizer without a name.
    const backend = ownValue(value, "backend");
    if (typeof backend === "string" && backend.trim() !== "") condense.backend = backend.trim();
    return condense;
}

const isSameContent = (a, b) => a.prime === b.prime && JSON.stringify(a.condense) === JSON.stringify(b.condense)
    && JSON.stringify(encodeTranscript(a.transcript)) === JSON.stringify(encodeTranscript(b.transcript));

// Not to be read either: a revoked Proxy throws even for `instanceof`.
function isEmpty(value) {
    if (typeof value === "string") return value.trim() === "";
    return value === undefined || value === null || orNull(() => isBytes(value) && value.byteLength === 0) === true;
}

// A host's object can throw when it is read, or refuse to be written as JSON.
function orNull(read) {
    try {
        return read();
    } catch {
        return null;
    }
}

/** The value as text, to tell whether another one is the same. */
function describe(value) {
    if (typeof value === "string") return value;
    // Each byte has a character of its own in this encoding.
    const text = orNull(() => (isBytes(value) ? new TextDecoder("windows-1252").decode(value) : JSON.stringify(value) ?? String(value)));
    return text ?? "a value that cannot be written";
}
