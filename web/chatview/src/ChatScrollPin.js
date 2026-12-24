// Whether a transcript follows its end. It does while the reader is at the end ("pinned"), and stops when the reader
// scrolls up, so that a streaming answer never pulls them back. No DOM: ChatTranscriptView.js gives it what it measures.
// The rules are those of ChatScrollPin.swift of the ChatView package, without its guesses about who moved the view.
//
// A browser moves the view by itself in one case only: when the content becomes shorter than where the view is, it goes
// up to the new end. Any other way up is the reader's. Growing content, or another size of the view, leaves the place as
// it is and moves the end away from it.

const TOLERANCE = 24;  // this close to the end counts as at the end
const JITTER = 1;      // the browser rounds what it reports

export class ChatScrollPin {
    #isPinned = true;
    #place = 0; // while pinned the furthest the view has been, as far as the content still reaches; then the last one

    get isPinned() {
        return this.#isPinned;
    }

    /** Where to put the view back after the browser has lost its place; while pinned that is the end. */
    get place() {
        return this.#place;
    }

    /** Follows the end from now on: the reader asked for it, or another conversation is shown. */
    pin() {
        this.#isPinned = true;
        this.#place = 0;
    }

    /** Stops following: the view was moved to `top` for the reader. */
    unpin(top) {
        this.#isPinned = false;
        this.#place = top;
    }

    /** The view was moved to the end, to `top`. */
    followed(top) {
        this.#place = top;
    }

    /**
     * What there is after a scroll or a change of size: `top` is the scroll offset, with the heights of the content and
     * of the view. Returns whether to move the view to the end now.
     */
    measured({ top, contentHeight, viewHeight }) {
        const end = Math.max(0, contentHeight - viewHeight);
        const isAtEnd = end - top <= TOLERANCE;
        if (!this.#isPinned) {
            // Down onto the end, or all of it is in view. Content that got shorter puts the reader there too, by moving
            // the view up: that is no wish to follow.
            this.#isPinned = isAtEnd && (end === 0 || top > this.#place);
            this.#place = top;
            return false;
        }
        const furthest = Math.min(this.#place, end);
        if (top >= furthest - JITTER) {
            this.#place = Math.max(furthest, top);
            return end - top > JITTER;
        }
        // A slow scroll up begins close to the end. The furthest place stays, so that the next words do not undo it.
        this.#place = furthest;
        if (isAtEnd) return false;
        this.#isPinned = false;
        this.#place = top;
        return false;
    }
}
