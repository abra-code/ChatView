// The card of a tool call, as ChatView draws it on Apple: what the call is and how far it is, and, unfolded, its text, its
// diff, its input and its output. It starts folded, whatever `surfaces.toolCalls` says, as this is often a whole file.
//
// All of it comes from a model. It goes in as text nodes, and only the text of the call is Markdown.
//
// A call that waits for a permission unfolds, and shows much more than the usual preview of itself: the user is asked
// about what is in it. `state` tells what is still missing, for the permission card to say so (ChatPermissionCard.js).

import { DiffView } from "../ChatDiffView.js";
import { ASKED_TEXT_LIMIT, cappedToolDetail, toolDetail, visibleText } from "../ChatText.js";
import { BRAIN, code, icon, make, prose, statusSign } from "./ChatParts.js";

// The same for its diff, as ASKED_TEXT_LIMIT is for its texts.
const ASKED_DIFF_LINES = 2_000;

const CHEVRON = "M9 5l7 7-7 7";
const KINDS = {
    read: "M6 3h8l4 4v14H6ZM14 3v4h4M9 12h6M9 16h6",
    edit: "M4 20l1-4L17 4l3 3L8 19Z",
    delete: "M4 6h16M9 6V3h6v3M6 6l1 15h10l1-15M10 10v7M14 10v7",
    move: "M3 19V5h6l2 2h10v12ZM3 10h18",
    search: "M10 3a7 7 0 1 0 0 14a7 7 0 1 0 0-14M15 15l6 6",
    execute: "M3 5h18v14H3ZM6 9l3 2.5-3 2.5M11 14h4",
    think: BRAIN,
    fetch: "M12 3a9 9 0 1 0 0 18a9 9 0 1 0 0-18M3 12h18M12 3c-5 5-5 13 0 18M12 3c5 5 5 13 0 18",
    other: "M14 7a4 4 0 0 1 5.5-3.5L17 6l1 1 2.5-2.5A4 4 0 0 1 16 10L7 20l-3-3L14 8Z",
};

export class ChatToolCard {
    #surfaces;
    #markdown;
    #toolCall;
    #isOpen = false;
    #isAsked = false;
    #wasOpened = false; // for the question that waits
    #isLarge = false;
    #title = prose("span", "cv-tool-title", "");
    #chevron = icon(CHEVRON);
    #header;
    #detail = make("div", "cv-tool-detail");
    #parts = new Map(); // what is drawn of the detail: { key, nodes }, by its name
    #isWhole = true;
    #isBodyWhole = true;
    #isDiffWhole = true;

    /**
     * `markdown()` makes a part for Markdown: `{ node, update(text) }`, where `update` returns whether all of the text can be
     * seen.
     */
    constructor(item, { surfaces, markdown }) {
        this.#surfaces = surfaces;
        this.#markdown = markdown();
        this.#chevron.classList.add("cv-tool-chevron");
        this.node = make("div", `cv-row cv-tool${surfaces.toolCalls === "collapsed" ? " cv-tool-compact" : ""}`);
        this.update(item);
    }

    /**
     * What a reader finds in the card: `hasDetail`, whether there is more than a title, `isOpen`, and `isWhole`, whether
     * the open card leaves out nothing of what the call is going to do.
     */
    get state() {
        return { hasDetail: this.#hasDetail, isOpen: this.#isOpen, isWhole: this.#isWhole };
    }

    update({ toolCall }) {
        this.#toolCall = toolCall;
        this.#draw();
    }

    /**
     * Whether a permission request is about this call. It unfolds then, and is not folded again after. `wasAsked` is
     * whether one is or was: what is read does not get shorter with the answer.
     */
    setAsked(isAsked, wasAsked) {
        if (this.#isAsked === isAsked && this.#isLarge === wasAsked) return;
        this.#isAsked = isAsked;
        this.#isLarge = wasAsked;
        this.#draw();
    }

    /** The node that shows a text of the call: "title", "body", "input" or "output". */
    part(field) {
        if (field === "title") return this.#title;
        return this.#detail.parentNode === this.node ? this.#parts.get(field)?.nodes.at(-1) : undefined;
    }

    open() {
        this.#isOpen = true;
        this.#draw();
    }

    get #showsDiff() {
        return this.#surfaces.diffs !== "hidden" && this.#toolCall.diff !== undefined;
    }

    get #hasDetail() {
        const { contentText, rawInput, rawOutput } = this.#toolCall;
        return contentText !== "" || this.#showsDiff || rawInput !== undefined || rawOutput !== undefined;
    }

