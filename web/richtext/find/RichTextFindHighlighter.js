// Paints the matches of a find controller over a document drawn by RichTextDOMRenderer.js, and scrolls the current
// match into view. The controller searches the text of the rendered document (documentText): its text nodes in
// order, with a newline between blocks and for each line break, so a range maps back to the nodes that show it.
// List markers are drawn by CSS (::marker), so they are not in that text, as on Android.
//
// Painting uses the CSS Custom Highlight API (CSS.highlights, ::highlight() in richtext.css), which colors ranges
// without changing the DOM, as TextKit paints without laying the text out again: every match in "rt-find-match", the
// current one also in "rt-find-current". The two highlights are shared by every document on the page; each
// highlighter adds and removes only its own ranges. Where the API is missing nothing is painted, and find still
// counts and scrolls.

const BLOCK_TAGS = new Set(["P", "H1", "H2", "H3", "H4", "H5", "H6", "PRE", "BLOCKQUOTE", "UL", "OL", "LI", "TABLE",
    "THEAD", "TBODY", "TR", "TH", "TD", "HR", "DIV"]);

export const MATCH_HIGHLIGHT = "rt-find-match";
export const CURRENT_HIGHLIGHT = "rt-find-current";

/**
 * The text of a rendered document as find searches it: { text, pieces }, where each piece is { node, start } for a
 * text node whose characters sit at start in text.
 */
export function documentText(root) {
    let text = "";
    const pieces = [];
    const breakLine = () => {
        if (text.length > 0 && !text.endsWith("\n")) text += "\n";
    };
    const walk = (node) => {
        for (const child of node.childNodes ?? []) {
            if (child.nodeType === 3) {
                const data = String(child.data ?? "");
                if (data.length > 0) {
                    pieces.push({ node: child, start: text.length });
                    text += data;
                }
            } else if (child.nodeType === 1) {
                const tag = String(child.tagName ?? "").toUpperCase();
                if (tag === "BR") {
                    text += "\n";
                    continue;
                }
                // An image placeholder (RichTextImages.js) is not document text.
                if (typeof child.getAttribute === "function" && child.getAttribute("data-rt-find-skip") !== null) {
                    continue;
                }
                const block = BLOCK_TAGS.has(tag);
                if (block) breakLine();
                walk(child);
                if (block) breakLine();
            }
        }
    };
    if (root) walk(root);
    return { text, pieces };
}

/**
 * Where a range of documentText(root).text starts and ends in the DOM: { startNode, startOffset, endNode, endOffset },
 * or null when no character of the range is in a text node (a range of newlines only).
 */
export function rangeEndpoints(map, range) {
    const pieces = map.pieces;
    let first = null;
    let last = null;
    // The pieces are in order, so a binary search finds the first that ends after the start of the range: a scan
    // from the first piece for each match costs matches x pieces on every keystroke of a long document.
    let low = 0;
    let high = pieces.length;
    while (low < high) {
        const middle = (low + high) >> 1;
        if (pieces[middle].start + pieces[middle].node.data.length <= range.start) low = middle + 1;
        else high = middle;
    }
    for (let i = low; i < pieces.length; i++) {
        const piece = pieces[i];
        const end = piece.start + piece.node.data.length;
        if (end <= range.start) continue;
        if (piece.start >= range.end) break;
        if (first === null) first = piece;
        last = piece;
    }
    if (first === null) return null;
    return {
        startNode: first.node,
        startOffset: Math.min(first.node.data.length, Math.max(0, range.start - first.start)),
        endNode: last.node,
        endOffset: Math.min(last.node.data.length, range.end - last.start),
    };
}

function sharedHighlight(name, priority) {
    const registry = globalThis.CSS?.highlights;
    const Highlight = globalThis.Highlight;
    if (!registry || typeof Highlight !== "function") return null;
    let highlight = registry.get(name);
    if (!highlight) {
        highlight = new Highlight();
        highlight.priority = priority;
        registry.set(name, highlight);
    }
    return highlight;
}

// The element itself and its ancestors that scroll, innermost first.
function scrollers(node) {
    const out = [];
    const view = node.ownerDocument?.defaultView;
    for (let element = node.nodeType === 1 ? node : node.parentElement; element; element = element.parentElement) {
        const style = view?.getComputedStyle?.(element);
        const overflow = style ? style.overflowY : "";
        if ((overflow === "auto" || overflow === "scroll") && element.scrollHeight > element.clientHeight) out.push(element);
    }
    return out;
}

const SCROLL_MARGIN = 24;

