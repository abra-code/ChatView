// The menu of a message, picture or file in a chat between people: React, Reply, Edit, Copy and Delete, as far as they are
// possible. As the context menu of ChatView on Apple: React is a submenu on a desktop, and a row of its own on a phone.
//
// It opens with a right click, with a long press on a touch screen, and with the keyboard.
//
// ONE ITEM IS REACHED WITH TAB, the last one at first, and the arrow keys go to the others: a conversation can have thousands.
// The keyboard is on a handle that lies over the item and goes from one to the next. It is a button for a screen reader, which
// opens the menu, as Return does. The quote and the reactions of an item are in the order of Tab only with the handle there.
//
// THE MENU OF THE BROWSER STAYS for a link and for a text that is selected, with a mouse: only that one can copy the address
// of a link or a part of a message.

import { itemID } from "../ChatModel.js";
import { ChatMenu } from "./ChatMenu.js";
import { focusedIn } from "./ChatFocus.js";
import { icon, make } from "./ChatParts.js";
import { ChatQuestion } from "./ChatQuestion.js";
import { PENCIL, REPLY } from "./ChatReply.js";

const QUICK_REACTIONS = ["\u{1F44D}", "\u2764\uFE0F", "\u{1F602}", "\u{1F62E}", "\u{1F622}", "\u{1F64F}"];
const HOLD = "view.hold";
const LONG_PRESS = 500; // milliseconds, as on an iPhone
const FINGER_ROOM = 10; // points a finger may move meanwhile

const SMILEY = "M12 3a9 9 0 1 0 0 18a9 9 0 1 0 0-18M8 14c1 1.8 2.3 2.5 4 2.5s3-.7 4-2.5M9 9.5v.5M15 9.5v.5";
const SHEETS = "M8.5 8.5h11v12h-11ZM15.5 8.5v-5h-11v12h4";
const BIN = "M4.5 6.5h15M9.5 6.5v-3h5v3M6.5 6.5l1 14h9l1-14M10.5 10v7M13.5 10v7";

export class ChatItemMenu {
    #store;
    #list;
    #targets;
    #reply;
    #edit;
    #onFocusLost;
    #ctx;
    #open;     // { id, key, isFromStop, menu }
    #question; // { id, isFromStop, dialog }: whether to delete the message
    #stop;     // the box that Tab comes to, with
    #handle = make("div", "cv-handle");
    #followed; // the new id of the item with the keyboard, whose box can go for that of the server's copy
    #hold;     // { isOpen, hasLeft, unwatch } while a finger is on an item
    #hadSelection = false;

