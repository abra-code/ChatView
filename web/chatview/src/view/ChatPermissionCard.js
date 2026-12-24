// The question of an agent that waits for a permission, between the transcript and the composer: the oldest request, with
// a button for each option the agent offers, as ChatView draws it on Apple.
//
// The question and the names of the options are the agent's words, so the card is made not to be answered by accident or
// without knowing what it is about:
//   - It says so when what would be allowed is not all to be seen: cut, folded, scrolled away, or not there at all.
//   - The keyboard never comes to an option by itself, also not from one that has been answered to the next request.
//   - The options do nothing in the first moment, nor when the call has just changed. A double click would allow the next
//     request too, and one meant for something else would land on a card that has just come in under the pointer.

import { visibleText } from "../ChatText.js";
import { chatButton } from "./ChatButton.js";
import { focusedIn } from "./ChatFocus.js";
import { icon, make, prose } from "./ChatParts.js";

const SETTLING = 600; // milliseconds

const SHIELD = "M12 2l8 3v7c0 5-4 8-8 10c-4-2-8-5-8-10V5ZM9 11h6v5H9ZM10 11V9.5a2 2 0 0 1 4 0V11";
// What an option does, for a pointer that rests on it: its name may say something else.
const KINDS = {
    allow_once: "Allows it this time",
    allow_always: "Allows it always",
    reject_once: "Rejects it this time",
    reject_always: "Rejects it always",
};

export class ChatPermissionCard {
    #store;
    #transcript;
    #onFocusLost;
    #request;
    #call = []; // what the user is asked about, to see when it changes
    #answersAt = 0;
    #changes = 0;
    #question = make("div", "cv-permission-question");
    #notice = make("div", "cv-permission-notice");
    #show = chatButton("Show", "plain", () => this.#transcript.reveal(this.#request?.toolCallID));
    #hint = make("div", "cv-permission-hint", this.#notice, this.#show);
    #options = make("div", "cv-permission-options");

    /** `onFocusLost` is called when the last request is gone and the keyboard was in the card. */
    constructor(store, transcript, onFocusLost) {
        this.#store = store;
        this.#transcript = transcript;
        this.#onFocusLost = onFocusLost;
        // In the page while there is no question, too: a screen reader tells of a change in what it knows.
        this.#question.setAttribute("role", "status");
        this.#notice.setAttribute("role", "status");
        this.node = make("div", "cv-permission", this.#question, this.#hint, this.#options);
        this.node.setAttribute("role", "group");
        this.node.setAttribute("aria-label", "Permission");
        this.node.tabIndex = -1;
        this.#update();
        store.subscribe(({ kind, name }) => {
            if (kind !== "status" || name === "pendingPermissions") this.#update();
        });
        transcript.onMeasured = () => this.#tellWhatIsMissing();
    }

    #update() {
        const [request] = this.#store.status.pendingPermissions;
        const isOther = request !== this.#request;
        if (!isOther && request === undefined) return;
        this.#request = request;
        const { toolCall } = this.#transcript.call(request?.toolCallID) ?? {};
        const call = [
            toolCall?.title, toolCall?.kind, toolCall?.contentText, toolCall?.rawInput, toolCall?.diff?.path, toolCall?.diff?.oldText,
            toolCall?.diff?.newText,
        ];
        if (isOther || call.some((value, index) => value !== this.#call[index])) this.#settle();
        this.#call = call;
        if (isOther) this.#draw();
        this.#tellWhatIsMissing();
    }

    #draw() {
        const hadFocus = this.node.contains(focusedIn(this.node));
        const request = this.#request;
        this.node.classList.toggle("cv-permission-shown", request !== undefined);
        this.#question.replaceChildren(...(request ? [icon(SHIELD), prose("span", "", visibleText(request.title))] : []));
        this.#question.scrollTop = 0;
        const options = request?.options ?? [];
        const labels = options.map(label);
        // Two options that read the same are told apart by what they do.
        const counts = new Map();
        for (const text of labels) counts.set(sameLook(text), (counts.get(sameLook(text)) ?? 0) + 1);
        this.#options.replaceChildren(...options.map((option, index) => {
            const text = labels[index];
            return this.#option(request, option, counts.get(sameLook(text)) > 1 ? `${text} - ${KINDS[option.kind]}` : text);
        }));
        if (!hadFocus) return;
        if (request) this.node.focus();
        else this.#onFocusLost();
    }

    // The options wait from the frame after the one that shows the change: a busy page shows it later than it is made, and
    // a click that waited for the page lands on what is there then.
    #settle() {
        const change = ++this.#changes;
        const begin = () => {
            if (change === this.#changes) this.#answersAt = this.#store.scheduler.elapsed() + SETTLING;
        };
        if (typeof requestAnimationFrame !== "function") return begin();
        this.#answersAt = Infinity;
        requestAnimationFrame(() => requestAnimationFrame(begin));
    }

    #option(request, { id, kind }, text) {
        const node = chatButton(text, kind.startsWith("allow") ? "prominent" : "destructive", () => {
            if (this.#store.scheduler.elapsed() < this.#answersAt) return;
            this.#store.respondToPermission(request.id, id);
        });
        node.title = KINDS[kind];
        node.addEventListener("mousedown", (event) => event.preventDefault()); // the keyboard stays where it is
        return node;
    }

    #tellWhatIsMissing() {
        const says = [];
        let canShow = false;
        if (this.#request) {
            const call = this.#transcript.call(this.#request.toolCallID);
            if (this.#question.scrollHeight > this.#question.clientHeight + 1) says.push("The question is longer than what is in view.");
            if (this.#options.scrollHeight > this.#options.clientHeight + 1) says.push("Not all of the options are in view.");
            if (!call?.hasDetail) {
                says.push("This chat has no details of what this would allow.");
            } else {
                canShow = !call.isOpen || !call.isInView;
                if (call.isOpen && !call.isWhole) says.push("What this would allow is not shown in full.");
                if (canShow) says.push("Not all of what this would allow is in view.");
            }
        }
        const text = says.join(" ");
        if (this.#notice.textContent !== text) this.#notice.textContent = text;
        this.#hint.hidden = text === "";
        this.#show.hidden = !canShow;
        // To be scrolled by the keyboard, when there is something to scroll.
        if (says[0]?.startsWith("The question")) this.#question.tabIndex = 0;
        else this.#question.removeAttribute("tabindex");
    }
}

// The name of an option as it is shown, and what it does when that is nothing one can see.
function label({ name, kind }) {
    const text = visibleText(name);
    return text.trim() === "" ? KINDS[kind] : text;
}

const sameLook = (text) => text.trim().replace(/\s+/g, " ").toLowerCase();
