// The find bar over one document, and the find keys. Port of Sources/RichText/Find/RichTextFindBar.swift: a plain bar
// (a magnifier, the field, the count, previous and next, an options menu and Close) that edits a
// RichTextFindController, built with createElement and textContent only. The icons are CSS masks (richtext.css), so
// a host can restyle the bar with the rt-find-* classes.
//
// attachFindKeys scopes the keys to the document: Command-F (Control-F off a Mac) opens the bar and puts the focus in
// its field, Command-G and Shift-Command-G step through the matches, and Escape closes the bar, only while the focus
// is inside the container (the document or its bar). A click in the document gives it the focus, as the container
// is made focusable (tabIndex -1).

const OPTION_ITEMS = Object.freeze([
    ["caseSensitive", "Match Case"],
    ["wholeWord", "Whole Words"],
    ["diacriticSensitive", "Match Diacritics"],
    ["regularExpression", "Regular Expression"],
]);

function isMacPlatform() {
    const platform = globalThis.navigator?.userAgentData?.platform ?? globalThis.navigator?.platform ?? "";
    return /mac|iphone|ipad|ipod/i.test(String(platform));
}

function iconButton(doc, className, label) {
    const button = doc.createElement("button");
    button.type = "button";
    button.className = `rt-find-button ${className}`;
    button.setAttribute("aria-label", label);
    button.title = label;
    return button;
}

/**
 * The bar. options: document, placeholder ("Find"), returnFocus (called after the bar closes, so the focus can go
 * back to the document), isDisabled (a function: a disabled bar takes no input). Put bar.element where it shows; it
 * hides itself while the controller is not presented. Call destroy() when it goes away.
 */
export class RichTextFindBar {
    #controller;
    #doc;
    #options;
    #unsubscribe;
    #removeOutsideListener = null;

    constructor(controller, options = {}) {
        this.#controller = controller;
        this.#options = options;
        const doc = options.document ?? globalThis.document;
        this.#doc = doc;

        const bar = doc.createElement("div");
        bar.className = "rt-find-bar";
        bar.setAttribute("role", "search");

        const magnifier = doc.createElement("span");
        magnifier.className = "rt-find-icon rt-find-magnifier";
        magnifier.setAttribute("aria-hidden", "true");

        const field = doc.createElement("input");
        field.type = "search";
        field.className = "rt-find-field";
        field.placeholder = options.placeholder ?? "Find";
        field.setAttribute("aria-label", options.placeholder ?? "Find");
        field.setAttribute("autocomplete", "off");
        field.setAttribute("autocapitalize", "off");
        field.setAttribute("autocorrect", "off");
        field.spellcheck = false;
        field.addEventListener("input", () => {
            if (this.#disabled()) return;
            controller.query = field.value;
        });
        field.addEventListener("keydown", (event) => {
            // Enter and Escape while an input method composes belong to the input method (keyCode 229 covers Safari,
            // which ends the composition before the keydown).
            if (event.isComposing || event.keyCode === 229) return;
            if (event.key === "Enter") {
                event.preventDefault();
                if (this.#disabled()) return;
                if (event.shiftKey) controller.previous(); else controller.next();
            } else if (event.key === "Escape") {
                event.preventDefault();
                event.stopPropagation();
                this.close();
            }
        });

        const summary = doc.createElement("span");
        summary.className = "rt-find-summary";
        summary.setAttribute("aria-live", "polite");

        const previous = iconButton(doc, "rt-find-previous", "Previous match");
        previous.addEventListener("click", () => {
            if (!this.#disabled()) controller.previous();
        });
        const next = iconButton(doc, "rt-find-next", "Next match");
        next.addEventListener("click", () => {
            if (!this.#disabled()) controller.next();
        });

        const menuButton = iconButton(doc, "rt-find-options", "Find options");
        menuButton.setAttribute("aria-haspopup", "menu");
        menuButton.setAttribute("aria-expanded", "false");
        const menu = doc.createElement("div");
        menu.className = "rt-find-menu";
        menu.setAttribute("role", "menu");
        menu.hidden = true;
        const items = OPTION_ITEMS.map(([key, title]) => {
            const item = doc.createElement("button");
            item.type = "button";
            item.className = "rt-find-menu-item";
            item.setAttribute("role", "menuitemcheckbox");
            // The arrow keys move between the items (a menu), so Tab leaves the menu instead of walking it.
            item.tabIndex = -1;
            item.textContent = title;
            item.addEventListener("click", () => {
                controller.options = { ...controller.options, [key]: !controller.options[key] };
                this.#closeMenu();
                field.focus();
            });
            return [key, item];
        });
        menu.append(...items.map(([, item]) => item));
        const itemNodes = items.map(([, item]) => item);
        const focusItem = (index) => itemNodes[(index + itemNodes.length) % itemNodes.length].focus();
        menuButton.addEventListener("click", (event) => {
            if (!menu.hidden) {
                this.#closeMenu();
                return;
            }
            this.#openMenu();
            // Opened from the keyboard (a click with no pointer has detail 0): the focus goes to the first item.
            if (event?.detail === 0) focusItem(0);
        });
        const menuHolder = doc.createElement("span");
        menuHolder.className = "rt-find-menu-holder";
        menuHolder.append(menuButton, menu);
        // The keys of a menu: Escape closes an open menu first, from its items or its button (with the menu closed it
        // closes the bar); the arrow keys, Home and End move between the items, and Down on the button opens it.
        menuHolder.addEventListener("keydown", (event) => {
            if (event.key === "Escape" && !menu.hidden) {
                event.preventDefault();
                event.stopPropagation();
                this.#closeMenu();
                menuButton.focus();
                return;
            }
            const at = itemNodes.indexOf(doc.activeElement);
            if (menu.hidden) {
                if (event.key === "ArrowDown" && doc.activeElement === menuButton && !this.#disabled()) {
                    event.preventDefault();
                    this.#openMenu();
                    focusItem(0);
                }
                return;
            }
            const moves = { ArrowDown: at + 1, ArrowUp: at < 0 ? -1 : at - 1, Home: 0, End: -1 };
            if (Object.hasOwn(moves, event.key)) {
                event.preventDefault();
                focusItem(moves[event.key]);
            }
        });
        // The menu closes when the focus leaves it (Tab, or a click elsewhere in the page).
        menuHolder.addEventListener("focusout", (event) => {
            const to = event.relatedTarget;
            if (!menu.hidden && to && !menuHolder.contains(to)) this.#closeMenu();
        });

        const close = iconButton(doc, "rt-find-close", "Close find");
        close.addEventListener("click", () => this.close());

        bar.append(magnifier, field, summary, previous, next, menuHolder, close);
        this.element = bar;
        this.field = field;
        this.#parts = { bar, field, summary, previous, next, menuButton, menu, menuHolder, items, close };
        this.#unsubscribe = controller.subscribe(() => this.#update());
        this.#update();
    }

    #parts;

    #disabled() {
        return typeof this.#options.isDisabled === "function" && this.#options.isDisabled() === true;
    }

    #openMenu() {
        const { menu, menuButton, menuHolder } = this.#parts;
        if (!menu.hidden) return;
        menu.hidden = false;
        menuButton.setAttribute("aria-expanded", "true");
        const onPointer = (event) => {
            // composedPath sees into a shadow root, where event.target at the document is the host element. A press
            // anywhere but the button and the menu (the field included) closes the menu.
            const path = typeof event.composedPath === "function" ? event.composedPath() : null;
            const inside = path ? path.includes(menuHolder) : menuHolder.contains(event.target);
            if (!inside) this.#closeMenu();
        };
        this.#doc.addEventListener("pointerdown", onPointer, true);
        this.#removeOutsideListener = () => this.#doc.removeEventListener("pointerdown", onPointer, true);
    }

    #closeMenu() {
        const { menu, menuButton } = this.#parts;
        menu.hidden = true;
        menuButton.setAttribute("aria-expanded", "false");
        this.#removeOutsideListener?.();
        this.#removeOutsideListener = null;
    }

    /** Closes the bar (clearing the query, so nothing stays painted) and gives the focus back. */
    close() {
        this.#closeMenu();
        this.#controller.dismiss();
        this.#options.returnFocus?.();
    }

    /** Shows the state of the controller: visibility, the field, the count, the buttons, the options, the focus. */
    #update() {
        const controller = this.#controller;
        const { bar, field, summary, previous, next, menuButton, items, close } = this.#parts;
        bar.hidden = !controller.isPresented;
        if (field.value !== controller.query) field.value = controller.query;
        summary.textContent = controller.summary;
        const disabled = this.#disabled();
        const empty = controller.ranges.length === 0;
        field.disabled = disabled;
        previous.disabled = disabled || empty;
        next.disabled = disabled || empty;
        menuButton.disabled = disabled;
        // A disabled bar takes no input at all, as SwiftUI disables every control under a disabled view.
        close.disabled = disabled;
        const options = controller.options;
        for (const [key, item] of items) item.setAttribute("aria-checked", options[key] ? "true" : "false");
        if (!controller.isPresented || disabled) this.#closeMenu();
        // The focus goes to the field when the reader asked for it (Command-F) and no bar has honored that request:
        // a repeat Command-F puts the reader back in the field, a bar a host opened leaves the focus where it is.
        if (controller.isPresented && !disabled && controller.focusRequests !== controller.focusHonored) {
            controller.markFocusHonored();
            field.focus();
            field.select?.();
        }
    }

