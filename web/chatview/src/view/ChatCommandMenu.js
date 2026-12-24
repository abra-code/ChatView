// The slash commands of an agent that the user's draft may become, over the composer: "/" lists them and each further
// letter leaves fewer. As SlashCommandMenuView in ChatView on Apple. A chosen command goes into the field, and is sent as
// an ordinary message.

import { matchingCommands } from "../ChatText.js";
import { make, prose } from "./ChatParts.js";

// A menu and not a list to look through: typing leaves fewer.
const MOST_SHOWN = 5;

export class ChatCommandMenu {
    #choose;
    #shown = []; // the commands, and at the end how many more there are
    node = make("div", "cv-commands");

    /** `choose(name)` gets the name of a command, without its "/". */
    constructor(choose) {
        this.#choose = choose;
        this.node.setAttribute("role", "group");
        this.node.setAttribute("aria-label", "Commands");
        this.node.hidden = true;
    }

    /** Shows what matches this draft, or nothing. */
    update(draft, commands) {
        const matches = matchingCommands(draft, commands);
        const shown = [...matches.slice(0, MOST_SHOWN), Math.max(0, matches.length - MOST_SHOWN)];
        if (shown.length === this.#shown.length && shown.every((one, index) => one === this.#shown[index])) return;
        this.#shown = shown;
        const more = shown.at(-1);
        this.node.hidden = matches.length === 0;
        this.node.replaceChildren(
            ...matches.slice(0, MOST_SHOWN).map((command) => this.#row(command)),
            ...(more === 0 ? [] : [make("div", "cv-commands-more", `${more} more\u2026 keep typing to narrow`)]),
        );
    }

    #row({ name, description }) {
        // As the field has it: in a page from right to left, "/review" would read "review/".
        const command = prose("span", "cv-command-name", `/${name}`);
        const row = make("button", "cv-command", command, prose("span", "cv-command-text", description));
        row.type = "button";
        // The field keeps the keyboard.
        row.addEventListener("mousedown", (event) => event.preventDefault());
        row.addEventListener("click", () => this.#choose(name));
        return row;
    }
}
