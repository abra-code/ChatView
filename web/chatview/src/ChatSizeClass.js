// The size class of a chat: "compact", the look of an iPhone, or "regular", that of a Mac. The host chooses one, or it
// follows the screen. The stylesheets read it from a class on the node of the chat: `cv-compact`, and for RichText
// `rt-size-compact` or `rt-size-regular`.

// As wide as a phone, or a phone on its side. RichText has the same limits (richtext.css).
const COMPACT = "(max-width: 480px), (pointer: coarse) and (max-height: 480px)";

export class ChatSizeClass {
    #node;
    #chosen;
    #screen;
    #isCompact;
    #listeners = new Set();
    #screenChanged = () => this.#update();

    constructor(node) {
        this.#node = node;
        this.#update();
    }

    get isCompact() {
        return this.#isCompact;
    }

    /** What the host has chosen: "compact", "regular", or undefined to follow the screen. Another value is as undefined. */
    get sizeClass() {
        return this.#chosen;
    }

    set sizeClass(value) {
        this.#chosen = value === "compact" || value === "regular" ? value : undefined;
        this.#update();
    }

    /** Follows the screen from now on: the chat is in the page. */
    start() {
        if (this.#screen) return;
        this.#screen = globalThis.matchMedia?.(COMPACT);
        this.#screen?.addEventListener("change", this.#screenChanged);
        this.#update();
    }

    /** The chat has left the page. */
    stop() {
        this.#screen?.removeEventListener("change", this.#screenChanged);
        this.#screen = undefined;
    }

    /** Calls `listener(isCompact)` after each change, until the function it returns is called. */
    subscribe(listener) {
        this.#listeners.add(listener);
        return () => { this.#listeners.delete(listener); };
    }

    #update() {
        const isCompact = this.#chosen === undefined
            ? (this.#screen ?? globalThis.matchMedia?.(COMPACT))?.matches === true : this.#chosen === "compact";
        if (isCompact === this.#isCompact) return;
        this.#isCompact = isCompact;
        this.#node.classList.toggle("cv-compact", isCompact);
        this.#node.classList.toggle("rt-size-compact", isCompact);
        this.#node.classList.toggle("rt-size-regular", !isCompact);
        for (const listener of [...this.#listeners]) listener(isCompact);
    }
}
