// The transcript of a chat: a scroll view with a row for each item (ChatRows.js), which follows its end while the reader
// is there (ChatScrollPin.js), and a button to go back to the end.
//
// It follows the store change by change (ChatState.js), so that a long transcript costs no more than a short one. The
// browser measures once per frame, and what came since is followed before that frame is shown.
//
// For a reader who has scrolled up, what they read stays where it is when something above it changes its height, such as
// an image that has loaded. Browsers do that by themselves (overflow-anchor), and ChatScrollAnchor.js does it in one
// that does not. At the end it is off: there the end is what stays.

import { itemID } from "../ChatModel.js";
import { setLinksInTabs } from "../ChatLink.js";
import { ChatPlacement } from "../ChatPlacement.js";
import { ChatScrollPin } from "../ChatScrollPin.js";
import { focusedIn } from "./ChatFocus.js";
import { icon, make } from "./ChatParts.js";
import { ChatFindMarks } from "./ChatFindMarks.js";
import { ChatDualRows } from "./ChatDualRows.js";
import { ChatItemMenu } from "./ChatItemMenu.js";
import { ChatRows } from "./ChatRows.js";
import { ChatScrollAnchor } from "./ChatScrollAnchor.js";
import { ChatTypingRow } from "./ChatTypingRow.js";

const AWAITING = "view.awaiting";
const AWAITING_DELAY = 2_000; // most answers begin sooner, and a spinner that flashes is a distraction

const REVEALED_BELOW = 12; // points from the top, as the first row is
const NEAR_TOP = 200;      // points above the view, from where on older messages are asked for
const JUMPED = "view.jumped";
const JUMPED_FOR = 1_000;  // milliseconds in which the original of a reply is marked
const FOUND_MARGIN = 24;   // points between a hit of the find and the edge

// A row is kept for another item with the same type and role.
const kindOf = (item) => `${item.type} ${(item.message ?? item).role}`;
const isSamePlace = (a, b) => a !== undefined && Object.keys(a).length === Object.keys(b).length && Object.keys(b).every((name) => a[name] === b[name]);

export class ChatTranscriptView {
    #store;
    #rows;
    #dualRows;  // the same as #rows, and
    #placement; // of a chat between people
    #menu;
    #willPlace = false;
    #typing;
    #shown = []; // a row for each item of the store, in the same order
    #pin = new ChatScrollPin();
    #hasLostPlace = false;
    #isShown; // whether there is something of it to see: not in a tab that is closed, or a part that is collapsed
    #list = make("div", "cv-list");
    #scroller = make("div", "cv-scroller", this.#list);
    #latest = make("button", "cv-latest", icon("M12 4v16M5 13l7 7 7-7"));
    #awaiting;
    #earlier = make("div", "cv-earlier", make("div", "cv-spinner"), "Loading earlier messages\u2026");
    #toldNearTop; // `{ isNear, firstID }`, what the store was told last
    #anchor;
    #marks = new ChatFindMarks();
    #willMark = false;
    #found;      // the row with the current hit
    #jumped;     // the box of the original that was gone to
    #lastMove = 0; // of the find, up to which the reader was brought to the hit
    /** Called when something may have come into view or gone out of it. */
    onMeasured = () => {};
    /** Called with the id of an item that the user wants to answer. */
    onReply = () => {};
    /** Called with the id of a message of their own that the user wants to edit. */
    onEdit = () => {};

