// The find bar of a chat: that of RichText, which works with the find of the store (ChatFind.js) as it does with its own,
// and two more items in its menu, for what is looked through.

import { attachFindKeys, RichTextFindBar } from "../ChatRichText.js";
import { focusedIn } from "./ChatFocus.js";
import { make } from "./ChatParts.js";

const SCOPE_ITEMS = [["thoughts", "Include Thoughts"], ["toolCalls", "Include Tool Calls"]];

export class ChatFindBar {
    #find;
    #bar;
    #returnTo; // what had the keyboard when the reader opened the bar
    #chat;
    #transcript;
    #menu;
    #menuButton;
    #steps; // the buttons for the previous and the next hit
    #isDisabled;

    /**
     * For the chat `node`, whose keys it takes. The keyboard goes back to where it was when the bar is closed, or to
     * `transcript`, to be scrolled. While `isDisabled()` it does nothing.
     */
    constructor(find, { node, transcript, isDisabled }) {
        this.#find = find;
        this.#chat = node;
        this.#transcript = transcript;
        this.#bar = new RichTextFindBar(find, { placeholder: "Find in conversation", returnFocus: () => this.#returnFocus(), isDisabled });
        this.node = this.#bar.element;
        this.node.classList.add("cv-find");
        [this.#menu] = this.node.querySelectorAll(".rt-find-menu");
        [this.#menuButton] = this.node.querySelectorAll(".rt-find-options");
        this.#addScope();
        this.#steps = [".rt-find-previous", ".rt-find-next"].map((name) => this.node.querySelectorAll(name)[0]);
        this.#isDisabled = isDisabled;
        find.subscribe(() => this.#updateSteps()); // after the bar, which has them only while there are hits
        this.#bar.field.addEventListener("focus", ({ relatedTarget: from }) => {
            // From nowhere, as from another window, it was where it was before.
            if (from && !this.node.contains(from)) this.#returnTo = node.contains(from) ? from : undefined;
        });
        // An Escape that closes the menu of an option, or any key that something in the chat has taken, is not for the find.
        attachFindKeys({
            getAttribute: () => "",
            addEventListener: (type, listener) => node.addEventListener(type, (event) => {
                if (!event.defaultPrevented) listener(event);
            }),
            focus: () => this.#returnFocus(),
        }, find, { isDisabled });
    }

    /** The chat was disabled or enabled. */
    refresh() {
        this.#bar.refresh();
        this.#updateSteps();
    }

    /** The chat goes away, and an open menu listens to the page. */
    close() {
        this.#closeMenu();
    }

    // Without a Return key they are the only way to run a search for a regular expression.
    #updateSteps() {
        if (this.#find.canSearchOn && !this.#isDisabled()) for (const button of this.#steps) button.disabled = false;
        // One that is off now, as nothing was found, would leave the keyboard with nothing.
        if (this.#steps.some((button) => button.disabled && button === focusedIn(this.node))) this.#bar.field.focus();
    }

    #addScope() {
        const separator = make("div", "cv-find-separator");
        separator.setAttribute("role", "separator");
        const items = SCOPE_ITEMS.map(([name, title]) => {
            const item = make("button", "rt-find-menu-item", title);
            item.type = "button";
            item.tabIndex = -1;
            item.setAttribute("role", "menuitemcheckbox");
            item.addEventListener("click", () => {
                this.#find.scope = { ...this.#find.scope, [name]: !this.#find.scope[name] };
                this.#closeMenu();
                this.#bar.field.focus();
            });
            return [name, item];
        });
        this.#menu.append(separator, ...items.map(([, item]) => item));
        const update = () => {
            const { scope } = this.#find;
            for (const [name, item] of items) item.setAttribute("aria-checked", String(scope[name]));
        };
        this.#find.subscribe(update);
        update();
        // RichText's bar moves between its own items only, so the keys are taken before it sees them.
        this.#menu.addEventListener("keydown", (event) => {
            const all = this.#menu.querySelectorAll(".rt-find-menu-item");
            const at = [...all].indexOf(focusedIn(this.node));
            const to = { ArrowDown: at + 1, ArrowUp: at < 0 ? all.length - 1 : at - 1, Home: 0, End: all.length - 1 }[event.key];
            if (to === undefined) return;
            event.preventDefault();
            event.stopPropagation();
            all[(to + all.length) % all.length].focus();
        });
    }

    // Its button is the only way.
    #closeMenu() {
        if (!this.#menu.hidden) this.#menuButton.click();
    }

    // Unless the keyboard is somewhere else in the chat, from where Escape has closed the bar.
    #returnFocus() {
        const focused = focusedIn(this.node);
        const target = this.#returnTo;
        this.#returnTo = undefined;
        if (focused && this.#chat.contains(focused) && !this.node.contains(focused)) return;
        if (target?.isConnected && !target.disabled) target.focus();
        if (!target || focusedIn(this.node) !== target) this.#transcript.focus({ preventScroll: true });
    }
}
