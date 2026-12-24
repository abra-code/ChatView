// A part under a caption that folds it, as a DisclosureGroup with a Label in ChatView on Apple: the chevron is before the
// caption on a desktop, and at the other end of the line on a phone.

import { icon, make } from "./ChatParts.js";

export class ChatDisclosure {
    #title = make("span", "cv-disclosure-title");
    #button;
    #body;
    #isOpen = false;
    #onToggle;

    /**
     * `label` is the path of an icon, for the caption that `title` sets, or a node that is the whole caption. `onToggle()` is
     * called after it was folded or unfolded.
     */
    constructor(label, body, isOpen, onToggle = () => {}) {
        this.#body = body;
        this.#onToggle = onToggle;
        const chevron = icon("M9 5l7 7-7 7");
        chevron.classList.add("cv-disclosure-chevron");
        const caption = typeof label === "string" ? [icon(label), this.#title] : [label];
        this.#button = make("button", "cv-disclosure-header", chevron, ...caption);
        this.#button.type = "button";
        this.#button.addEventListener("click", () => {
            this.#show(!this.#isOpen);
            this.#onToggle();
        });
        body.classList.add("cv-disclosure-body");
        this.node = make("div", "cv-disclosure", this.#button);
        this.#show(isOpen);
    }

    get isOpen() {
        return this.#isOpen;
    }

    set title(text) {
        if (this.#title.textContent !== text) this.#title.textContent = text;
    }

    /** Unfolds it, for the user. */
    open() {
        if (this.#isOpen) return;
        this.#show(true);
        this.#onToggle();
    }

    #show(isOpen) {
        this.#isOpen = isOpen;
        this.#button.setAttribute("aria-expanded", String(isOpen));
        if (isOpen) this.node.append(this.#body);
        else this.#body.remove();
    }
}
