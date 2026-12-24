// Who is typing, at the end of a chat between people: three dots, and the names that are known.

import { make } from "./ChatParts.js";

export class ChatTypingRow {
    #label = make("div", "cv-typing-label");

    constructor() {
        const dots = make("div", "cv-typing-dots", ...[1, 2, 3].map(() => make("span", "")));
        dots.setAttribute("role", "img");
        dots.setAttribute("aria-label", "Typing");
        this.#label.dir = "auto"; // that of the words around the names, which it leaves out
        this.node = make("div", "cv-typing", dots, this.#label);
    }

    /** Shows these: `[{ id, name? }]`. */
    show(participants) {
        const names = participants.map(({ name }) => name).filter(Boolean);
        // In an element of its own a name cannot change the direction of the words after it.
        const [first, second] = names.map((name) => make("bdi", "", name));
        const texts = [[], [first, " is typing\u2026"], [first, " and ", second, " are typing\u2026"], ["Several people are typing\u2026"]];
        this.#label.replaceChildren(...make("div", "", ...texts[Math.min(names.length, 3)]).childNodes);
        this.#label.hidden = names.length === 0;
    }
}
