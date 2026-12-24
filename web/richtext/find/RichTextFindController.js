// The state behind a find bar over one document. Port of android/richtext/.../find/RichTextFindController.kt (itself
// from Sources/RichText/Find/RichTextFindController.swift). It owns the query and the options, runs the search engine
// over the text it is bound to, and tracks which match the reader is on. It knows nothing about the page:
// RichTextFindHighlighter.js binds it to a rendered document and paints its ranges, the find bar edits it, and a host
// with its own search field can set the query and never show the bar.
//
// It keeps ranges, not matches: a bar shows "3 of 12" and paints, and never shows a snippet. Listeners added with
// subscribe() are called after every change.

import { ranges as searchRanges, isValidQuery, defaultSearchOptions } from "../search/RichTextSearch.js";

const BLANK = /^\s*$/;

function sameOptions(a, b) {
    for (const key of Object.keys(defaultSearchOptions)) {
        if (a[key] !== b[key]) return false;
    }
    return true;
}

export class RichTextFindController {
    #query = "";
    #options = { ...defaultSearchOptions };
    #text = "";
    #ranges = [];
    #currentIndex = null;
    #isPresented = false;
    #focusRequests = 0;
    #focusHonored = 0;
    #steps = 0;
    #listeners = new Set();

    /** The text to find. Setting it searches again; "" clears (the engine matches nothing for it). */
    get query() {
        return this.#query;
    }

    set query(value) {
        const query = String(value ?? "");
        if (query === this.#query) return;
        this.#query = query;
        this.#recompute();
    }

    /** The search options (see defaultSearchOptions in RichTextSearch.js), always complete. */
    get options() {
        return { ...this.#options };
    }

    set options(value) {
        const options = { ...defaultSearchOptions, ...(value ?? {}) };
        if (sameOptions(options, this.#options)) return;
        this.#options = options;
        this.#recompute();
    }

    /** Whether the bar is shown. The controller only stores this; the bar reads it. */
    get isPresented() {
        return this.#isPresented;
    }

    /**
     * Bumped by every present(true), so a repeat request while the bar is open still puts the focus back in the
     * field. The bar records the request it honored (markFocusHonored), so a bar made later does not honor it twice.
     */
    get focusRequests() {
        return this.#focusRequests;
    }

    get focusHonored() {
        return this.#focusHonored;
    }

    /** The matches, as { start, end } in the bound text, in order. */
    get ranges() {
        return this.#ranges;
    }

    /** The index in ranges of the match the reader is on, or null when there is none. */
    get currentIndex() {
        return this.#currentIndex;
    }

    /**
     * Counts next, previous and select, so a painter can tell a step from other changes: a step onto the same match
     * (the only one) still brings it back into view.
     */
    get steps() {
        return this.#steps;
    }

    /** The text being searched. */
    get text() {
        return this.#text;
    }

    /** Searches this text from now on. The current match is kept when its range survives, else it is the first. */
    bind(text) {
        const bound = String(text ?? "");
        if (bound === this.#text) return;
        this.#text = bound;
        this.#recompute();
    }

    next() {
        this.#step(1);
    }

    previous() {
        this.#step(-1);
    }

    /** Makes the match at this index current (a click in a result list). */
    select(index) {
        if (Number.isInteger(index) && index >= 0 && index < this.#ranges.length) {
            this.#currentIndex = index;
            this.#steps += 1;
            this.#notify();
        }
    }

    /** Hides the bar and clears the query, so nothing stays painted. */
    dismiss() {
        const changed = this.#isPresented || this.#query !== "";
        this.#isPresented = false;
        this.#query = "";
        this.#ranges = [];
        this.#currentIndex = null;
        if (changed) this.#notify();
    }

    /**
     * Shows the bar. With focus (the gesture of the reader) its field takes the focus, again if the bar is open
     * already; without it (a host setting the query from its own search field) the focus stays where it is.
     */
    present(focus = true) {
        this.#isPresented = true;
        if (focus) this.#focusRequests += 1;
        this.#notify();
    }

    /** The bar took the focus that focusRequests asked for. */
    markFocusHonored() {
        this.#focusHonored = this.#focusRequests;
    }

    /**
     * "3 of 12", "No matches", or "" for an empty query; "3 of 500+" when the limit of the options was reached.
     * "Invalid expression" for a regular expression that does not compile, which is not the same as the document
     * lacking it.
     */
    get summary() {
        if (BLANK.test(this.#query)) return "";
        if (!isValidQuery(this.#query, this.#options)) return "Invalid expression";
        if (this.#currentIndex === null || this.#ranges.length === 0) return "No matches";
        const limit = this.#options.limit;
        const capped = limit !== null && limit !== undefined && this.#ranges.length >= limit;
        return `${this.#currentIndex + 1} of ${this.#ranges.length}${capped ? "+" : ""}`;
    }

    /** Calls listener() after each change; returns a function that removes it. */
    subscribe(listener) {
        this.#listeners.add(listener);
        return () => this.#listeners.delete(listener);
    }

    #step(delta) {
        const count = this.#ranges.length;
        if (count === 0) return;
        const base = this.#currentIndex ?? (delta > 0 ? -1 : 0);
        this.#currentIndex = (((base + delta) % count) + count) % count;
        this.#steps += 1;
        this.#notify();
    }

    #recompute() {
        const previous = this.#currentIndex === null ? null : this.#ranges[this.#currentIndex];
        this.#ranges = searchRanges(this.#text, this.#query, this.#options);
        const kept = previous ? this.#ranges.findIndex((r) => r.start === previous.start && r.end === previous.end) : -1;
        this.#currentIndex = this.#ranges.length === 0 ? null : kept >= 0 ? kept : 0;
        this.#notify();
    }

    #notify() {
        for (const listener of [...this.#listeners]) listener(this);
    }
}
