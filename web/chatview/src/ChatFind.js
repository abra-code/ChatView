// The find of a chat: what is looked for, the hits in the transcript, and which of them the reader is on. A part of the
// store (ChatStore.js), which the view calls as `store.find`. A port of the find half of ChatStore.swift. No DOM.
//
// It has the names of RichTextFindController.js, so that a bar for one can work with the other. That one looks through one
// document. This one walks through many, and gives each row the ranges in its texts.
//
// The hits follow the transcript. A message that is still arriving has none, so a word that streams in costs no search.
//
// A regular expression can take minutes for a single text, and nothing can interrupt it. So one is searched for only when
// the reader presses Return, not for each letter or each message that comes, and only for a second at a time. The next
// Return goes on with what has not been searched, and steps on.

import { isValidQuery, defaultSearchOptions } from "./ChatRichText.js";
import { itemID } from "./ChatModel.js";
import { defaultSearchScope, rangesInFields, renderedText, searchableFields } from "./ChatSearch.js";
import { ASKED_TEXT_LIMIT } from "./ChatText.js";

const TYPING = "find.query";
const TYPING_PAUSE = 150; // long enough to pass over the letters inside a word
const EXPRESSION_TIME = 1_000; // after which no further item is searched for a regular expression

const NONE = Object.freeze([]);

const isBlank = (text) => text.trim() === "";
const isSame = (a, b, names) => names.every((name) => a[name] === b[name]);
const isSameRange = (a, b) => a.start === b.start && a.end === b.end;
const isSameHit = (a, b) => a.itemID === b.itemID && a.field === b.field && isSameRange(a.range, b.range);
const isSameList = (a, b) => a.length === b.length && a.every((value, index) => value === b[index]);
const isSameText = (a, b) => a.length === b.length && a.every(({ field, text }, index) => field === b[index].field && text === b[index].text);

export class ChatFind {
    #state;
    #scheduler;
    #query = "";
    #options = { ...defaultSearchOptions };
    #scope = { ...defaultSearchScope };
    #hits = [];
    #currentIndex = null;
    #isPresented = false;
    #focusRequests = 0;
    #focusHonored = 0;
    #moves = 0;
    #isWaiting = false; // something else is looked for, and the search waits for a pause, or for Return
    #isWhole = true;    // no item is left that has not been searched
    #found = new Map();    // by the id of the item: { item, isAsked, fields, hits }, without hits when it has not been searched
    #rendered = new Map(); // the texts of Markdown bodies, by the id of the item: { markdown, isToolCall, text }
    #isDrawn = () => true;
    #listeners = new Set();

