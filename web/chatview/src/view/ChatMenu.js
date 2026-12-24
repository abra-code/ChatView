// The menus of a chat: that of a message, and the choices of an option of the session. On a Mac they behave as an NSMenu, on
// an iPhone as a UIMenu.
//
// While a menu is open nothing else in the window takes a press, a key or the wheel. It lies in a layer over the whole
// window, on top of everything (a popover), so no box around the chat cuts it off and nothing in the page moves for it.
//
// A PRESS BESIDE THE MENU closes it and does nothing else. The menu goes when the press begins, and the layer when it has ended:
// otherwise the end of the press would be a click on what is behind.
//
// WITH THE MOUSE: a menu that was opened by a press goes on with it, so one can hold the button, go to a row and let go. A
// submenu opens when the pointer rests on its row, and stays while the pointer is on its way there across other rows.
//
// WITH THE KEYBOARD: the arrows, Home and End, Return and Space, and the first letters of a row. Escape closes the submenu, or
// else the menu. Tab closes all. The keys work wherever the keyboard is, as it stays in the text field when a finger has opened
// the menu.

import { focusedIn, isLostAfterReturn } from "./ChatFocus.js";
import { ignoreHeldKey } from "./ChatHeldKey.js";
import { isOnTheWay, menuPlace, submenuPlace } from "./ChatMenuPlace.js";
import { icon, make, prose } from "./ChatParts.js";

const CHECK = "M5 13l4.5 5L19 6.5";
const CHEVRON = "M9 5l7 7-7 7";

const MARGIN = 6;             // from the edge of the window
const REST = 150;             // milliseconds the pointer rests on a row before its submenu opens
const ON_THE_WAY = 300;       // and on another row, before the submenu closes
const NEXT_LETTER = 1000;     // letters that come sooner belong to one word
const END_OF_PRESS = 50;      // until its click, and its context menu on Windows, have come
const KEPT_IN = ["pointerup", "pointercancel", "mousedown", "mouseup", "click", "auxclick", "dblclick", "contextmenu", "touchstart", "touchend"];

export class ChatMenu {
    #options;
    #layer = make("div", "cv-layer");
    #levels = []; // { panel, rows: [{ node, entry, group }], current }, the menu and then the submenu that is open
    #isOpen = true;
    #isRTL;
    #host;
    #before; // what had the keyboard
    #unsubscribe;
    #hasPressed = false; // whether a press began since the menu is there
    #pointer;            // where it was last
    #letters = "";
    #timers = { rest: {}, letters: {}, layer: {} }; // the keys for the scheduler, for this menu alone
    #pageKey = (event) => this.#keyPressed(event);
    #pageResized = () => this.#place();
    #pageLeft = () => this.close(); // for another window, or for a frame of the page

