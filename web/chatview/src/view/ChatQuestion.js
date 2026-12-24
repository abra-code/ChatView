// Asks before something that cannot be undone: "Delete this message?". On a Mac the alert, on an iPhone the small
// card, which a tap beside it cancels. That one shows no Cancel, but a screen reader finds it, and it is seen as soon as somebody
// presses a key.
//
// NOTHING HAPPENS BY ACCIDENT. The keyboard is on Cancel, so Return and Space cancel, as does Escape. A key that is still held
// from the menu before does nothing, and nor does a second click or tap that was meant for the menu.

import { chatButton } from "./ChatButton.js";
import { ignoreHeldKey } from "./ChatHeldKey.js";
import { make } from "./ChatParts.js";

const SETTLING = 350; // milliseconds: a double click that began on the menu is over

let lastNumber = 0;

export class ChatQuestion {
    #dialog;
    #buttons;
    #root;
    #before;
    #onClose;
    #isPressOnBackdrop = false;

    /**
     * Asks at once. `action` is the word on the button that does it, such as "Delete". `onAction` is called when it is
     * chosen, after the question is gone. `onClose` is called when it is gone, whatever the answer. `host` is an element of
     * the chat, in the page.
     */
    constructor({ host, title, action, isCompact, scheduler, onAction, onClose }) {
        this.#onClose = onClose;
        // What has the keyboard, as the chat sees it: in a shadow root the document only knows the element around it.
        this.#root = host.getRootNode?.() ?? document;
        this.#before = this.#root.activeElement ?? document.activeElement; // the second is outside of the shadow root
        const heading = make("h2", "cv-question-title", title);
        heading.id = `cv-question-${lastNumber += 1}`;
        const shownAt = scheduler.elapsed();
        const isSettled = () => scheduler.elapsed() - shownAt >= SETTLING;
        const go = chatButton(action, "destructive", () => {
            if (!isSettled()) return;
            this.close();
            onAction();
        });
        // A click of the keyboard or of a screen reader has no detail.
        const cancel = chatButton("Cancel", "bordered", ({ detail }) => { if (!detail || isSettled()) this.close(); });
        // Safari goes to a button with Tab only when it has an index.
        for (const button of [go, cancel]) {
            button.tabIndex = 0;
            // Chrome gives a button the keyboard when it is pressed: the press that was meant for the menu would take it
            // away from Cancel, and a Return afterwards would delete.
            button.addEventListener("mousedown", (event) => { if (!isSettled()) event.preventDefault(); });
        }
        this.#buttons = isCompact ? [go, cancel] : [cancel, go];
        const buttons = make("div", "cv-question-buttons", ...this.#buttons);
        const dialog = make("dialog", "cv-question", heading, buttons);
        this.#dialog = dialog;
        dialog.setAttribute("role", "alertdialog");
        dialog.setAttribute("aria-labelledby", heading.id);
        dialog.addEventListener("keydown", (event) => this.#keyPressed(event));
        // On an iPhone a tap beside the card cancels; an alert of a Mac stays.
        if (isCompact) {
            // The dialog is the target of a press on its own padding too: only one outside of its box is beside it.
            dialog.addEventListener("pointerdown", ({ target, clientX: x, clientY: y }) => {
                const { left, top, right, bottom } = dialog.getBoundingClientRect();
                this.#isPressOnBackdrop = target === dialog && (x < left || x > right || y < top || y > bottom);
            });
            dialog.addEventListener("click", ({ target }) => { if (target === dialog && this.#isPressOnBackdrop && isSettled()) this.close(); });
        }
        dialog.addEventListener("close", () => this.close()); // the browser closes it too, for example with Back on Android
        host.append(dialog);
        dialog.showModal();
        ignoreHeldKey();
        cancel.focus({ preventScroll: true });
    }

    /** Takes the question back. It is as if Cancel was chosen. */
    close() {
        const dialog = this.#dialog;
        if (!dialog) return;
        this.#dialog = undefined;
        const hadFocus = dialog.contains(this.#root.activeElement);
        dialog.close();
        dialog.remove();
        if (hadFocus && this.#before?.isConnected) this.#before.focus({ preventScroll: true });
        this.#onClose?.();
    }

    // The question is inside the chat, whose own keys are not for now: the find bar would open, or close, behind it.
    #keyPressed(event) {
        event.stopPropagation();
        this.#dialog?.classList.add("cv-question-keys");
        // With Tab alone the browser would leave the question, for its own controls or for nothing at all.
        if (event.key === "Tab" && !event.metaKey && !event.ctrlKey && !event.altKey) {
            event.preventDefault();
            const [first, second] = this.#buttons;
            (this.#root.activeElement === first ? second : first).focus({ preventScroll: true });
        }
        if (event.key === "Escape") {
            event.preventDefault();
            this.close();
            ignoreHeldKey();
        }
    }
}