    constructor(state, scheduler) {
        this.#state = state;
        this.#scheduler = scheduler;
        state.subscribe((change) => this.#follow(change));
    }

    get query() {
        return this.#query;
    }

    /** Set by the bar with each letter, or by the host: the search waits for a pause, or for Return (`settle`). */
    set query(query) {
        if (query === this.#query) return;
        this.#query = query;
        if (this.#options.regularExpression) {
            this.#awaitReturn();
            return;
        }
        this.#isWaiting = true;
        this.#scheduler.schedule(TYPING, TYPING_PAUSE, () => this.settle());
        this.#notify();
    }

    /** Runs a search that waits, now. Returns whether there was one. */
    settle() {
        if (!this.#isWaiting) return false;
        this.#searchAnew();
        return true;
    }

    /** The chat goes away: a search that waits for a pause goes on waiting, without a timer, until `resume`. */
    pause() {
        this.#scheduler.cancel(TYPING);
    }

    resume() {
        if (this.#isWaiting && !this.#options.regularExpression) this.#scheduler.schedule(TYPING, TYPING_PAUSE, () => this.settle());
    }

    /** Leaves out what a view does not draw, as nobody can be brought there: `isDrawn(item, field)`. */
    limitTo(isDrawn) {
        this.#isDrawn = isDrawn;
    }

    get options() {
        return { ...this.#options };
    }

    set options(given) {
        const options = { ...defaultSearchOptions, ...given };
        if (isSame(options, this.#options, Object.keys(defaultSearchOptions))) return;
        this.#options = options;
        this.#searchOrAwait();
    }

    /** `{ messages, thoughts, toolCalls }` of ChatSearch.js. */
    get scope() {
        return { ...this.#scope };
    }

    set scope(given) {
        const scope = { ...defaultSearchScope, ...given };
        if (isSame(scope, this.#scope, Object.keys(defaultSearchScope))) return;
        this.#scope = scope;
        this.#searchOrAwait();
    }

    /** The hits of ChatSearch.js without their snippets, in the order of the transcript. */
    get hits() {
        return this.#hits;
    }

    /** For a bar, which asks only how many there are. */
    get ranges() {
        return this.#hits;
    }

    get currentIndex() {
        return this.#currentIndex;
    }

    get current() {
        return this.#currentIndex === null ? undefined : this.#hits[this.#currentIndex];
    }

    /**
     * Another number each time the reader is to be brought to the current hit: after a search, a step, also one onto the
     * only hit, and for another conversation. Not when a hit comes or goes with a message.
     */
    get moves() {
        return this.#moves;
    }

    /** The hits in one item. The same list as long as they are the same ones. `current` is one of them, or in another item. */
    hitsIn(id) {
        return this.#found.get(id)?.hits ?? NONE;
    }

    /**
     * "3 of 12", "No matches", "Invalid expression", or "" when nothing is looked for or the search has not run yet. For a
     * regular expression also "Press Return", and "3 of 12 so far" when some items have not been searched.
     */
    get summary() {
        if (isBlank(this.#query)) return "";
        // To compile an expression does not run it, so this is said at once.
        if (!isValidQuery(this.#query, this.#options)) return "Invalid expression";
        if (this.#isWaiting) return this.#options.regularExpression ? "Press Return" : "";
        const place = this.#currentIndex === null ? "No matches" : `${this.#currentIndex + 1} of ${this.#hits.length}`;
        return this.#isWhole ? place : `${place} so far`;
    }

    /** Whether `next` and `previous` have something to search still: for a regular expression, which does not run by itself. */
    get canSearchOn() {
        const isLeft = this.#isWaiting ? this.#options.regularExpression : !this.#isWhole;
        return isLeft && !isBlank(this.#query) && isValidQuery(this.#query, this.#options);
    }

    next() {
        this.#step(1);
    }

    previous() {
        this.#step(-1);
    }

    // MARK: - The bar

    /** Whether the bar is shown. A host can have hits marked without it. */
    get isPresented() {
        return this.#isPresented;
    }

    /** Shows the bar. With `focus` its field takes the keyboard, also when it is shown already. */
    present(focus = true) {
        this.#isPresented = true;
        if (focus) this.#focusRequests += 1;
        this.#notify();
    }

    /** Counted, so that a bar that is made later does not take the keyboard for an old request. */
    get focusRequests() {
        return this.#focusRequests;
    }

    get focusHonored() {
        return this.#focusHonored;
    }

    markFocusHonored() {
        this.#focusHonored = this.#focusRequests;
    }

    /** Hides the bar, and nothing stays marked. */
    dismiss() {
        if (!this.#isPresented && this.#query === "") return;
        this.#isPresented = false;
        this.#query = "";
        this.#searchAnew();
    }

    /** Calls `listener()` after each change. Returns a function that ends it. */
    subscribe(listener) {
        this.#listeners.add(listener);
        return () => this.#listeners.delete(listener);
    }

    #notify() {
        for (const listener of [...this.#listeners]) listener(this);
    }

    // MARK: - The hits

    #step(by) {
        // Return just after a letter: the reader has not seen a hit yet, and gets the first.
        if (this.settle()) return;
        const hadHit = this.#currentIndex !== null;
        if (!this.#isWhole) this.#searchItems(true);
        if (this.#hits.length > 0) {
            if (hadHit) this.#currentIndex = (this.#currentIndex + by + this.#hits.length) % this.#hits.length;
            this.#moves += 1;
        }
        this.#notify();
    }

    #searchOrAwait() {
        if (this.#options.regularExpression) this.#awaitReturn();
        else this.#searchAnew();
    }

    // The old hits go at once: the wait can be long, and they are those of another search.
    #awaitReturn() {
        this.#scheduler.cancel(TYPING);
        this.#isWaiting = true;
        this.#found.clear();
        this.#setHits([]);
        this.#notify();
    }

    #searchAnew() {
        this.#isWaiting = false;
        this.#scheduler.cancel(TYPING);
        this.#found.clear();
        this.#moves += 1;
        this.#searchItems(true);
        this.#notify();
    }

    /**
     * Only the items whose text is another one since the last search. Without `isAskedFor`, as when a message has come,
     * none for a regular expression. Returns whether anything is another now.
     */
    #searchItems(isAskedFor) {
        const { regularExpression } = this.#options;
        const [before, wasWhole, begin] = [this.#found, this.#isWhole, this.#scheduler.elapsed()];
        let canSearch = isAskedFor || !regularExpression;
        this.#found = new Map();
        this.#isWhole = true;
        const hits = [];
        if (!isBlank(this.#query)) {
            for (const item of this.#state.items) {
                const id = itemID(item);
                const known = before.get(id);
                const found = this.#searchItem(id, item, known, canSearch);
                this.#found.set(id, found);
                if (!found.hits) this.#isWhole = false;
                for (const hit of found.hits ?? NONE) hits.push(hit);
                // Looked at after an item, so that each Return gets further, also when one item takes longer.
                if (regularExpression && found !== known && this.#scheduler.elapsed() - begin >= EXPRESSION_TIME) canSearch = false;
            }
            for (const id of this.#rendered.keys()) if (!this.#found.has(id)) this.#rendered.delete(id); // of an item that is gone
        }
        if (this.#isWhole === wasWhole && isSameList(hits, this.#hits)) return false;
        this.#setHits(hits);
        return true;
    }

    #searchItem(id, item, known, canSearch) {
        const isAsked = this.#state.wasAsked(id);
        // An item is never changed in place, so the same one has the same texts.
        const isKnown = known?.item === item && known.isAsked === isAsked;
        if (isKnown && known.hits) return known;
        const fields = isKnown ? known.fields : this.#fieldsOf(item);
        let hits = known && isSameText(known.fields, fields) ? known.hits : undefined;
        if (fields.length === 0) hits = NONE;
        if (!hits && canSearch) {
            hits = rangesInFields(id, fields, this.#query, this.#options, (text, isToolCall) => this.#render(id, text, isToolCall));
        }
        return { item, isAsked, fields, hits };
    }

    // The reader stays on their hit when it is there still, or when the item at its place has only got another id, as when a
    // server has confirmed a message. Otherwise they are on the first.
    #setHits(hits) {
        const { current: before, currentIndex: place } = this;
        this.#hits = hits;
        this.#currentIndex = hits.length === 0 ? null : 0;
        if (!before || hits.length === 0) return;
        const kept = hits.findIndex((hit) => isSameHit(hit, before));
        const atPlace = hits[place];
        if (kept >= 0) this.#currentIndex = kept;
        else if (atPlace?.field === before.field && isSameRange(atPlace.range, before.range)) this.#currentIndex = place;
    }

    #fieldsOf(item) {
        return searchableFields(item, this.#scope, this.#state.wasAsked(itemID(item)) ? ASKED_TEXT_LIMIT : undefined)
            .filter(({ field }) => this.#isDrawn(item, field));
    }

    // Kept for the next query: with every letter, each message would be parsed again.
    #render(id, markdown, isToolCall) {
        const known = this.#rendered.get(id);
        if (known?.markdown === markdown && known.isToolCall === isToolCall) return known.text;
        const text = renderedText(markdown, isToolCall);
        this.#rendered.set(id, { markdown, isToolCall, text });
        return text;
    }

    #follow({ kind, index, count, name }) {
        const { items } = this.#state;
        if (kind === "renamed" || (kind === "status" && name !== "pendingPermissions")) return;
        if (kind === "replaced") this.#rendered.clear();
        if (isBlank(this.#query) || this.#isWaiting) return;
        if (kind === "added" && items.slice(index, index + count).every((item) => this.#fieldsOf(item).length === 0)) return;
        if (kind === "updated") {
            const item = items[index];
            if (isSameText(this.#found.get(itemID(item))?.fields ?? [], this.#fieldsOf(item))) return;
        }
        if (kind === "replaced") this.#moves += 1; // it is shown from its end
        // Whoever draws the hits has nothing to do for an item without one, and knows when all its rows are new ones.
        if (this.#searchItems(false)) this.#notify();
    }
}