    /**
     * Opens at once.
     *
     *   entries      [{ title, icon?, isDestructive?, isChecked?, run() }], or with `entries` in place of `run` for a submenu. With
     *                `isRow` too, the entries stand in one row in a compact chat. `isChecked`, true or false, makes the entry one
     *                choice of several. `icon` is an element
     *   label        what a screen reader calls the menu
     *   enabled      the ChatEnabled of the chat, in the page: the menu goes into its node, has the font, the colors and the
     *                direction there, and closes when the chat becomes disabled
     *   anchor       { left, top, right, bottom } in the window: a point, or the box the menu stands at
     *   align        "start", "center" or "end" of that box
     *   isCompact    the look of an iPhone
     *   focus        where the keyboard goes: "first" entry, for a menu opened with it; "menu", with no row chosen, for the mouse;
     *                "none" for a finger, as the keyboard of the screen would go
     *   scheduler    the timers of the chat
     *   onClose      called when the menu is gone, before the `run` of what was chosen. `{ isFocusLost }` tells that the keyboard was
     *                in the menu, and what had it before is gone or cannot take it any more
     */
    constructor(options) {
        this.#options = options;
        const { enabled, entries, label, focus = "menu" } = options;
        const layer = this.#layer;
        const host = enabled.node;
        this.#host = host;
        this.#before = focusedIn(host);
        this.#isRTL = getComputedStyle(host).direction === "rtl";
        layer.classList.toggle("cv-layer-compact", options.isCompact === true);
        layer.classList.toggle("cv-layer-rtl", this.#isRTL);
        layer.setAttribute("popover", "manual");
        layer.addEventListener("pointerdown", (event) => this.#pressed(event));
        layer.addEventListener("pointermove", (event) => this.#pointerMoved(event));
        for (const type of KEPT_IN) layer.addEventListener(type, (event) => this.#kept(event), { passive: false });
        for (const type of ["wheel", "touchmove"]) layer.addEventListener(type, (event) => this.#scrolled(event), { passive: false });
        host.append(layer);
        layer.showPopover?.();
        const level = this.#addLevel(entries, label);
        const first = level.rows[0];
        // On an iPhone the first entry is the one that is nearest to the message.
        if (options.isCompact && this.#place()) {
            level.panel.append(...[...level.panel.children].reverse());
            level.rows = [...level.panel.children].flatMap((node) => level.rows.filter((row) => (row.group ?? row.node) === node));
        }
        document.addEventListener("keydown", this.#pageKey, true);
        globalThis.addEventListener?.("resize", this.#pageResized);
        globalThis.visualViewport?.addEventListener("resize", this.#pageResized);
        globalThis.addEventListener?.("blur", this.#pageLeft);
        this.#unsubscribe = enabled.subscribe((isEnabled) => { if (!isEnabled) this.close(); });
        if (focus === "first") {
            ignoreHeldKey();
            this.#choose(level, level.rows.indexOf(first));
        }
        if (focus === "menu") level.panel.focus({ preventScroll: true });
    }

    get isOpen() {
        return this.#isOpen;
    }

    /** Closes it with nothing chosen. The keyboard goes back to where it was, if it is in the menu. */
    close() {
        this.#close();
    }

    #close({ isInPress = false } = {}) {
        if (!this.#isOpen) return;
        this.#isOpen = false;
        const { scheduler, onClose } = this.#options;
        for (const key of Object.values(this.#timers)) scheduler.cancel(key);
        document.removeEventListener("keydown", this.#pageKey, true);
        globalThis.removeEventListener?.("resize", this.#pageResized);
        globalThis.visualViewport?.removeEventListener("resize", this.#pageResized);
        globalThis.removeEventListener?.("blur", this.#pageLeft);
        this.#unsubscribe();
        const hadFocus = this.#layer.contains(focusedIn(this.#host));
        if (isInPress) for (const { panel } of this.#levels) panel.remove();
        else this.#layer.remove();
        const isFocusLost = hadFocus && isLostAfterReturn(this.#before, this.#host);
        onClose?.({ isFocusLost });
    }

    // MARK: - The panels

    #addLevel(entries, label, parent) {
        const panel = make("div", "cv-menu");
        panel.setAttribute("role", "menu");
        panel.setAttribute("aria-label", label);
        panel.tabIndex = -1;
        const level = { panel, rows: [], current: -1, parent };
        const isGroup = (entry) => Boolean(entry.entries && entry.isRow && this.#options.isCompact);
        // All titles begin in one column: a row without a check or an icon has the room for it when another one has it.
        const rows = entries.filter((entry) => !isGroup(entry));
        const columns = { check: rows.some(({ isChecked }) => isChecked !== undefined), icon: rows.some((entry) => entry.icon) };
        for (const entry of entries) panel.append(isGroup(entry) ? this.#group(level, entry) : this.#row(level, entry, columns));
        this.#levels.push(level);
        this.#layer.append(panel);
        this.#place();
        return level;
    }

    #row(level, entry, columns) {
        const { title, icon: sign, isDestructive, isChecked, entries } = entry;
        const node = make("button", "cv-menu-row");
        if (columns.check) node.append(make("span", "cv-menu-check", ...(isChecked ? [icon(CHECK)] : [])));
        if (columns.icon) node.append(make("span", "cv-menu-icon", ...(sign ? [sign] : [])));
        node.append(prose("span", "cv-menu-title", title));
        if (entries) {
            node.append(make("span", "cv-menu-chevron", icon(CHEVRON)));
            node.setAttribute("aria-haspopup", "menu");
            node.setAttribute("aria-expanded", "false");
        }
        node.classList.toggle("cv-menu-destructive", isDestructive === true);
        node.setAttribute("role", isChecked === undefined ? "menuitem" : "menuitemradio");
        if (isChecked !== undefined) node.setAttribute("aria-checked", String(isChecked));
        return this.#addRow(level, node, entry);
    }

    #group(level, { title, entries }) {
        const group = make("div", "cv-menu-group");
        group.setAttribute("role", "group");
        group.setAttribute("aria-label", title);
        for (const entry of entries) {
            const node = make("button", "cv-menu-short", prose("span", "cv-menu-title", entry.title));
            node.setAttribute("role", "menuitem");
            group.append(this.#addRow(level, node, entry, group));
        }
        return group;
    }

    #addRow(level, node, entry, group) {
        node.type = "button";
        node.tabIndex = -1;
        level.rows.push({ node, entry, group });
        return node;
    }

    // Returns whether the menu stands above what it is for.
    #place() {
        const bounds = visibleBounds();
        const isRTL = this.#isRTL;
        const { left: x, top: y } = this.#layer.getBoundingClientRect();
        return this.#levels.map(({ panel, parent }, index) => {
            panel.style.maxWidth = `${bounds.right - bounds.left}px`;
            panel.style.maxHeight = `${bounds.bottom - bounds.top}px`;
            const size = { width: panel.offsetWidth, height: panel.offsetHeight };
            const { left, top, isAbove } = index === 0
                ? menuPlace({ anchor: this.#options.anchor, align: this.#options.align, ...size, bounds, isRTL })
                : submenuPlace({
                    parent: this.#levels[index - 1].panel.getBoundingClientRect(), row: parent.node.getBoundingClientRect(), ...size, bounds, isRTL,
                });
            panel.style.left = `${left - x}px`;
            panel.style.top = `${top - y}px`;
            return isAbove;
        })[0];
    }

    // MARK: - The row that is chosen

    // Puts the mark and the keyboard on a row, or on the menu itself with -1.
    #choose(level, index) {
        level.rows[level.current]?.node.classList.remove("cv-menu-current");
        level.current = index;
        const row = level.rows[index];
        if (!row) {
            level.panel.focus({ preventScroll: true });
            return;
        }
        row.node.classList.add("cv-menu-current");
        row.node.focus({ preventScroll: true }); // the page would scroll with it
        const { panel } = level;
        const { offsetTop: top, offsetHeight: height } = row.node;
        if (top < panel.scrollTop) panel.scrollTop = index === 0 ? 0 : top;
        else if (top + height > panel.scrollTop + panel.clientHeight) panel.scrollTop = top + height - panel.clientHeight;
    }

    #openSubmenu(level, index, isByKey = false) {
        const row = level.rows[index];
        this.#closeAbove(level);
        this.#options.scheduler.cancel(this.#timers.rest);
        if (level.current !== index) this.#choose(level, index);
        row.node.setAttribute("aria-expanded", "true");
        const submenu = this.#addLevel(row.entry.entries, row.entry.title, row);
        if (isByKey) this.#choose(submenu, 0);
    }

    // Closes the submenus of this level. The keyboard goes to the row they belong to.
    #closeAbove(level) {
        const depth = this.#levels.indexOf(level);
        if (depth === this.#levels.length - 1) return;
        for (const { panel, parent } of this.#levels.splice(depth + 1).reverse()) {
            parent.node.setAttribute("aria-expanded", "false");
            if (panel.contains(focusedIn(this.#host))) level.rows[level.current].node.focus({ preventScroll: true });
            panel.remove();
        }
    }

    #run({ node, entry }, isInPress = false) {
        // The page can have disabled a fieldset around the chat. The keys and the end of a press do nothing then, as a click does.
        if (node.matches?.(":disabled")) return;
        this.#close({ isInPress });
        entry.run();
    }

    // The row that this element is in: { level, index }, the index -1 between the rows, or undefined beside the menu.
    #found(node) {
        const level = this.#levels.find(({ panel }) => panel.contains(node));
        return level && { level, index: level.rows.findIndex((row) => row.node.contains(node)) };
    }

    // MARK: - The mouse and the finger

    #pressed(event) {
        event.stopPropagation();
        this.#hasPressed = true;
        if (!this.#isOpen || this.#found(event.target)) return;
        // So that the press ends here, also outside of the window.
        this.#layer.setPointerCapture?.(event.pointerId);
        this.#close({ isInPress: true });
    }

    #kept(event) {
        event.stopPropagation();
        const { type } = event;
        const found = this.#isOpen ? this.#found(event.target) : undefined;
        if (type === "pointerup") {
            // Let go over a row, with the button that has opened the menu.
            const { level, index } = found ?? {};
            if (!this.#hasPressed && event.pointerType === "mouse" && level && index >= 0 && level.current === index) {
                this.#hasPressed = true;
                if (level.rows[index].entry.entries) this.#openSubmenu(level, index);
                else this.#run(level.rows[index], true);
            }
            if (!this.#isOpen) this.#pressEnded();
        } else if (type === "pointercancel") {
            if (!this.#isOpen) this.#pressEnded();
        } else if (type === "click") {
            // A screen reader clicks without a press before.
            if (this.#isOpen && !found) this.#close();
            else if (found && found.index >= 0) this.#clicked(found, event);
        } else if (type === "mousedown" || type === "contextmenu" || (type === "touchend" && !found)) {
            // The keyboard stays where it is; the browser has no menu for this one; and a finger that has closed the menu is no
            // click afterwards.
            event.preventDefault();
        }
    }

    // What still belongs to this press has to find the layer.
    #pressEnded() {
        this.#options.scheduler.schedule(this.#timers.layer, END_OF_PRESS, () => this.#layer.remove());
    }

    #clicked({ level, index }, { detail, pointerType }) {
        const row = level.rows[index];
        if (!row.entry.entries) return this.#run(row);
        const isShown = row.node.getAttribute("aria-expanded") === "true";
        if (!isShown) this.#openSubmenu(level, index, detail === 0);
        else if (pointerType === "touch") this.#closeAbove(level); // the mouse has opened it just by being there
    }

    #pointerMoved(event) {
        if (!this.#isOpen) {
            if (event.buttons === 0) this.#layer.remove(); // the end of the press was not told
            return;
        }
        if (event.pointerType === "touch") return;
        const from = this.#pointer;
        const to = { x: event.clientX, y: event.clientY };
        if (from && from.x === to.x && from.y === to.y) return; // the menu has moved, and not the pointer
        this.#pointer = to;
        const { scheduler } = this.#options;
        scheduler.cancel(this.#timers.rest);
        const found = this.#found(event.target);
        const last = this.#levels.at(-1);
        if (from && last.parent && found?.level !== last && isOnTheWay(from, to, last.panel.getBoundingClientRect())) {
            scheduler.schedule(this.#timers.rest, ON_THE_WAY, () => this.#pointAt(found));
        } else {
            this.#pointAt(found);
        }
    }

    #pointAt(found) {
        const last = this.#levels.at(-1);
        if (!found || found.index < 0) { // the row of an open submenu keeps its mark
            if (last.current >= 0) this.#choose(last, -1);
            return;
        }
        const { level, index } = found;
        const row = level.rows[index];
        if (level.current !== index) {
            this.#closeAbove(level);
            this.#choose(level, index);
        } else if (level !== last && last.current >= 0) { // back from the submenu
            this.#choose(last, -1);
        }
        if (row.entry.entries && row.node.getAttribute("aria-expanded") === "false") {
            this.#options.scheduler.schedule(this.#timers.rest, REST, () => this.#openSubmenu(level, index));
        }
    }

    // Only a menu that is too long for the window scrolls.
    #scrolled(event) {
        event.stopPropagation();
        const panel = this.#found(event.target)?.level.panel;
        if (!panel || panel.scrollHeight <= panel.clientHeight) event.preventDefault();
    }

    // MARK: - The keyboard

    #keyPressed(event) {
        const { key } = event;
        if (event.isComposing || event.metaKey || event.ctrlKey || event.altKey || /^F\d+$/.test(key)) return; // of the browser
        event.preventDefault();
        event.stopPropagation(); // nothing around takes the same Escape
        this.#options.scheduler.cancel(this.#timers.rest);
        const level = this.#levels.at(-1);
        const { rows, current, parent } = level;
        const [into, out] = this.#isRTL ? ["ArrowLeft", "ArrowRight"] : ["ArrowRight", "ArrowLeft"];
        const row = rows[current];
        const isSpace = key === " " && this.#letters === "";
        if (key === "ArrowDown") this.#choose(level, (current + 1) % rows.length);
        else if (key === "ArrowUp") this.#choose(level, (Math.max(current, 0) || rows.length) - 1);
        else if (key === "Home" || key === "PageUp") this.#choose(level, 0);
        else if (key === "End" || key === "PageDown") this.#choose(level, rows.length - 1);
        else if ((key === into || key === out) && row?.group) this.#step(level, key === into ? 1 : -1);
        else if (event.repeat) return; // one press, one thing
        else if (key === "Tab" || (key === "Escape" && !parent)) this.close();
        else if (key === "Escape" || (key === out && parent)) this.#closeAbove(this.#levels.at(-2));
        else if (row && (key === "Enter" || isSpace || key === into)) {
            if (row.entry.entries) this.#openSubmenu(level, current, true);
            else if (key !== into) this.#run(row);
        } else if (key.length === 1 && !isSpace) this.#letter(level, key);
        if (!this.#isOpen) ignoreHeldKey();
    }

    // In a group, whose entries stand beside each other.
    #step(level, step) {
        const next = level.rows[level.current + step];
        if (next?.group === level.rows[level.current].group) this.#choose(level, level.current + step);
    }

    // Goes to the next row that begins with the letters typed so far. The same letter again goes on to the one after.
    #letter({ rows, current }, letter) {
        this.#letters += folded(letter);
        this.#options.scheduler.schedule(this.#timers.letters, NEXT_LETTER, () => { this.#letters = ""; });
        const isSame = [...this.#letters].every((one) => one === this.#letters[0]);
        const start = isSame ? this.#letters[0] : this.#letters;
        const first = isSame ? current + 1 : Math.max(current, 0);
        for (let step = 0; step < rows.length; step += 1) {
            const index = (first + step) % rows.length;
            if (folded(rows[index].entry.title).startsWith(start)) return this.#choose(this.#levels.at(-1), index);
        }
    }
}

// Without case and accents.
const folded = (text) => text.normalize("NFD").replace(/\p{M}/gu, "").toLowerCase();

// What can be seen of the window: less than all of it while the user has zoomed in with two fingers, or types on the screen.
function visibleBounds() {
    const { clientWidth, clientHeight } = document.documentElement;
    const { offsetLeft: left, offsetTop: top, width, height } = globalThis.visualViewport
        ?? { offsetLeft: 0, offsetTop: 0, width: clientWidth, height: clientHeight };
    return { left: left + MARGIN, top: top + MARGIN, right: left + width - MARGIN, bottom: top + height - MARGIN };
}
