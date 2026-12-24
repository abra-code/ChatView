// The line under the composer: the options of the session, such as the model and the mode, how much of the context is used
// and what it cost, and whether the agent knows the conversation shown. As SessionStatusBar in ChatView on Apple, except
// that a text without room ends in "..." and is not cut in its middle.

import { ChatMenu } from "./ChatMenu.js";
import { focusedIn } from "./ChatFocus.js";
import { icon, make } from "./ChatParts.js";

const CONTEXTS = {
    synced: ["Context loaded", "The model remembers the conversation shown."],
    pending: ["Context on next message", "The conversation shown will load into the model with your next message."],
    fresh: ["Fresh context", "The transcript is shown for reference; the model starts with a fresh context."],
};

export class ChatStatusBar {
    #store;
    #ctx;
    #options = []; // { id, isMenu, node, update, close, focus }, the last for a menu
    #optionList = make("div", "cv-options");
    #usage = make("div", "cv-usage");
    #context = make("div", "cv-context");
    #onFocusLost;

    /**
     * `ctx` is as for ChatRows. `onFocusLost` is called when an option is gone, or has become a text, and the keyboard was in its
     * menu.
     */
    constructor(store, ctx, onFocusLost) {
        this.#store = store;
        this.#ctx = ctx;
        this.#onFocusLost = onFocusLost;
        this.node = make("div", "cv-status-bar", this.#optionList, this.#usage, this.#context);
        this.#updateOptions();
        this.#update();
        store.subscribe(({ kind, name }) => {
            if (kind !== "status") return;
            if (name === "configOptions") this.#updateOptions();
            this.#update();
        });
        ctx.enabled.subscribe((isEnabled) => { if (!isEnabled) this.close(); });
    }

    /** Closes a menu that is open, as the chat leaves the page: the menu would go on taking its presses and keys. */
    close() {
        for (const control of this.#options) control.close();
    }

    #update() {
        const { status, configuration } = this.#store;
        const { usage, configOptions, contextState } = status;
        const hasContext = !configuration.readOnly && status.isConfigured;
        this.node.hidden = !usage && configOptions.length === 0 && (!hasContext || contextState === "synced");
        this.#usage.textContent = usage ? usageText(usage) : "";
        this.#context.hidden = !hasContext;
        const [title, help] = CONTEXTS[contextState];
        this.#context.className = `cv-context cv-context-${contextState}`;
        this.#context.textContent = title;
        this.#context.title = help;
    }

    #updateOptions() {
        const { configOptions } = this.#store.status;
        const before = this.#options;
        // An option that is there still keeps its control.
        const left = [...before];
        this.#options = configOptions.map((option) => {
            const isMenu = option.options.length > 1;
            const index = left.findIndex((control) => control.id === option.id && control.isMenu === isMenu);
            const [control] = index < 0 ? [this.#control(option.id, isMenu)] : left.splice(index, 1);
            control.update(option);
            return control;
        });
        // A menu does not stay for an option that goes, or stands somewhere else now. The keyboard comes back to the option first.
        if (before.some((control, index) => control !== this.#options[index])) for (const control of before) control.close();
        const withKeyboard = before.find(({ node }) => node.contains(focusedIn(this.node)));
        for (const control of left) control.node.remove();
        this.#options.forEach((control, index) => {
            const there = this.#optionList.children[index];
            if (there === control.node) return;
            this.#optionList.insertBefore(control.node, there ?? null);
        });
        // The keyboard goes with what is taken out of the page, also when it is put back at once.
        if (!withKeyboard) return;
        if (!this.#options.includes(withKeyboard)) this.#onFocusLost();
        else if (!withKeyboard.node.contains(focusedIn(this.node))) withKeyboard.focus();
    }

    #control(id, isMenu) {
        if (isMenu) return { id, isMenu, ...optionMenu(this.#store, this.#ctx, (value) => this.#store.setConfigOption(id, value)) };
        const node = make("div", "cv-option");
        const update = (option) => {
            node.replaceChildren(...optionParts(option));
            node.title = optionText(option);
        };
        return { id, isMenu, node, update, close() {} };
    }
}

// The choices of an option in a menu. What is shown is what the agent has confirmed: a choice that it refuses, or never
// answers, is not shown as made.
function optionMenu(store, { enabled, sizeClass }, choose) {
    const title = make("span", "cv-option-title");
    const trigger = make("button", "cv-option-button", title, icon("M5 9l7 7 7-7"));
    trigger.type = "button";
    trigger.setAttribute("aria-haspopup", "menu");
    trigger.setAttribute("aria-expanded", "false");
    const node = make("div", "cv-option cv-option-menu", trigger);
    let shown; // the option
    let menu;
    const close = () => menu?.close();
    trigger.addEventListener("click", ({ detail, pointerType }) => {
        close();
        trigger.setAttribute("aria-expanded", "true");
        menu = new ChatMenu({
            host: enabled.node,
            label: shown.name,
            entries: shown.options.map(({ value, name }) => ({ title: name, isChecked: value === shown.currentValue, run: () => choose(value) })),
            anchor: trigger.getBoundingClientRect(),
            isCompact: sizeClass.isCompact,
            focus: detail === 0 ? "first" : pointerType === "touch" ? "none" : "menu", // a click of the keyboard has no detail
            scheduler: store.scheduler,
            onClose: ({ isFocusLost }) => {
                menu = undefined;
                trigger.setAttribute("aria-expanded", "false");
                if (isFocusLost) trigger.focus();
            },
        });
    });

    const update = (option) => {
        const key = ({ options, currentValue }) => JSON.stringify([currentValue, options.map(({ value, name }) => [value, name])]);
        // Another choice could come under the pointer just before the click.
        if (menu && key(option) !== key(shown)) close();
        shown = option;
        title.replaceChildren(...optionParts(option));
        trigger.title = optionText(option);
    };
    return { node, update, close, focus: () => trigger.focus() };
}

const choiceName = ({ currentValue, options }) => options.find(({ value }) => value === currentValue)?.name ?? currentValue;

const optionText = (option) => `${option.name}: ${choiceName(option)}`;

// The name and the choice each run in their own direction, and the name comes first in that of the page.
const optionParts = (option) => [make("bdi", "", option.name), document.createTextNode(": "), make("bdi", "", choiceName(option))];

function usageText({ used, size, costAmount, costCurrency }) {
    const tokens = size > 0 ? `${compact(used)} / ${compact(size)} tokens` : `${compact(used)} tokens`;
    if (!(costAmount > 0)) return tokens;
    return `${tokens} \u00B7 ${costCurrency === "USD" ? `$${costAmount.toFixed(4)}` : `${costAmount.toFixed(4)} ${costCurrency ?? ""}`.trimEnd()}`;
}

const compact = (count) => (count >= 1000 ? `${(count / 1000).toFixed(1)}k` : String(count));
