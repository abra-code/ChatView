// The composer of a chat: the field for the user's message with Send, or Stop while an answer is on its way, before it the
// button for a file if the host has one, and above it a line that says when there is no connection, and a bar that says what
// the text answers or edits. As ChatView draws it on Apple.
//
// The field grows with its text up to eight lines and then scrolls. A hidden copy of the text gives it its height, as in
// ChatView.swift: to measure the field itself it would have to be made small first, and the transcript above, which gets
// that room for a moment, would lose its place.

import { ChatCommandMenu } from "./ChatCommandMenu.js";
import { focusedIn } from "./ChatFocus.js";
import { icon, make } from "./ChatParts.js";
import { ChatComposerBar } from "./ChatReply.js";

const BANNERS = { connecting: "Connecting...", reconnecting: "Reconnecting...", offline: "Offline" };

// A disc with the sign cut out of it.
const DISC = "M12 0a12 12 0 1 0 0 24a12 12 0 1 0 0-24Z";
const ARROW = "M12 5 17.6 10.6 16.4 11.8 12.85 8.25V18.6H11.15V8.25L7.6 11.8 6.4 10.6Z";
const SQUARE = "M8.7 7.7H15.3Q16.3 7.7 16.3 8.7V15.3Q16.3 16.3 15.3 16.3H8.7Q7.7 16.3 7.7 15.3V8.7Q7.7 7.7 8.7 7.7Z";
const PAPERCLIP = "M20 11.2l-8.4 8.4a5 5 0 0 1-7.1-7.1l8.8-8.8a3.4 3.4 0 0 1 4.8 4.8l-8.7 8.7a1.7 1.7 0 0 1-2.4-2.4l7.9-7.9";

// Stop gets the keyboard while the user may be typing. The space or Return of the next word must not stop the answer, so
// it takes no key before there was a pause this long, in milliseconds.
const TYPING_PAUSE = 1_000;

// A touch screen has a Return key that goes to the next line, and the button sends, as on iOS.
const isTouchScreen = () => globalThis.matchMedia?.("(pointer: coarse)").matches === true;

