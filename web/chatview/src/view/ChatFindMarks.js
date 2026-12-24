// The marks on the hits of the find (ChatFind.js) in the rows of the transcript. They look as those of RichText's own find:
// its two highlights, which are for the whole page, and its colors (richtext.css). Nothing is put into the rows, so a
// selection stays. Where a browser has no CSS highlights nothing is marked, and the find counts and scrolls still.
//
// A row tells where it shows a text, `part(field)`, and is not asked to tell when it has drawn that anew: the first node in
// it is another one then.

import { CURRENT_HIGHLIGHT, documentText, MATCH_HIGHLIGHT, rangeEndpoints } from "../ChatRichText.js";

const isSameList = (a, b) => a.length === b.length && a.every((one, index) => one === b[index]);

export class ChatFindMarks {
    #marked = new Map(); // by the row: { hits, drawn, places }, where a place is that of the hit with the same index
    #current;            // the mark of the hit the reader is on

    /** Marks these hits, and no others: `[{ row, hits }]`. `current` is one of the hits. Returns where that one is, if it is drawn. */
    show(rows, current) {
        const before = this.#marked;
        this.#marked = new Map();
        const all = highlight(MATCH_HIGHLIGHT, 0);
        let shown;
        for (const { row, hits } of rows) {
            const drawn = [...new Set(hits.map(({ field }) => field))].map((field) => row.part(field)?.childNodes[0]);
            let marked = before.get(row);
            if (marked?.hits === hits && isSameList(marked.drawn, drawn)) {
                before.delete(row);
            } else {
                marked = { hits, drawn, places: placesOf(row, hits) };
                for (const place of marked.places) if (place) all?.add(place);
            }
            this.#marked.set(row, marked);
            const index = hits.indexOf(current);
            if (index >= 0) shown = marked.places[index];
        }
        for (const { places } of before.values()) for (const place of places) if (place) all?.delete(place);
        if (this.#current !== shown) {
            const one = highlight(CURRENT_HIGHLIGHT, 1);
            if (this.#current) one?.delete(this.#current);
            if (shown) one?.add(shown);
            this.#current = shown;
        }
        return shown;
    }

    get isEmpty() {
        return this.#marked.size === 0;
    }
}

function placesOf(row, hits) {
    const texts = new Map();
    return hits.map(({ field, range }) => {
        if (!texts.has(field)) texts.set(field, documentText(row.part(field)));
        const ends = rangeEndpoints(texts.get(field), range);
        return ends && place(ends);
    });
}

// A StaticRange costs nothing when the page changes. Each live Range would be looked at with every word that streams in.
function place({ startNode: startContainer, startOffset, endNode: endContainer, endOffset }) {
    return new StaticRange({ startContainer, startOffset, endContainer, endOffset });
}

function highlight(name, priority) {
    const registry = globalThis.CSS?.highlights;
    if (!registry || typeof Highlight !== "function") return null;
    if (!registry.has(name)) {
        const made = new Highlight();
        made.priority = priority;
        registry.set(name, made);
    }
    return registry.get(name);
}