    /** `ctx` is as for ChatRows. */
    constructor(store, ctx) {
        this.#store = store;
        const { configuration } = store;
        const rows = new ChatRows(configuration, ctx);
        this.#rows = rows;
        if (configuration.alignment === "dual") {
            this.#rows = this.#dualRows = new ChatDualRows(configuration, rows, {
                resend: (id) => store.people.resend(id),
                cancel: (id) => store.people.cancelFileTransfer(id),
                react: (id, emoji) => store.people.toggleReaction(id, emoji),
                jump: (id) => this.#jumpTo(id),
                canReact: () => store.people.canReact,
            });
            this.#placement = new ChatPlacement(configuration);
            this.#typing = new ChatTypingRow();
            this.#list.classList.add("cv-dual");
        }
        const spinner = make("div", "cv-spinner");
        spinner.setAttribute("role", "progressbar");
        spinner.setAttribute("aria-label", "Waiting for an answer");
        this.#awaiting = rows.bubble("agent", spinner);
        this.node = make("div", "cv-transcript", this.#scroller, this.#latest);
        // To be scrolled by the keyboard. A log is read by a screen reader as it grows, which a streaming answer is not
        // fit for: it would be read again with every word.
        this.#scroller.tabIndex = 0;
        ctx.enabled.subscribe((isEnabled) => setLinksInTabs(this.#list, isEnabled));
        for (const [name, value] of [["role", "log"], ["aria-live", "off"], ["aria-label", "Conversation"]]) this.#scroller.setAttribute(name, value);
        if (this.#placement) {
            this.#menu = new ChatItemMenu(store, {
                list: this.#list, targets: () => this.#menuTargets(), ctx,
                reply: (id) => this.onReply(id), edit: (id) => this.onEdit(id), onFocusLost: () => this.#scroller.focus({ preventScroll: true }),
            });
        }
        this.#latest.type = "button";
        this.#latest.title = "Jump to latest";
        this.#latest.setAttribute("aria-label", "Jump to latest");
        this.#latest.addEventListener("mousedown", (event) => event.preventDefault()); // the composer keeps the keyboard
        this.#latest.addEventListener("click", () => {
            this.#pin.pin();
            this.#toEnd();
            // The button goes away, and the keyboard would be left with nothing. A click that did not take the focus
            // leaves it where it is, such as in the composer.
            if (focusedIn(this.node) === this.#latest) this.#scroller.focus({ preventScroll: true });
            this.#pinChanged();
        });
        if (globalThis.CSS?.supports?.("overflow-anchor", "auto") === false) this.#anchor = new ChatScrollAnchor(this.#scroller, this.#list);
        this.#scroller.addEventListener("scroll", () => this.#measure());
        const sizes = new ResizeObserver(() => {
            this.#measure();
            this.#markSoon(); // something can have been unfolded
        });
        sizes.observe(this.#scroller);
        sizes.observe(this.#list);
        this.#showCanCancel();
        this.#drawAll();
        store.find.limitTo((item, field) => this.#rows.isDrawn(item, field));
        store.subscribe((change) => {
            this.#keepFocus(() => this.#follow[change.kind](change));
            if (change.kind !== "status") this.#dualRows?.quiet(this.#list);
            if (change.kind !== "status" || ["participants", "capabilities"].includes(change.name)) this.#placeSoon();
            // A row with hits can have other nodes now. When hits come or go, the find tells it.
            const { index, kind } = change;
            const isMarked = kind === "updated" && store.find.hitsIn(itemID(store.items[index])).length > 0;
            if (kind === "replaced" || isMarked) this.#markSoon();
        });
        store.find.subscribe(() => this.#markSoon());
    }

    /** What the keyboard scrolls. */
    get scroller() {
        return this.#scroller;
    }

    /** The view is in the page, for the first time or in another place: a browser forgets then where it was scrolled to. */
    placed() {
        this.#hasLostPlace = true;
        this.#measure();
        this.#markSoon();
    }

    /** The view has left the page. Its marks are in a list of the page. */
    removed() {
        this.#marks.show([]);
        this.#showFound(undefined);
        this.#dualRows?.quiet();
        this.#menu?.close();
    }

    // MARK: - A call that is asked about

    /**
     * What there is to see of a tool call: `{ toolCall, hasDetail, isOpen, isWhole }` (ChatToolCard.js) and `isInView`,
     * whether the whole card is. Undefined when the transcript has none with this id, as always between people.
     */
    call(id) {
        const index = this.#indexOfCall(id);
        if (index < 0) return undefined;
        const { offsetTop: top, offsetHeight: height } = this.#shown[index].node;
        const { scrollTop, clientHeight } = this.#scroller;
        const isOut = top < scrollTop - 1 || top + height > scrollTop + clientHeight + 1;
        return { toolCall: this.#store.items[index].toolCall, ...this.#shown[index].state, isInView: !isOut };
    }

    /** Unfolds a tool call and brings it into view from its beginning, with the keyboard, which can scroll it then. */
    reveal(id) {
        const index = this.#indexOfCall(id);
        if (index < 0) return;
        const { node } = this.#shown[index];
        this.#shown[index].open();
        this.#scroller.scrollTop = node.offsetTop - REVEALED_BELOW;
        const { scrollTop, scrollHeight, clientHeight } = this.#scroller;
        if (scrollHeight - scrollTop - clientHeight > 1) this.#pin.unpin(scrollTop);
        this.#pinChanged();
        this.#scroller.focus({ preventScroll: true });
        this.#measure();
    }

    #indexOfCall(id) {
        return id === undefined || this.#placement ? -1 : this.#store.items.findIndex((item) => item.type === "toolCall" && item.toolCall.id === id);
    }

    #tellCalls() {
        if (this.#placement) return; // it draws none
        const asked = new Set(this.#store.status.pendingPermissions.map(({ toolCallID }) => toolCallID));
        this.#store.items.forEach(({ toolCall }, index) => {
            if (!toolCall) return;
            this.#shown[index].setAsked(asked.has(toolCall.id), this.#store.state.wasAsked(toolCall.id));
        });
    }

    // MARK: - Find

    // Later, as the find hears of a change before the rows do.
    #markSoon() {
        if (this.#willMark || (this.#store.find.hits.length === 0 && this.#marks.isEmpty)) return;
        this.#willMark = true;
        queueMicrotask(() => {
            this.#willMark = false;
            this.#mark();
        });
    }

    #mark() {
        if (!this.node.isConnected) return;
        const { find, items } = this.#store;
        const { current, moves } = find;
        const row = current && this.#shown[items.findIndex((item) => itemID(item) === current.itemID)];
        this.#showFound(row);
        // Once there is something of it to see, and it scrolls: the stylesheet can come later than the first rows.
        const isToMove = row !== undefined && moves !== this.#lastMove && this.#isShown === true
            && getComputedStyle(this.#scroller).overflowY === "auto";
        if (isToMove) {
            this.#lastMove = moves;
            if (!row.part(current.field)) row.open();
        }
        const rows = items.map((item, index) => ({ row: this.#shown[index], hits: find.hitsIn(itemID(item)) })).filter(({ hits }) => hits.length > 0);
        const place = this.#marks.show(rows, current);
        if (isToMove && place) this.#bringIntoView(place);
    }

    // The row of the current hit has its own look.
    #showFound(row) {
        if (this.#found === row) return;
        this.#found?.node.classList.remove("cv-found");
        row?.node.classList.add("cv-found");
        this.#found = row;
    }

    #bringIntoView({ startContainer, startOffset, endContainer, endOffset }) {
        const range = document.createRange();
        range.setStart(startContainer, startOffset);
        range.setEnd(endContainer, endOffset);
        // A line of code can go on to the side.
        for (let box = startContainer.parentElement; box && box !== this.#scroller; box = box.parentElement) {
            if (box.scrollWidth <= box.clientWidth) continue;
            const [hit, view] = [range.getBoundingClientRect(), box.getBoundingClientRect()];
            if (hit.left < view.left || hit.right > view.right) box.scrollLeft += (hit.left + hit.right - view.left - view.right) / 2;
        }
        const [hit, view] = [range.getBoundingClientRect(), this.#scroller.getBoundingClientRect()];
        if (hit.top < view.top + FOUND_MARGIN || hit.bottom > view.bottom - FOUND_MARGIN) {
            this.#scroller.scrollTop += (hit.top + hit.bottom - view.top - view.bottom) / 2;
        }
        // An answer that is arriving is not followed any more, also when the hit was in view: it would take that away.
        this.#pin.unpin(this.#scroller.scrollTop);
        this.#pinChanged();
        this.#measure();
    }

    // MARK: - Between people

    // What stands around a row depends on its neighbors. Once for all changes that come together, as each looks at all rows.
    #placeSoon() {
        if (!this.#placement || this.#willPlace) return;
        this.#willPlace = true;
        queueMicrotask(() => this.#place());
    }

    #place() {
        this.#willPlace = false;
        if (!this.#placement) return;
        const { items, status } = this.#store;
        this.#keepFocus(() => this.#placement.places(items, status.participants).forEach((place, index) => {
            // Most rows have the same place as before, and thousands of them would be gone through for each message.
            const row = this.#shown[index];
            if (isSamePlace(row.placed, place)) return;
            row.placed = place;
            row.place(place);
        }));
        this.#menu.update();
    }

    #menuTargets() {
        const { items } = this.#store;
        return this.#shown.map(({ box, placed, node }, index) => ({
            box, item: items[index], isOwn: placed?.isOwn === true, label: node.getAttribute("aria-label") ?? "",
        })).filter(({ box, item }) => box !== undefined && item !== undefined);
    }

    // From the quote in a reply to what it answers, which can be older than all that is here: then there is nothing to do.
    #jumpTo(id) {
        const box = this.#shown[this.#store.items.findIndex((item) => itemID(item) === id)]?.box;
        if (!box) return;
        const [at, view] = [box.getBoundingClientRect(), this.#scroller.getBoundingClientRect()];
        const above = Math.max((view.bottom - view.top - at.bottom + at.top) / 2, REVEALED_BELOW); // a long one from its beginning
        this.#scroller.scrollTop += at.top - view.top - above;
        this.#pin.unpin(this.#scroller.scrollTop);
        this.#pinChanged();
        this.#measure();
        this.#jumped?.classList.remove("cv-jumped");
        this.#jumped = box;
        box.classList.add("cv-jumped");
        this.#store.scheduler.schedule(JUMPED, JUMPED_FOR, () => box.classList.remove("cv-jumped"));
    }

    // A button that goes, as that of a message that is sent again, would leave the keyboard with nothing.
    #keepFocus(action) {
        const hadFocus = this.#placement !== undefined && this.#list.contains(focusedIn(this.node));
        action();
        if (hadFocus && !this.#list.contains(focusedIn(this.node))) this.#scroller.focus({ preventScroll: true });
    }

    // The buttons are there, and shown while the transport can do it.
    #showCanCancel() {
        this.#list.classList.toggle("cv-can-cancel", this.#store.status.capabilities.fileTransfer === true);
    }

    #showTyping() {
        if (!this.#typing) return;
        const { typingParticipants } = this.#store.status;
        this.#typing.show(typingParticipants);
        if (typingParticipants.length === 0) this.#typing.node.remove();
        else if (this.#typing.node.parentNode !== this.#list) this.#list.insertBefore(this.#typing.node, this.#afterRows);
    }

    // MARK: - Rows

    #follow = {
        added: ({ index, count }) => {
            const added = this.#store.items.slice(index, index + count).map((item) => this.#row(item));
            const next = this.#shown[index]?.node ?? this.#afterRows;
            const insert = () => {
                this.#shown = [...this.#shown.slice(0, index), ...added, ...this.#shown.slice(index)];
                for (const { node } of added) this.#list.insertBefore(node, next);
            };
            if (index > 0 || !this.#placement) return insert();
            // What stands around the rows has its height too.
            this.#keepPlace(() => {
                insert();
                this.#place();
            });
        },
        updated: ({ index }) => {
            const item = this.#store.items[index];
            const shown = this.#shown[index];
            if (shown.kind === kindOf(item)) {
                shown.update(item);
                return;
            }
            this.#shown[index] = this.#row(item);
            this.#list.insertBefore(this.#shown[index].node, shown.node);
            shown.node.remove();
        },
        removed: ({ index }) => {
            this.#shown[index].node.remove();
            this.#shown.splice(index, 1);
        },
        renamed: ({ from, to }) => this.#menu?.renamed(from, to),
        // A conversation opens at its end.
        replaced: () => {
            this.#menu?.close(); // the keyboard goes back to the row, which goes now
            this.#toldNearTop = undefined; // the store forgets it with the conversation
            this.#keepFocus(() => this.#drawAll());
            this.#pin.pin();
            this.#toEnd();
            // The store is not to be called from here, and it has to be told.
            queueMicrotask(() => this.#pinChanged());
        },
        status: ({ name }) => {
            if (name === "pendingPermissions") this.#tellCalls();
            if (name === "capabilities") {
                this.#showCanCancel();
                for (const { showReactions } of this.#shown) showReactions?.();
            }
            if (name === "isLoadingEarlier") this.#showLoadingEarlier();
            if (name === "typingParticipants") this.#showTyping();
            if (name === "awaitingReply" || name === "isStreaming") this.#showAwaiting();
        },
    };

    #row = (item) => {
        const row = this.#rows.row(item);
        row.kind = kindOf(item);
        // A call can come after the question about it.
        if (item.toolCall && !this.#placement) {
            const { id } = item.toolCall;
            row.setAsked(this.#store.status.pendingPermissions.some(({ toolCallID }) => toolCallID === id), this.#store.state.wasAsked(id));
        }
        return row;
    };

    #drawAll() {
        const next = this.#afterRows;
        for (const { node } of this.#shown) node.remove();
        this.#shown = this.#store.items.map(this.#row);
        for (const { node } of this.#shown) this.#list.insertBefore(node, next);
        this.#place(); // before the view goes to the end
    }

    // The indicators are always the last ones, when they are there.
    get #afterRows() {
        return [this.#typing?.node, this.#awaiting].find((node) => node?.parentNode === this.#list) ?? null;
    }

    #showAwaiting() {
        const { awaitingReply, isStreaming } = this.#store.status;
        this.#store.scheduler.cancel(AWAITING);
        if (awaitingReply && !isStreaming) {
            this.#store.scheduler.schedule(AWAITING, AWAITING_DELAY, () => this.#list.append(this.#awaiting));
        } else {
            this.#awaiting.remove();
        }
    }

    // MARK: - Older messages, of a chat between people

    #isNearTop({ top, contentHeight, viewHeight }) {
        if (!this.#pin.isPinned) return top <= NEAR_TOP;
        // Nobody can scroll up in what does not fill the view. Without its stylesheet it never scrolls, and seems to be so.
        return contentHeight <= viewHeight && getComputedStyle(this.#scroller).overflowY === "auto";
    }

    // The store asks for a page each time it hears that the top is near. So it hears it when the reader comes there, or when a
    // page has come and the top is near still, and not for each scroll: the move that the line brings when an empty page
    // comes would ask again, without end.
    #tellNearTop(isNear) {
        if (!this.#placement) return;
        const [first] = this.#store.items;
        const told = { isNear, firstID: first && itemID(first) };
        if (this.#toldNearTop?.isNear === isNear && (!isNear || this.#toldNearTop.firstID === told.firstID)) return;
        this.#toldNearTop = told;
        this.#store.people.setNearTop(isNear);
    }

    // Above the list, and not in it, which has the rows.
    #showLoadingEarlier() {
        const change = () => {
            if (this.#store.status.isLoadingEarlier) this.#scroller.insertBefore(this.#earlier, this.#list);
            else this.#earlier.remove();
        };
        // At the very top it comes into view, and moves the rows down. Further down they stay.
        if (this.#scroller.scrollTop <= 0) change();
        else this.#keepPlace(change);
    }

    // Keeps what is read in its place while something comes or goes above it. A browser that does so itself does not at the
    // very top, where the reader often is then, so it is always done here. By the second row, as another one above the
    // first can change what stands around that: its name, or the line of its day. One that is not drawn has no place.
    #keepPlace(change) {
        const row = (this.#shown.find(({ node }, index) => index > 0 && !node.hidden) ?? this.#shown[0])?.node;
        if (this.#pin.isPinned || !row) return change();
        this.#scroller.classList.remove("cv-scroller-anchored"); // or it would be done twice
        const before = row.getBoundingClientRect().top;
        change();
        this.#scroller.scrollTop += row.getBoundingClientRect().top - before;
        this.#scroller.classList.add("cv-scroller-anchored");
        this.#anchor?.remember();
    }

    // MARK: - The end

    #measure() {
        const { scrollHeight: contentHeight, clientHeight: viewHeight } = this.#scroller;
        const wasShown = this.#isShown;
        // Not in the page, or in a part of it that is not shown.
        this.#isShown = viewHeight > 0;
        if (!this.#isShown) {
            this.#hasLostPlace = true;
            if (wasShown !== false) this.#pinChanged();
            this.#tellNearTop(false); // a page that came now could not keep the place of a reader
            this.onMeasured(); // a small window can leave it no height, with all else shown
            return;
        }
        const wasPinned = this.#pin.isPinned;
        if (this.#hasLostPlace) {
            this.#hasLostPlace = false;
            if (wasPinned) this.#toEnd();
            else this.#scroller.scrollTop = this.#pin.place;
        } else {
            if (!wasPinned) this.#anchor?.restore();
            if (this.#pin.measured({ top: this.#scroller.scrollTop, contentHeight, viewHeight })) this.#toEnd();
        }
        if (!this.#pin.isPinned) this.#anchor?.remember();
        if (wasShown !== this.#isShown || wasPinned !== this.#pin.isPinned) this.#pinChanged();
        // Again after each page, as it can have been a short one.
        if (this.#placement) this.#tellNearTop(this.#isNearTop({ top: this.#scroller.scrollTop, contentHeight, viewHeight }));
        this.onMeasured();
    }

    #toEnd() {
        this.#scroller.scrollTop = this.#scroller.scrollHeight;
        this.#pin.followed(this.#scroller.scrollTop);
    }

    #pinChanged() {
        const { isPinned } = this.#pin;
        this.#latest.classList.toggle("cv-latest-shown", !isPinned);
        this.#scroller.classList.toggle("cv-scroller-anchored", !isPinned);
        // Nobody reads what is not shown.
        this.#store.people.setAtBottom(isPinned && this.#isShown);
    }
}