    /**
     * For the items in `list`. `targets()` are those with a box, in their order: `[{ box, item, isOwn, label }]`. `reply(id)` and
     * `edit(id)` begin one. `onFocusLost()` is called when a menu or a question has closed and what had the keyboard before is
     * gone, or when the handle goes while it has the keyboard. `ctx` is as for ChatRows.
     */
    constructor(store, { list, targets, reply, edit, onFocusLost, ctx }) {
        this.#store = store;
        this.#list = list;
        this.#targets = targets;
        this.#reply = reply;
        this.#edit = edit;
        this.#onFocusLost = onFocusLost;
        this.#ctx = ctx;
        ctx.enabled.subscribe(() => this.update());
        list.addEventListener("mousedown", (event) => { this.#hadSelection = isInSelection(event.target); });
        list.addEventListener("contextmenu", (event) => this.#clicked(event));
        list.addEventListener("keydown", (event) => this.#keyPressed(event));
        // A click can put the keyboard on a reaction of another item. Tab goes on from there.
        list.addEventListener("focusin", ({ target }) => { if (isPartOfTab(target)) this.#setStop(this.#targetAt(target)); });
        this.#handle.tabIndex = 0;
        this.#handle.addEventListener("click", () => { // of a screen reader
            const target = this.#targetAt(this.#handle);
            if (target) this.#show(target, { isByKey: true });
        });
        list.addEventListener("touchstart", (event) => this.#touched(event), { passive: true });
        list.addEventListener("touchmove", (event) => {
            if (this.#hold && !this.#hold.isOpen && this.#hold.hasLeft(event)) this.#endHold();
        }, { passive: true });
        list.addEventListener("touchcancel", () => this.#endHold(), { passive: true });
        list.addEventListener("touchend", (event) => {
            // Or the link or button under the finger is clicked as well.
            if (this.#hold?.isOpen && event.cancelable !== false) event.preventDefault();
            this.#endHold();
        });
    }

    /** After each change of the items, or of what the user can do with them. */
    update() {
        const targets = this.#targets();
        const isPossible = (id, title) => targets.some((target) => itemID(target.item) === id
            && this.#entries(target).some((entry) => title === undefined || entry.title === title));
        if (this.#open) {
            const target = targets.find(({ item }) => itemID(item) === this.#open.id);
            if (!target || keyOf(this.#entries(target)) !== this.#open.key) this.#open.menu.close();
        }
        if (this.#question && !isPossible(this.#question.id, "Delete")) this.#question.dialog.close();
        // On a touch screen a long press would select a text, or show the menu of a link.
        const { canReact, canReply, canEdit, canDelete, canCopy } = this.#possibilities();
        this.#list.classList.toggle("cv-menu-messages", canReact || canReply || canEdit || canDelete || canCopy);
        this.#list.classList.toggle("cv-menu-files", canReact || canReply);

        // It stays while the keyboard is there, or in what was opened from there.
        const followed = this.#followed;
        this.#followed = undefined;
        const focused = focusedIn(this.#list);
        // The keyboard went to the list around when the box went (ChatTranscriptView.js), or to the page.
        const hasFocus = this.#stop?.contains(focused) === true
            || (followed !== undefined && (!focused || focused === document.body || focused.contains?.(this.#list) === true));
        const held = [this.#open, this.#question].find((one) => one?.isFromStop);
        const isHeld = ({ box, item }) => (held ? itemID(item) === held.id
            : followed !== undefined ? itemID(item) === followed : hasFocus && box === this.#stop);
        const stop = targets.find((target) => isHeld(target) && this.#isReachable(target))
            ?? targets.findLast((target) => this.#isReachable(target));
        this.#setStop(stop, hasFocus && stop?.box !== this.#stop); // a message that is deleted has no menu
        // No item is reached any more, as in a chat that has become disabled: the handle has gone with the keyboard.
        if (hasFocus && !stop) this.#onFocusLost();
    }

    /** The message with the id `from` has the id `to` from now on: what is open for it stays open. */
    renamed(from, to) {
        for (const one of [this.#open, this.#question]) if (one?.id === from) one.id = to;
        if (this.#stop?.contains(focusedIn(this.#list)) !== true) return;
        const reached = this.#targets().find(({ box }) => box === this.#stop);
        if (reached && itemID(reached.item) === from) this.#followed = to;
    }

    /** The chat leaves the page. */
    close() {
        this.#open?.menu.close();
        this.#question?.dialog.close();
        this.#endHold();
    }

    // MARK: - What there is to do

    #possibilities() {
        const { people, configuration } = this.#store;
        const isOff = !this.#ctx.enabled.isEnabled;
        const isActive = !isOff && !configuration.readOnly;
        return {
            canReact: isActive && people.canReact,
            canReply: isActive && configuration.inputEnabled && people.canReply,
            canEdit: isActive && configuration.inputEnabled && people.canEdit,
            canDelete: isActive && people.canDelete,
            canCopy: !isOff && typeof navigator.clipboard?.writeText === "function", // not in a page over plain http
        };
    }

    // Each is told the id when it is chosen, which can be another one by then.
    #entries({ item, isOwn }) {
        const { message } = item;
        if (message?.deleted) return [];
        const { canReact, canReply, canEdit, canDelete, canCopy } = this.#possibilities();
        const entries = [];
        if (canReact) entries.push({ title: "React", sign: SMILEY, react: (id, emoji) => this.#store.people.toggleReaction(id, emoji) });
        if (canReply) entries.push({ title: "Reply", sign: REPLY, run: (id) => this.#reply(id) });
        if (message && isOwn && canEdit) entries.push({ title: "Edit", sign: PENCIL, run: (id) => this.#edit(id) });
        if (message && message.text !== "" && canCopy) entries.push({ title: "Copy", sign: SHEETS, run: (id) => this.#copy(id) });
        if (message && isOwn && canDelete) {
            entries.push({ title: "Delete", sign: BIN, isDestructive: true, run: (id, isFromStop) => this.#askToDelete(id, isFromStop) });
        }
        return entries;
    }

    // One can have a quote where no menu is possible.
    #isReachable(target) {
        const { message } = target.item;
        return this.#entries(target).length > 0 || (message?.replyTo !== undefined && !message.deleted && this.#ctx.enabled.isEnabled);
    }

    // The text as it is by then: an answer can still arrive.
    #copy(id) {
        const text = this.#store.items.find((item) => itemID(item) === id)?.message?.text;
        if (text === undefined) return;
        navigator.clipboard.writeText(text).catch((error) => this.#ctx.logger.log(`Chat: the message was not copied (${error?.name})`, "warning"));
    }

    #askToDelete(id, isFromStop) {
        const question = { id, isFromStop };
        this.#question = question;
        question.dialog = new ChatQuestion({
            enabled: this.#ctx.enabled, title: "Delete this message?", action: "Delete", isCompact: this.#ctx.sizeClass.isCompact,
            scheduler: this.#store.scheduler,
            onAction: () => this.#store.people.deleteMessage(question.id),
            onClose: ({ isFocusLost }) => {
                if (this.#question === question) this.#question = undefined;
                if (isFocusLost) this.#onFocusLost();
            },
        });
    }

    // MARK: - The menu

    // Whether there is one now. `at` is the place of a click, and `isByKey` puts the keyboard on the first entry.
    #show(target, { at, isByKey = false, isByTouch = false } = {}) {
        const entries = this.#entries(target);
        if (entries.length === 0) return false;
        this.#open?.menu.close();
        const { enabled, sizeClass } = this.#ctx;
        const { isCompact } = sizeClass;
        // A click has a place. For a finger, the keyboard and a phone the menu stands at the whole box, on its side.
        const point = isCompact || isByTouch ? undefined : at;
        const open = { id: itemID(target.item), key: keyOf(entries), isFromStop: focusedIn(this.#list) === this.#handle };
        this.#open = open;
        open.menu = new ChatMenu({
            enabled,
            label: "Actions",
            entries: entries.map((entry) => menuEntry(entry, open)),
            anchor: point ? { left: point.x, top: point.y, right: point.x, bottom: point.y } : target.box.getBoundingClientRect(),
            align: !point && target.isOwn ? "end" : "start",
            isCompact,
            focus: isByKey ? "first" : isByTouch ? "none" : "menu",
            scheduler: this.#store.scheduler,
            onClose: ({ isFocusLost }) => {
                if (this.#open === open) this.#open = undefined;
                if (isFocusLost) this.#onFocusLost();
            },
        });
        return true;
    }

    // MARK: - Ways to it

    #targetAt(node) {
        return this.#targets().find(({ box }) => box.contains(node));
    }

    #clicked(event) {
        const isByTouch = this.#hold !== undefined;
        if (this.#hold?.isOpen) { // the browser tells of a long press too
            event.preventDefault();
            return;
        }
        if (!isByTouch && (this.#hadSelection || event.target.closest?.("a"))) return;
        const target = this.#targetAt(event.target);
        if (!target || !this.#show(target, { at: { x: event.clientX, y: event.clientY }, isByTouch })) return;
        event.preventDefault();
        if (this.#hold) this.#hold.isOpen = true;
        // On a Mac the browser has selected the word under the pointer just now.
        else globalThis.getSelection?.()?.removeAllRanges();
    }

    #touched(event) {
        const { target: node, touches } = event;
        this.#endHold();
        if (touches?.length > 1) return;
        const hold = { isOpen: false, hasLeft: leaves(event) };
        hold.unwatch = onSecondFinger(() => { if (!hold.isOpen) this.#endHold(); });
        this.#hold = hold;
        this.#store.scheduler.schedule(HOLD, LONG_PRESS, () => {
            if (hold.isOpen) return; // the browser has told of it already
            const target = this.#targetAt(node);
            hold.isOpen = target !== undefined && this.#show(target, { isByTouch: true });
        });
    }

    #endHold() {
        this.#hold?.unwatch();
        this.#hold = undefined;
        this.#store.scheduler.cancel(HOLD);
    }

    #keyPressed(event) {
        if (event.target !== this.#handle || event.metaKey || event.ctrlKey || event.altKey) return;
        const targets = this.#targets().filter((target) => this.#isReachable(target));
        const index = targets.findIndex(({ box }) => box === this.#stop);
        if (index < 0) return;
        const step = { ArrowUp: -1, ArrowDown: 1 }[event.key];
        if (step !== undefined && !event.shiftKey) {
            const next = targets[index + step];
            if (!next) return; // the view scrolls on
            this.#setStop(next, true);
        } else if (["Enter", " ", "ContextMenu"].includes(event.key) || (event.key === "F10" && event.shiftKey)) {
            if (!this.#show(targets[index], { isByKey: true })) return;
        } else {
            return;
        }
        event.preventDefault();
    }

    #setStop(target, takesFocus = false) {
        const handle = this.#handle;
        if (this.#stop && this.#stop !== target?.box) setTabs(this.#stop, -1);
        this.#stop = target?.box;
        if (!target) return handle.remove();
        const { box, item, label } = target;
        if (handle.parentNode !== box) box.insertBefore(handle, box.children[0]);
        setTabs(box, 0);
        const hasMenu = this.#entries(target).length > 0;
        handle.setAttribute("role", hasMenu ? "button" : "group");
        if (hasMenu) handle.setAttribute("aria-haspopup", "menu");
        else handle.removeAttribute("aria-haspopup");
        handle.setAttribute("aria-label", [label, this.#store.people.replyReference(itemID(item))?.excerpt].filter(Boolean).join(": "));
        if (!takesFocus) return;
        handle.focus({ preventScroll: true });
        handle.scrollIntoView({ block: "nearest" });
    }
}

// What of an item comes after the handle with Tab. A link or the button of a file is there always.
const TAB_CLASSES = ["cv-quote", "cv-reaction"];
const isPartOfTab = (node) => TAB_CLASSES.some((name) => node.classList?.contains(name));

function setTabs(box, tabIndex) {
    for (const node of box.querySelectorAll(TAB_CLASSES.map((name) => `.${name}`).join(", "))) node.tabIndex = tabIndex;
}

const keyOf = (entries) => entries.map(({ title }) => title).join();

function isInSelection(node) {
    const selection = globalThis.getSelection?.();
    return Boolean(selection) && !selection.isCollapsed && selection.containsNode(node, true);
}

// What ChatMenu.js takes for an entry. The id is that of the item when it is chosen.
function menuEntry({ title, sign, isDestructive, run, react }, open) {
    const entry = { title, icon: icon(sign), isDestructive };
    if (!react) return { ...entry, run: () => run(open.id, open.isFromStop) };
    return { ...entry, isRow: true, entries: QUICK_REACTIONS.map((emoji) => ({ title: emoji, run: () => react(open.id, emoji) })) };
}

// A function that says of a later event whether the finger has gone away from where it is now, or another one has come.
function leaves({ touches: [start] = [] }) {
    return ({ touches: [touch, second] = [] }) => second !== undefined || (start !== undefined && touch !== undefined
        && Math.hypot(touch.clientX - start.clientX, touch.clientY - start.clientY) > FINGER_ROOM);
}

// Two fingers make the page larger, wherever the second one is. Returns what ends this.
function onSecondFinger(action) {
    const options = { capture: true, passive: true };
    const fingerDown = (event) => { if (event.touches?.length > 1) action(); };
    document.addEventListener("touchstart", fingerDown, options);
    return () => document.removeEventListener("touchstart", fingerDown, options);
}
