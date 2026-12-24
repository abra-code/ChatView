// Keeps what the reader looks at in its place when content above it changes its height, in a browser that does not do so
// itself: a Safari without overflow-anchor. ChatTranscriptView.js makes one only there.
//
// After each scroll it remembers what is at the top edge, from the row down to the smallest part of it, as an image can
// grow inside the very message that is read. A message that streams is drawn anew with every word, and then its row, which
// stays, is what counts.

export class ChatScrollAnchor {
    #scroller;
    #list;
    #remembered = []; // { node, top } from the outside in, with the distance from the top of the list

    constructor(scroller, list) {
        this.#scroller = scroller;
        this.#list = list;
    }

    remember() {
        const edge = this.#scroller.getBoundingClientRect().top;
        const start = this.#list.getBoundingClientRect().top;
        this.#remembered = [];
        for (let parent = this.#list; parent;) {
            let found;
            for (const node of parent.children) {
                const { top, bottom, height } = node.getBoundingClientRect();
                if (height > 0 && bottom > edge) {
                    this.#remembered.push({ node, top: top - start });
                    if (top < edge) found = node; // it begins above the edge: more exactly, what is in it
                    break;
                }
            }
            parent = found;
        }
    }

    /** Moves the view by as much as what was remembered has moved in the list. */
    restore() {
        const kept = this.#remembered.findLast(({ node }) => this.#list.contains(node));
        if (!kept) return;
        const moved = kept.node.getBoundingClientRect().top - this.#list.getBoundingClientRect().top - kept.top;
        if (Math.abs(moved) >= 1) this.#scroller.scrollTop += moved;
    }
}
