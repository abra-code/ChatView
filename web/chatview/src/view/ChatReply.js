// Replies and editing in a chat between people: the bar above the composer that says what the text is for, when it is no new
// message, and the quote of the original in the bubble of a reply. As ChatView draws them on Apple. Names and excerpts are
// texts from somebody else.

import { itemID } from "../ChatModel.js";
import { icon, make, prose } from "./ChatParts.js";

export const REPLY = "M10 5 4 11l6 6v-3.8c4.6 0 7.6 1.3 10 4.8c-.6-5.2-3.6-8.7-10-9.2Z";
export const PENCIL = "M4.5 19.5l1-4L16.5 4.5l3 3L8.5 18.5ZM14 7l3 3";
const CROSS = "M12 3a9 9 0 1 0 0 18a9 9 0 1 0 0-18M9 9l6 6M15 9l-6 6";

const REPLYING = { sign: icon.bind(undefined, REPLY), cancel: "Cancel reply" };
const EDITING = { sign: icon.bind(undefined, PENCIL), cancel: "Cancel editing" };

export class ChatComposerBar {
    #store;
    #onEnd;
    #id;
    #task; // REPLYING or EDITING
    #name = make("bdi", ""); // which can run the other way
    #shown = "Replying";
    #title = prose("div", "cv-replying-title", "Replying");
    #excerpt = prose("div", "cv-replying-excerpt", "");
    #cancel = make("button", "cv-replying-cancel", icon(CROSS));
    #sign = make("span", "cv-replying-sign");
    #content = make("div", "cv-replying-content", this.#sign, make("div", "cv-replying-text", this.#title, this.#excerpt), this.#cancel);

    /** `onEnd(isByUser)` is called when the user has given it up, and when the message can no longer be answered or edited. */
    constructor(store, onEnd) {
        this.#store = store;
        this.#onEnd = onEnd;
        // It is there while it is empty too: a screen reader tells of a change in what it knows.
        this.node = make("div", "cv-replying");
        this.node.setAttribute("role", "status");
        this.#cancel.type = "button";
        this.#cancel.addEventListener("mousedown", (event) => event.preventDefault()); // the field keeps the keyboard
        this.#cancel.addEventListener("click", () => {
            this.end();
            onEnd(true);
        });
        store.subscribe(({ kind, from, to }) => {
            if (this.#id === undefined) return;
            // A message that was just sent gets another id from the server.
            if (kind === "renamed") this.#id = this.#id === from ? to : this.#id;
            else if (kind === "replaced") this.#lose();
            else this.#show();
        });
    }

    /** The id of the item that the next message answers. */
    get answeredID() {
        return this.#task === REPLYING ? this.#id : undefined;
    }

    /** The id of the message that is edited. */
    get editedID() {
        return this.#task === EDITING ? this.#id : undefined;
    }

    reply(id) {
        this.#begin(id, REPLYING);
    }

    edit(id) {
        this.#begin(id, EDITING);
    }

    #begin(id, task) {
        this.#id = id;
        this.#task = task;
        this.#sign.replaceChildren(task.sign());
        this.#cancel.title = task.cancel;
        this.#cancel.setAttribute("aria-label", task.cancel);
        this.#show();
    }

    end() {
        this.#id = this.#task = undefined;
        this.node.replaceChildren();
    }

    #lose() {
        this.end();
        this.#onEnd(false);
    }

    // The message can be deleted meanwhile, and another transport may know no replies.
    #show() {
        const { items, people } = this.#store;
        const original = items.find((item) => itemID(item) === this.#id);
        const isEditing = this.#task === EDITING;
        const isPossible = (isEditing ? people.canEdit : people.canReply) && original?.message?.deleted !== true;
        const quote = isPossible ? people.replyReference(this.#id) : undefined;
        if (!quote) return this.#lose();
        const name = (!isEditing && quote.senderName) || "";
        const title = isEditing ? "Editing message" : name === "" ? "Replying" : "Replying to ";
        // Only what is another text now, or a screen reader would tell all of it again.
        if (this.#shown !== title + name) {
            this.#shown = title + name;
            this.#name.textContent = name;
            this.#title.replaceChildren(document.createTextNode(title), ...(name === "" ? [] : [this.#name]));
        }
        const excerpt = isEditing ? "" : quote.excerpt;
        if (this.#excerpt.textContent !== excerpt) this.#excerpt.textContent = excerpt;
        if (this.#content.parentNode !== this.node) this.node.append(this.#content);
    }
}

/** The quote above the text of a reply: a button that calls `jump()`. */
export function replyQuote({ excerpt, senderName }, jump) {
    const node = make("button", "cv-quote", ...(senderName ? [prose("span", "cv-quote-sender", senderName)] : []),
        prose("span", "cv-quote-excerpt", excerpt));
    node.type = "button";
    node.tabIndex = -1; // until Tab comes to its message (ChatItemMenu.js)
    node.setAttribute("aria-label", `In reply to ${[senderName, excerpt].filter(Boolean).join(": ")}`);
    node.addEventListener("click", () => jump());
    return node;
}
