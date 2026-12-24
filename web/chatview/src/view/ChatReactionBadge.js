// The reactions to a message, picture or file, on the corner of its box: a button for each emoji, with how many have given
// it, in the tint of the user when it is theirs too. A click adds the user's, or takes it back.

import { focusedIn } from "./ChatFocus.js";
import { make } from "./ChatParts.js";

// Whether something of it is seen: not only spaces, marks for other characters, and characters that draw nothing. U+2800 is
// an empty Braille pattern. One that the browser does not know yet is a sign in a box, and counts.
const VISIBLE = /[^\p{White_Space}\p{Default_Ignorable_Code_Point}\p{Cc}\p{Cf}\p{M}\u2800]/u;

export class ChatReactionBadge {
    #toggle;
    #chips = new Map(); // { node, count } by emoji

    /** `toggle(emoji)` is called for a click. */
    constructor(toggle) {
        this.#toggle = toggle;
        this.node = make("div", "cv-reactions");
        this.node.hidden = true;
        this.node.setAttribute("role", "group");
        this.node.setAttribute("aria-label", "Reactions");
    }

    /** Shows these: `[{ emoji, count, mine }]`. A chip stays the same one, or the keyboard would lose it with each click. */
    show(reactions) {
        const left = this.#chips;
        this.#chips = new Map();
        const focused = focusedIn(this.node);
        for (const { emoji, count, mine } of reactions) {
            if (!VISIBLE.test(emoji) || this.#chips.has(emoji)) continue;
            const chip = left.get(emoji) ?? this.#chip(emoji);
            left.delete(emoji);
            chip.count.textContent = count > 1 ? String(count) : "";
            chip.node.setAttribute("aria-pressed", String(mine));
            const there = this.node.children[this.#chips.size];
            if (there !== chip.node) this.node.insertBefore(chip.node, there ?? null);
            this.#chips.set(emoji, chip);
        }
        for (const { node } of left.values()) node.remove();
        // One that goes to another place loses the keyboard on the way.
        if (focused !== focusedIn(this.node) && this.node.contains(focused)) focused.focus({ preventScroll: true });
        this.node.hidden = this.#chips.size === 0;
    }

    #chip(emoji) {
        const count = make("span", "cv-reaction-count");
        // The "emoji" is a text from somebody else, and can be another one, of any length.
        const node = make("button", "cv-reaction", make("bdi", "cv-reaction-emoji", emoji), count);
        node.type = "button";
        node.tabIndex = -1; // until Tab comes to its message (ChatItemMenu.js)
        node.addEventListener("click", () => this.#toggle(emoji));
        return { node, count };
    }
}