// Moves each scroller as little as it takes to show the rectangle of the range, with a margin, then the window.
// obscured is the height covered at the top of the innermost scroller (or of the window, when nothing scrolls) by a
// header pinned there, such as a sticky find bar: a match is kept below it.
function scrollRangeIntoView(domRange, root, obscured = 0) {
    if (typeof domRange.getBoundingClientRect !== "function") return;
    // A document that is not laid out (display: none) gives an empty rectangle at 0, 0: nothing to show.
    const laidOut = domRange.getBoundingClientRect();
    if (laidOut.width === 0 && laidOut.height === 0) return;
    const found = scrollers(root);
    found.forEach((scroller, index) => {
        const top = SCROLL_MARGIN + (index === 0 ? obscured : 0);
        const rect = domRange.getBoundingClientRect();
        const box = scroller.getBoundingClientRect();
        if (rect.top < box.top + top) scroller.scrollTop -= box.top + top - rect.top;
        else if (rect.bottom > box.bottom - SCROLL_MARGIN) scroller.scrollTop += rect.bottom - (box.bottom - SCROLL_MARGIN);
    });
    const view = root.ownerDocument?.defaultView;
    if (!view) return;
    const rect = domRange.getBoundingClientRect();
    const top = SCROLL_MARGIN + (found.length === 0 ? obscured : 0);
    if (rect.top < top) view.scrollBy(0, rect.top - top);
    else if (rect.bottom > view.innerHeight - SCROLL_MARGIN) view.scrollBy(0, rect.bottom - (view.innerHeight - SCROLL_MARGIN));
}

/**
 * Binds a controller to a rendered document. Call documentChanged() after the document is drawn again, and
 * disconnect() when it goes away. The current match is scrolled into view when it changes, not when the document
 * is drawn again around it, so a document that streams in does not pull the reader back.
 */
export class RichTextFindHighlighter {
    #controller;
    #root;
    #map = { text: "", pieces: [] };
    // The DOM range of each match by its index (null where none was made), and the matches and map they were made
    // from: a step to the next match moves only the current highlight.
    #painted = [];
    #paintedRanges = null;
    #paintedMap = null;
    #paintedCurrent = null;
    #lastCurrent = null;
    #unsubscribe;
    #disconnected = false;
    #obscuredTop;

    /**
     * options: obscuredTop (a function returning the height, in CSS pixels, that a header pinned to the top of the
     * nearest scroller covers, such as a sticky find bar; the current match is scrolled below it).
     */
    constructor(controller, root, options = {}) {
        this.#controller = controller;
        this.#root = root;
        this.#obscuredTop = typeof options.obscuredTop === "function" ? options.obscuredTop : () => 0;
        this.#unsubscribe = controller.subscribe(() => this.#paint());
        this.documentChanged();
    }

    /** The text the controller searches, with its map back to the DOM. */
    get map() {
        return this.#map;
    }

    documentChanged() {
        if (this.#disconnected) return;
        this.#map = documentText(this.#root);
        const before = this.#controller.text;
        this.#controller.bind(this.#map.text);
        // The text is the same (a redraw of the same source): the controller does not notify, but the text nodes
        // are new, so paint again.
        if (before === this.#map.text) this.#paint();
    }

    disconnect() {
        this.#disconnected = true;
        this.#unsubscribe();
        this.#clear();
    }

    #clear() {
        const matches = sharedHighlight(MATCH_HIGHLIGHT, 0);
        const current = sharedHighlight(CURRENT_HIGHLIGHT, 1);
        for (const range of this.#painted) {
            if (range) matches?.delete(range);
        }
        if (this.#paintedCurrent) current?.delete(this.#paintedCurrent);
        this.#painted = [];
        this.#paintedRanges = null;
        this.#paintedMap = null;
        this.#paintedCurrent = null;
    }

    #domRange(range) {
        const doc = this.#root.ownerDocument;
        const ends = rangeEndpoints(this.#map, range);
        if (!ends || typeof doc?.createRange !== "function") return null;
        const domRange = doc.createRange();
        domRange.setStart(ends.startNode, ends.startOffset);
        domRange.setEnd(ends.endNode, ends.endOffset);
        return domRange;
    }

    #paint() {
        const controller = this.#controller;
        const index = controller.currentIndex;
        const matches = sharedHighlight(MATCH_HIGHLIGHT, 0);
        const current = sharedHighlight(CURRENT_HIGHLIGHT, 1);
        if (controller.ranges !== this.#paintedRanges || this.#map !== this.#paintedMap) {
            this.#clear();
            if (matches) {
                this.#painted = controller.ranges.map((range) => {
                    const domRange = this.#domRange(range);
                    if (domRange) matches.add(domRange);
                    return domRange;
                });
            }
            this.#paintedRanges = controller.ranges;
            this.#paintedMap = this.#map;
        } else if (this.#paintedCurrent) {
            current?.delete(this.#paintedCurrent);
            this.#paintedCurrent = null;
        }
        let currentRange = null;
        if (index !== null && index < controller.ranges.length) {
            currentRange = matches ? this.#painted[index] : this.#domRange(controller.ranges[index]);
        }
        if (currentRange && current) {
            current.add(currentRange);
            this.#paintedCurrent = currentRange;
        }
        // The options are in the key: a change of them can move the current match while its index stays the same. The
        // steps are in it too, so Enter on the only match brings it back into view.
        const key = index === null ? null : `${controller.query}\u0000${JSON.stringify(controller.options)}\u0000${index}\u0000${controller.steps}`;
        if (currentRange && key !== this.#lastCurrent) {
            const obscured = Number(this.#obscuredTop());
            scrollRangeIntoView(currentRange, this.#root, Number.isFinite(obscured) && obscured > 0 ? obscured : 0);
        }
        this.#lastCurrent = key;
    }
}