export class ChatComposerView {
    #store;
    #enabled;
    #field;
    #copy = make("div", "cv-copy");
    #banner = make("div", "cv-banner");
    #send = button("cv-send", "Send", `${DISC}${ARROW}`, () => this.#submit());
    #stop = button("cv-stop", "Stop", `${DISC}${SQUARE}`, (event) => {
        const isByKey = event.detail === 0;
        if (!isByKey || this.#store.scheduler.elapsed() >= this.#stopTakesKeysAt) this.#store.stop();
    });
    #attach = button("cv-attach", "Attach", PAPERCLIP, () => this.#store.askToAttach());
    #stopTakesKeysAt = 0;
    #hadFocus = false; // when it was disabled
    #isComposing = false; // with an input method
    #bar;
    #draft; // what was in the field before the message that is edited; undefined while none is
    #commands = new ChatCommandMenu((name) => {
        // The input method would put what it has over the command.
        if (this.#isComposing) return;
        this.#setText(`/${name} `);
        this.#field.focus();
    });

    /** `enabled` is that of ChatEnabled.js. */
    constructor(store, { enabled }) {
        this.#store = store;
        this.#enabled = enabled;
        this.#bar = new ChatComposerBar(store, (isByUser) => {
            this.#leaveEditing();
            if (isByUser) this.takeFocus();
        });
        const { placeholder, submitOn } = store.configuration;
        const field = document.createElement("textarea");
        this.#field = field;
        field.className = "cv-field";
        field.rows = 1;
        field.placeholder = placeholder;
        field.dir = "auto";
        field.setAttribute("aria-label", placeholder.trim() || "Message");
        field.addEventListener("input", () => this.#typed());
        field.addEventListener("blur", () => store.people.userStoppedTyping());
        field.addEventListener("compositionstart", () => { this.#isComposing = true; });
        field.addEventListener("compositionend", () => {
            this.#isComposing = false;
            this.#update();
        });
        field.addEventListener("keydown", (event) => {
            if (!isSending(event, submitOn)) return;
            event.preventDefault();
            // Command and Return are the shortcut of the button, which is not there during an answer. Return is the field's.
            if (submitOn !== "modifier-return" || this.#stop.hidden) this.#submit();
        });
        this.#stop.addEventListener("keydown", () => {
            if (store.scheduler.elapsed() < this.#stopTakesKeysAt) this.#waitForPause();
        });
        this.#copy.setAttribute("aria-hidden", "true");
        this.#banner.setAttribute("role", "status");
        const isTall = submitOn === "modifier-return";
        const grow = make("div", `cv-grow${isTall ? " cv-grow-tall" : ""}`, this.#copy, field);
        const entry = make("div", "cv-entry", ...(store.configuration.attachEnabled ? [this.#attach] : []), grow, this.#stop, this.#send);
        this.node = make("div", "cv-composer", this.#banner, this.#bar.node, entry);
        enabled.subscribe(() => this.#update());
        store.subscribe(({ kind }) => {
            if (kind === "status") this.#update();
        });
        this.#setText("");
    }

    /** The menu of slash commands, which goes above it. */
    get commandMenu() {
        return this.#commands.node;
    }

    /** The next message answers this item. */
    reply(id) {
        this.#leaveEditing();
        this.#bar.reply(id);
        this.takeFocus();
    }

    /** The field has the text of this message, and Send changes it. */
    edit(id) {
        const text = this.#store.people.textToEdit(id);
        if (text === undefined) return; // gone, and the menu it was chosen in goes a moment later
        this.#draft ??= this.#field.value;
        this.#setText(text);
        this.#bar.edit(id);
        this.#field.setSelectionRange?.(text.length, text.length);
        this.takeFocus();
    }

    // The user goes on with what they were writing before.
    #leaveEditing() {
        if (this.#draft === undefined) return;
        const draft = this.#draft;
        this.#draft = undefined;
        this.#setText(draft);
        queueMicrotask(() => this.#store.people.userStoppedTyping()); // not from within a change of the store
    }

    /** Command or Control with a period stops the answer, wherever in the chat the keyboard is. Swift has Command only. */
    handleKey(event) {
        if (event.key !== "." || !(event.metaKey || event.ctrlKey) || isComposing(event) || this.#stop.hidden || this.#stop.disabled) return;
        event.preventDefault();
        if (!event.repeat) this.#store.stop();
    }

    /** The keyboard comes back to the field when it is no longer disabled: it was in something that is gone. */
    expectFocus() {
        this.#hadFocus = true;
    }

    /** The same for something that is gone while the field may well take text. */
    takeFocus() {
        const control = [this.#field, this.#stop].find((one) => !one.hidden && !one.disabled);
        if (control === this.#stop) this.#waitForPause();
        if (control) control.focus();
        if (control !== this.#field) this.expectFocus();
    }

    #waitForPause() {
        this.#stopTakesKeysAt = this.#store.scheduler.elapsed() + TYPING_PAUSE;
    }

    #typed() {
        this.#textChanged();
        if (this.#field.value === "") this.#store.people.userStoppedTyping();
        else this.#store.people.userTyped();
    }

    #submit() {
        const text = this.#field.value.trim();
        if (text === "" || this.#field.disabled) return;
        const { people } = this.#store;
        const { answeredID, editedID } = this.#bar;
        this.#bar.end();
        if (editedID !== undefined) {
            this.#leaveEditing();
            // The same text again would only be marked as edited.
            if (text !== people.textToEdit(editedID)?.trim()) people.editMessage(editedID, text);
            return;
        }
        this.#setText("");
        people.userStoppedTyping();
        this.#store.send(text, answeredID);
    }

    #setText(text) {
        this.#field.value = text;
        this.#textChanged();
    }

    #textChanged() {
        // The space gives a last line that is empty its height.
        this.#copy.textContent = `${this.#field.value} `;
        this.#update();
    }

    /** What the store and the text say about each part. */
    #update() {
        const { status, people, configuration } = this.#store;
        const isOff = !this.#enabled.isEnabled || !configuration.inputEnabled || !status.isConfigured || !people.isConnectionReady;
        const isPaused = isOff || status.pendingPermissions.length > 0;
        const isAnswering = status.isStreaming || status.awaitingReply;
        const focused = focusedIn(this.node);

        // It is there without a text too: a screen reader tells of a change in what it knows, and only of a change.
        const banner = people.isConnectionReady ? "" : BANNERS[status.connectionState];
        if (this.#banner.textContent !== banner) this.#banner.textContent = banner;
        this.#stop.hidden = !isAnswering;
        this.#stop.disabled = isOff; // it stays live while a permission waits
        this.#send.hidden = isAnswering;
        this.#attach.disabled = isPaused;
        this.#send.disabled = isPaused || this.#field.value.trim() === "";
        if (this.#field.disabled !== isPaused) {
            if (isPaused) this.#hadFocus = [this.#field, this.#attach].includes(focused);
            this.#field.disabled = isPaused;
            if (isPaused && this.#hadFocus && !this.#stop.hidden && !this.#stop.disabled) {
                // The keyboard stays in the chat, for Command and a period.
                this.#waitForPause();
                this.#stop.focus();
            }
            // Back to what the user was writing, unless they have gone on to something else.
            if (!isPaused && this.#hadFocus && (!focused || [document.body, this.#field, this.#attach, this.#stop].includes(focused))) this.#field.focus();
        }
        // A field that takes no text takes no command, and neither does a message that is edited. What an input method has put
        // into it so far is no text of the user's yet, and the list keeps still meanwhile. A field that is disabled need not
        // hear of its end.
        if (isPaused) this.#isComposing = false;
        if (!this.#isComposing) this.#commands.update(isPaused || this.#draft !== undefined ? "" : this.#field.value, status.availableCommands);
        // The keyboard was on a button that has gone.
        const isGone = (control) => control === focused && (control.hidden || control.disabled);
        if ((isGone(this.#stop) || isGone(this.#send)) && !isPaused) this.#field.focus();
    }
}

/** Whether this key sends the message. Return that ends the composition of an input method is its own, and never does. */
function isSending(event, submitOn) {
    if (event.key !== "Enter" || isComposing(event) || event.shiftKey || event.altKey) return false;
    return event.metaKey || event.ctrlKey || (submitOn !== "modifier-return" && !isTouchScreen());
}

// Safari sends the key that ends a composition after it, with the key code 229.
const isComposing = (event) => event.isComposing || event.keyCode === 229;

function button(className, title, path, action) {
    const node = make("button", `cv-composer-button ${className}`, icon(path));
    node.type = "button";
    node.title = title;
    node.setAttribute("aria-label", title);
    // The field keeps the focus, and a phone its keyboard.
    node.addEventListener("mousedown", (event) => event.preventDefault());
    node.addEventListener("click", action);
    return node;
}