    #draw() {
        // Also when the detail comes later than the question.
        const isAskedAbout = this.#isAsked && this.#hasDetail;
        if (isAskedAbout && !this.#wasOpened) this.#isOpen = true;
        this.#wasOpened = isAskedAbout;
        this.node.classList.toggle("cv-tool-large", this.#isLarge);
        this.#drawHeader();
        if (this.#isOpen && this.#hasDetail) {
            this.#drawDetail();
            if (this.#detail.parentNode !== this.node) this.node.append(this.#detail);
        } else {
            this.#detail.remove();
        }
    }

    #drawHeader() {
        const { title, kind, status } = this.#toolCall;
        const hasDetail = this.#hasDetail;
        // A button only when it does something. It is not made anew with each change, as it can have the keyboard.
        if (this.#header?.hasDetail !== hasDetail) {
            const node = make(hasDetail ? "button" : "div", "cv-tool-header");
            if (hasDetail) {
                node.type = "button";
                node.addEventListener("click", () => {
                    this.#isOpen = !this.#isOpen;
                    this.#draw();
                });
            }
            this.#header?.node.remove();
            this.#header = { node, hasDetail };
            this.node.insertBefore(node, this.node.children[0] ?? null);
        }
        const { node } = this.#header;
        if (hasDetail) node.setAttribute("aria-expanded", String(this.#isOpen));
        const key = JSON.stringify([title, kind, status]);
        if (this.#header.key === key) return; // a spinner would begin its turn again
        this.#header.key = key;
        this.#title.replaceChildren(document.createTextNode(visibleText(title))); // another node, for the marks of the find
        const sign = icon(KINDS[kind]);
        sign.classList.add("cv-tool-kind");
        const state = statusSign(status);
        state.classList.add("cv-tool-status");
        node.replaceChildren(sign, this.#title, ...(hasDetail ? [this.#chevron] : []), state);
    }

    // Each part is drawn again only when it is another one: a selection stays, and a diff is not worked out for nothing.
    #drawDetail() {
        const { diff, rawInput, rawOutput } = this.#toolCall;
        const body = toolDetail(this.#toolCall);
        const limit = this.#isLarge ? ASKED_TEXT_LIMIT : undefined;
        const cut = (text) => cappedToolDetail(text, limit);
        const block = (label, text) => () => [make("div", "cv-tool-label", label), code("div", "cv-tool-code", visibleText(cut(text)))];
        const parts = [
            body !== "" && ["body", [body, limit], () => {
                this.#isBodyWhole = this.#markdown.update(visibleText(cut(body)));
                return [this.#markdown.node];
            }],
            this.#showsDiff && ["diff", [diff.path, diff.oldText, diff.newText, limit], () => [
                code("div", "cv-tool-path", visibleText(diff.path)),
                this.#diff(diff),
            ]],
            rawInput !== undefined && ["input", [rawInput, limit], block("Input", rawInput)],
            rawOutput !== undefined && ["output", [rawOutput, limit], block("Output", rawOutput)],
        ].filter(Boolean);
        const earlier = this.#parts;
        this.#parts = new Map(parts.map(([name, values, build]) => {
            const before = earlier.get(name);
            const isSame = before !== undefined && before.values.every((value, index) => value === values[index]);
            return [name, isSame ? before : { values, nodes: build() }];
        }));
        const nodes = [...this.#parts.values()].flatMap((part) => part.nodes);
        if (nodes.length !== this.#detail.children.length || nodes.some((node, index) => node !== this.#detail.children[index])) {
            this.#detail.replaceChildren(...nodes);
        }
        const isDiffWhole = diff === undefined || (this.#showsDiff && this.#isDiffWhole);
        this.#isWhole = isDiffWhole && (body === "" || this.#isBodyWhole) && [body, rawInput ?? ""].every((text) => cut(text) === text);
    }

    #diff({ oldText = "", newText }) {
        const maxRenderedLines = this.#isLarge ? ASKED_DIFF_LINES : undefined;
        const texts = { oldText: visibleText(oldText), newText: visibleText(newText) };
        const { node, isComplete } = new DiffView({ ...texts, maxRenderedLines });
        // "No changes" says nothing, as in Swift: the visible texts can be the same where the texts are not.
        this.#isDiffWhole = isComplete && texts.oldText !== texts.newText;
        node.classList.add("cv-diff"); // the colors and sizes of the chat (chatview.css)
        node.dir = "ltr";
        return node;
    }
}
