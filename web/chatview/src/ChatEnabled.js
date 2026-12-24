// Whether the chat can be used, as `isEnabled` in the environment of SwiftUI.
//
// The buttons and fields need nothing for it: `node` is a <fieldset>, and the browser disables every control in one that is
// disabled, also those that come later, and gives each its own state again afterwards. A part that takes clicks or keys in
// another way asks `isEnabled`, and one that shows something else then follows with `subscribe`.

import { make } from "./view/ChatParts.js";

export class ChatEnabled {
    /** Goes around everything that is in the chat. */
    node = make("fieldset", "cv-enabled");
    #listeners = new Set();

    constructor() {
        this.node.setAttribute("role", "none"); // it groups nothing that a screen reader should tell of
    }

    get isEnabled() {
        return !this.node.disabled;
    }

    set isEnabled(value) {
        const isDisabled = value === false;
        if (isDisabled === (this.node.disabled === true)) return;
        this.node.disabled = isDisabled;
        for (const listener of [...this.#listeners]) listener(!isDisabled);
    }

    /** Calls `listener(isEnabled)` after each change, until the function it returns is called. */
    subscribe(listener) {
        this.#listeners.add(listener);
        return () => { this.#listeners.delete(listener); };
    }
}