    /** Called by a host when the disabled state around the bar changes. */
    refresh() {
        this.#update();
    }

    destroy() {
        this.#closeMenu();
        this.#unsubscribe();
    }
}

/**
 * Installs the find keys on a container that holds the document and its bar; they act only while the focus is inside
 * it. options: isDisabled (a function: no key acts while it returns true), mac (true for the Command key; default
 * from the platform). Returns a function that removes them.
 */
export function attachFindKeys(container, controller, options = {}) {
    if (container.getAttribute?.("tabindex") === null || container.getAttribute?.("tabindex") === undefined) container.tabIndex = -1;
    const mac = options.mac ?? isMacPlatform();
    const onKey = (event) => {
        if (event.isComposing || event.keyCode === 229) return;
        if (typeof options.isDisabled === "function" && options.isDisabled() === true) return;
        const command = mac ? event.metaKey && !event.ctrlKey : event.ctrlKey && !event.metaKey;
        // On a layout without Latin letters (Russian, Greek) the key is not "f": the physical key (code KeyF) stands in.
        const typed = String(event.key ?? "").toLowerCase();
        const physical = /^Key[A-Z]$/.test(String(event.code ?? "")) ? event.code.slice(3).toLowerCase() : "";
        const key = typed.length === 1 && !/[a-z]/.test(typed) && physical ? physical : typed;
        if (command && !event.altKey && key === "f" && !event.shiftKey) {
            event.preventDefault();
            controller.present(true);
        } else if (command && !event.altKey && key === "g") {
            if (!controller.isPresented && controller.ranges.length === 0) return;
            event.preventDefault();
            if (event.shiftKey) controller.previous(); else controller.next();
        } else if (key === "escape" && controller.isPresented && !command && !event.altKey) {
            event.preventDefault();
            controller.dismiss();
            container.focus?.();
        }
    };
    container.addEventListener("keydown", onKey);
    return () => container.removeEventListener("keydown", onKey);
}
