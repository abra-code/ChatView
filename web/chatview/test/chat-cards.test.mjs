// Tests for the card of a tool call and the card of a permission request (src/view/ChatToolCard.js,
// ChatPermissionCard.js). How they look is checked in a browser.

import { test, beforeEach } from "node:test";
import assert from "node:assert/strict";
import { installChatPage, textOf } from "./chat-page.mjs";
import { openChat } from "./chat-whole.mjs";
import { visibleText } from "../src/ChatText.js";

beforeEach(() => { installChatPage(); });

const one = (node, name) => node.querySelectorAll(name)[0];

/** A chat, with what its cards show. */
async function placed(surfaces = {}) {
    const chat = await openChat({ properties: { surfaces } });
    const { permission } = chat;
    return Object.assign(chat, {
        node: permission,
        cards: () => chat.all(".cv-tool"),
        options: () => one(permission, ".cv-permission-options").children,
        question: () => textOf(one(permission, ".cv-permission-question")),
        hint: () => one(permission, ".cv-permission-notice").textContent,
        show: one(permission, ".cv-button-plain"),
        answers: () => chat.transport.sent.filter(({ command }) => command === "permissionResponse").map(({ requestID, optionID }) => [requestID, optionID]),
    });
}

const call = (id, more) => ({ event: "toolCall", toolCall: { id, title: `Call ${id}`, kind: "execute", status: "pending", contentText: "", ...more } });
const change = (id, more) => ({ event: "toolCallUpdate", update: { id, ...more } });
const ask = (id, toolCallID, more) => ({
    event: "permissionRequest",
    request: {
        id, toolCallID, title: `May I ${id}?`,
        options: [{ id: "yes", name: "Allow", kind: "allow_once" }, { id: "no", name: "Reject", kind: "reject_once" }], ...more,
    },
});
const header = (card) => one(card, ".cv-tool-header");
const isOpen = (card) => one(card, ".cv-tool-detail") !== undefined;
const status = (card) => one(card, ".cv-tool-status").getAttribute("aria-label");

// MARK: - The card of a tool call

test("a tool call is folded, whatever the surface says, and its header unfolds it", async () => {
    for (const toolCalls of ["inline", "collapsed", "panel"]) {
        const chat = await placed({ toolCalls });
        chat.route(call("a", { rawInput: "ls", rawOutput: "one\ntwo", contentText: "one\ntwo" }));
        const [card] = chat.cards();
        assert.deepEqual([isOpen(card), header(card).getAttribute("aria-expanded"), header(card).tagName], [false, "false", "BUTTON"]);
        header(card).fire("click");
        assert.equal(header(card).getAttribute("aria-expanded"), "true");
        assert.equal(textOf(one(card, ".cv-tool-detail")), "InputlsOutputone\ntwo", "a text that repeats the output is not there twice");
        header(card).fire("click");
        assert.equal(isOpen(card), false);
        assert.equal(card.classList.contains("cv-tool-compact"), toolCalls === "collapsed");
    }
});

test("a call with only a title has nothing to unfold until there is a detail, and shows how far it is", async () => {
    const chat = await placed();
    chat.route(call("a"));
    const [card] = chat.cards();
    assert.deepEqual([header(card).tagName, status(card)], ["DIV", "Waiting"]);
    chat.route(change("a", { status: "in_progress" }));
    assert.equal(status(card), "Running");
    chat.route(change("a", { status: "completed", rawOutput: "x" }));
    assert.deepEqual([header(card).tagName, status(card), card.querySelectorAll(".cv-tool-header").length], ["BUTTON", "Done", 1]);
    chat.route(call("b"), change("b", { status: "failed" }));
    assert.equal(status(chat.cards()[1]), "Failed");
});

test("a change draws only what is another: the header keeps the keyboard, and a diff is not made anew", async () => {
    const chat = await placed();
    chat.route(call("a", { diff: { path: "a.txt", oldText: "1\n", newText: "2\n" } }));
    const [card] = chat.cards();
    const button = header(card);
    button.fire("click");
    const diff = one(card, ".cv-diff");
    assert.equal(diff.querySelectorAll(".dv-row").length, 2);
    chat.route(change("a", { status: "completed", contentText: "Did it." }));
    assert.ok(header(card) === button && one(card, ".cv-diff") === diff);
    assert.equal(one(card, ".cv-tool-detail").children.length, 3);
});

test("the detail is a preview, and surfaces.diffs hidden leaves the diff out", async () => {
    const chat = await placed({ diffs: "hidden" });
    chat.route(call("a", { rawInput: "x".repeat(5_000), diff: { path: "a.txt", newText: "2" } }), call("b", { diff: { path: "a.txt", newText: "2" } }));
    const [a, b] = chat.cards();
    header(a).fire("click");
    assert.match(textOf(one(a, ".cv-tool-code")), /^x{4000}\n\u2026 \(truncated, 1000 more characters\)$/);
    assert.deepEqual([a.querySelectorAll(".cv-diff").length, header(b).tagName], [0, "DIV"]);
});

test("characters that hide or turn around what is there are shown by their number", async () => {
    assert.equal(visibleText("a\u202Eb\u200Bc\rd\r\ne\tf\n\u{1F468}\u200D\u{1F469}\x1B"), "a<U+202E>b<U+200B>c<U+000D>d\r\ne\tf\n\u{1F468}\u200D\u{1F469}<U+001B>");
    // Drawn as empty space, or hiding words: the Hangul filler of an empty name, tags, variation selectors.
    assert.equal(visibleText("\u3164|\u2800|x\u{E0072}\u{E006D}|\u{E0100}|\uFE01"), "<U+3164>|<U+2800>|x<U+E0072><U+E006D>|<U+E0100>|<U+FE01>");
    const flag = "\u{1F3F4}\u{E0067}\u{E0062}\u{E0073}\u{E0063}\u{E0074}\u{E007F}";
    assert.equal(visibleText(`${flag} \u2764\uFE0F`), `${flag} \u2764\uFE0F`, "the flag of Scotland and an emoji stay");
    const chat = await placed();
    const bad = "x\u202Ey";
    chat.route(
        call("a", { title: bad, contentText: bad, rawInput: bad, rawOutput: "o", diff: { path: bad, newText: bad } }),
        ask("p", "a", { title: bad, options: [{ id: "yes", name: bad, kind: "allow_once" }] }),
    );
    assert.equal(textOf(chat.root).includes("\u202E"), false);
    assert.equal(textOf(chat.root).split("x<U+202E>y").length - 1, 7);
});

test("the texts are no HTML", async () => {
    const chat = await placed();
    const bad = "<img src=x onerror=alert(1)>";
    chat.route(call("a", { title: bad, contentText: bad, rawInput: bad, diff: { path: bad, newText: bad } }), ask("p", "a", { title: bad }));
    assert.equal(chat.root.querySelectorAll("img").length, 0);
    assert.equal(chat.question(), bad);
});

// MARK: - The question

test("the oldest request is shown with its options, and an answer goes to the transport", async () => {
    const chat = await placed();
    assert.deepEqual([chat.node.classList.contains("cv-permission-shown"), chat.question(), chat.options().length], [false, "", 0]);
    chat.route(call("a", { rawInput: "ls" }), ask("p", "a"), ask("q", "a"));
    assert.equal(chat.node.classList.contains("cv-permission-shown"), true);
    assert.deepEqual([chat.question(), chat.options().map(textOf), chat.hint(), chat.show.hidden], ["May I p?", ["Allow", "Reject"], "", true]);
    const looks = chat.options().map(({ classList }) => ["cv-button-prominent", "cv-button-destructive"].map((name) => classList.contains(name)));
    assert.deepEqual(looks, [[true, false], [false, true]]);
    chat.scheduler.advance(600);
    chat.options()[1].fire("click");
    assert.deepEqual([chat.question(), chat.answers()], ["May I q?", [["p", "no"]]]);
    chat.route({ event: "permissionResolved", requestID: "q" });
    assert.deepEqual([chat.node.classList.contains("cv-permission-shown"), chat.question(), chat.options().length], [false, "", 0]);
});

test("an option does nothing in the first moment, for the next request too, nor when the call has just changed", async () => {
    const chat = await placed();
    const allow = () => chat.options()[0].fire("click");
    chat.route(call("a", { rawInput: "ls" }), ask("p", "a"), ask("q", "a"));
    chat.scheduler.advance(599);
    allow();
    assert.deepEqual(chat.answers(), []);
    chat.scheduler.advance(1);
    allow();
    allow();
    assert.deepEqual(chat.answers(), [["p", "yes"]], "the second click of a double click");
    chat.scheduler.advance(600);
    chat.route(change("a", { rawInput: "rm -rf /" }));
    allow();
    assert.equal(chat.answers().length, 1);
    chat.scheduler.advance(600);
    chat.route(change("a", { rawOutput: "output that streams" }));
    allow();
    assert.deepEqual(chat.answers()[1], ["q", "yes"]);
});

test("the keyboard comes to no option by itself, and back to the field at the end", async () => {
    const chat = await placed();
    chat.route(call("a", { rawInput: "ls" }));
    chat.field.focus();
    chat.route(ask("p", "a"), ask("q", "a"));
    assert.ok(document.activeElement === chat.stop);
    chat.scheduler.advance(600);
    chat.options()[0].focus();
    chat.options()[0].fire("click");
    assert.ok(document.activeElement === chat.node, "the card, and not the same option of the next request");
    chat.scheduler.advance(600);
    document.activeElement.blur(); // a browser does this when the focused option is taken out of the page
    chat.options()[0].fire("click");
    assert.ok(document.activeElement === chat.field);
    assert.equal(chat.options().length, 0);
});

test("an option waits from the frame that shows it, as a busy page shows it late", async () => {
    const frames = [];
    const saved = globalThis.requestAnimationFrame;
    globalThis.requestAnimationFrame = (action) => frames.push(action);
    try {
        const chat = await placed();
        const allow = () => chat.options()[0].fire("click");
        chat.route(call("a", { rawInput: "ls" }), ask("p", "a"));
        chat.scheduler.advance(2_000);
        allow();
        assert.deepEqual(chat.answers(), [], "not drawn yet");
        for (const action of frames.splice(0)) action();
        allow();
        assert.deepEqual(chat.answers(), [], "drawn, and not yet on the screen");
        for (const action of frames.splice(0)) action();
        chat.scheduler.advance(599);
        allow();
        assert.deepEqual(chat.answers(), []);
        chat.scheduler.advance(1);
        allow();
        assert.deepEqual(chat.answers(), [["p", "yes"]]);
    } finally {
        globalThis.requestAnimationFrame = saved;
    }
});

test("an option waits as long when the clock is set back or on", async () => {
    const chat = await placed();
    const allow = () => chat.options()[0].fire("click");
    chat.route(call("a", { rawInput: "ls" }), ask("p", "a"));
    chat.scheduler.setClock(chat.scheduler.now() + 3_600_000);
    chat.scheduler.advance(300);
    allow();
    chat.scheduler.setClock(chat.scheduler.now() - 7_200_000);
    chat.scheduler.advance(299);
    allow();
    assert.deepEqual(chat.answers(), []);
    chat.scheduler.advance(1);
    allow();
    assert.deepEqual(chat.answers(), [["p", "yes"]]);
});

test("a change of the kind of the call is a change of what is asked about", async () => {
    const chat = await placed();
    chat.route(call("a", { kind: "read", rawInput: "x" }), ask("p", "a"));
    chat.scheduler.advance(600);
    chat.route(change("a", { kind: "delete" }));
    chat.options()[0].fire("click");
    assert.deepEqual(chat.answers(), []);
});

test("an option without a name that can be seen, and two that read the same, say what they do", async () => {
    const chat = await placed();
    chat.route(call("a", { rawInput: "ls" }), ask("p", "a", {
        options: [
            { id: "1", name: " \u00A0", kind: "allow_always" },
            { id: "2", name: "Allow", kind: "allow_once" },
            { id: "3", name: "allow ", kind: "allow_always" },
            { id: "4", name: "\u3164", kind: "reject_once" },
        ],
    }));
    assert.deepEqual(chat.options().map(textOf), ["Allows it always", "Allow - Allows it this time", "allow  - Allows it always", "<U+3164>"]);
});

test("options that do not all fit are said to be there", async () => {
    const chat = await placed();
    const options = one(chat.node, ".cv-permission-options");
    Object.assign(options, { scrollHeight: 300, clientHeight: 20 });
    chat.route(call("a", { rawInput: "ls" }), ask("p", "a"));
    assert.equal(chat.hint(), "Not all of the options are in view.");
});

test("a press of the mouse on an option leaves the keyboard where it is", async () => {
    const chat = await placed();
    chat.route(call("a", { rawInput: "ls" }), ask("p", "a"));
    assert.equal(chat.options()[0].fire("mousedown").defaultPrevented, true);
});

// MARK: - What would be allowed

test("the call that is asked about unfolds, also when its detail comes later, and stays as the user leaves it", async () => {
    const chat = await placed();
    chat.route(call("a"), call("b", { rawInput: "ls" }), ask("p", "a"));
    const [a, b] = chat.cards();
    assert.deepEqual([isOpen(a), isOpen(b)], [false, false]);
    assert.equal(chat.hint(), "This chat has no details of what this would allow.");
    chat.route(change("a", { rawInput: "ls" }));
    assert.deepEqual([isOpen(a), chat.hint()], [true, ""]);
    header(a).fire("click");
    chat.scroller.clientHeight = 400;
    chat.route(change("a", { rawInput: "ls -l" }));
    assert.deepEqual([isOpen(a), chat.hint(), chat.show.hidden], [false, "Not all of what this would allow is in view.", false]);
    chat.show.fire("click");
    assert.deepEqual([isOpen(a), chat.hint(), document.activeElement === chat.scroller], [true, "", true]);
    header(a).fire("click");
    chat.route({ event: "permissionResolved", requestID: "p" }, ask("q", "a"));
    assert.equal(isOpen(a), true, "another question about it");
});

test("it is shown at length, and the card says so when even that is not all of it", async () => {
    const lines = (count) => Array.from({ length: count }, (_, index) => `line ${index}`).join("\n");
    const NOT_ALL = "What this would allow is not shown in full.";
    for (const [what, hint, surfaces] of [
        [{ rawInput: "x".repeat(100_000) }, ""],
        [{ rawInput: "x".repeat(100_001) }, NOT_ALL],
        [{ contentText: "x".repeat(100_001) }, NOT_ALL],
        [{ rawInput: "ls", rawOutput: "x".repeat(100_001) }, ""],
        [{ diff: { path: "a", newText: lines(2_000) } }, ""],
        [{ diff: { path: "a", newText: lines(2_001) } }, NOT_ALL],
        [{ diff: { path: "a", newText: lines(9_000) } }, NOT_ALL],
        [{ diff: { path: "a", oldText: "a\r\n", newText: "a\n" } }, NOT_ALL],
        // "No changes" says nothing, as in Swift: also where the texts differ in what is drawn the same.
        [{ diff: { path: "a", oldText: "a\n", newText: "a\n" } }, NOT_ALL],
        [{ diff: { path: "a", oldText: "a\u200B\n", newText: "a<U+200B>\n" } }, NOT_ALL],
        [{ rawInput: "ls", diff: { path: "a", newText: "x" } }, NOT_ALL, { diffs: "hidden" }],
        [{ rawInput: "ls" }, "This chat has no details of what this would allow.", { toolCalls: "hidden" }],
    ]) {
        const chat = await placed(surfaces);
        chat.route(call("a", what), ask("p", "a"));
        assert.equal(chat.hint(), hint, JSON.stringify(what).slice(0, 60));
    }
});

test("the card says when the call is out of view, and brings its beginning into view", async () => {
    const chat = await placed();
    chat.route(call("a", { rawInput: "ls" }), ask("p", "a"));
    const { scroller } = chat;
    Object.assign(chat.cards()[0], { offsetTop: 300, offsetHeight: 900 });
    Object.assign(scroller, { scrollTop: 1_000, clientHeight: 400, scrollHeight: 1_400 });
    scroller.fire("scroll");
    assert.deepEqual([chat.hint(), chat.show.hidden], ["Not all of what this would allow is in view.", false]);
    chat.show.fire("click");
    assert.equal(scroller.scrollTop, 288);
    assert.equal(chat.show.hidden, false, "it is higher than the view");
    chat.cards()[0].offsetHeight = 300;
    scroller.fire("scroll");
    assert.deepEqual([scroller.scrollTop, chat.hint(), chat.show.hidden], [288, "", true]);
});

test("a transcript that a small window leaves no height has the call out of view", async () => {
    const chat = await placed();
    chat.route(call("a", { rawInput: "ls" }), ask("p", "a"));
    Object.assign(chat.cards()[0], { offsetTop: 12, offsetHeight: 100 });
    Object.assign(chat.scroller, { clientHeight: 400, scrollHeight: 400 });
    chat.scroller.fire("scroll"); // it goes to its end,
    chat.scroller.scrollTop = 0;  // which is here in a browser
    chat.scroller.fire("scroll");
    assert.equal(chat.hint(), "");
    chat.scroller.clientHeight = 0;
    chat.scroller.fire("scroll"); // as the browser tells of the new size
    assert.deepEqual([chat.hint(), chat.show.hidden], ["Not all of what this would allow is in view.", false]);
});

test("a question that does not fit can be scrolled by the keyboard, and the card says that it goes on", async () => {
    const chat = await placed();
    const question = one(chat.node, ".cv-permission-question");
    Object.assign(question, { scrollHeight: 500, clientHeight: 80 });
    chat.route(call("a", { rawInput: "ls" }), ask("p", "a"));
    assert.deepEqual([chat.hint(), question.tabIndex], ["The question is longer than what is in view.", 0]);
});

test("a call that comes after the question about it is unfolded too", async () => {
    const chat = await placed();
    chat.route(ask("p", "a"), call("a", { rawInput: "ls" }));
    assert.deepEqual([isOpen(chat.cards()[0]), chat.hint()], [true, ""]);
});

test("a call at the top of the view stays there when it is shown, and the end is not followed", async () => {
    const chat = await placed();
    const { scroller } = chat;
    chat.route(call("a", { rawInput: "ls" }), ask("p", "a"));
    const [card] = chat.cards();
    header(card).fire("click");
    Object.assign(card, { offsetTop: 612, offsetHeight: 900 });
    Object.assign(scroller, { scrollTop: 600, clientHeight: 400, scrollHeight: 1_000 });
    scroller.fire("scroll");
    scroller.scrollHeight = 1_500; // as it is once the card is unfolded
    chat.show.fire("click");
    assert.equal(scroller.scrollTop, 600);
});

test("the keyboard goes to the field from an option, also when it was not there before", async () => {
    const chat = await placed();
    chat.route(call("a", { rawInput: "ls" }), ask("p", "a"));
    chat.scheduler.advance(600);
    const [allow] = chat.options();
    allow.focus();
    allow.fire("click");
    assert.ok(document.activeElement === chat.field);
});

test("the sign of a running call is not made anew with each piece of its output", async () => {
    const chat = await placed();
    chat.route(call("a", { status: "in_progress", rawOutput: "1" }));
    const spinner = one(chat.root, ".cv-tool-status");
    chat.route(change("a", { rawOutput: "12" }));
    assert.ok(one(chat.root, ".cv-tool-status") === spinner);
});

test("a request with an id that waits takes the place of the first one, with its first moment", async () => {
    const chat = await placed();
    chat.route(call("a", { rawInput: "ls" }), ask("p", "a"), ask("q", "a"));
    chat.scheduler.advance(600);
    chat.route(ask("p", "a", { title: "May I do more?", options: [{ id: "all", name: "All", kind: "allow_always" }] }));
    assert.deepEqual([chat.question(), chat.options().map(textOf)], ["May I do more?", ["All"]]);
    chat.options()[0].fire("click");
    assert.deepEqual(chat.answers(), []);
    chat.scheduler.advance(600);
    chat.options()[0].fire("click");
    assert.deepEqual([chat.answers(), chat.question()], [[["p", "all"]], "May I q?"]);
    chat.route(ask("r", "a"), ask("r", "a", { title: "Again?" }));
    assert.deepEqual(chat.store.status.pendingPermissions.map(({ title }) => title), ["May I q?", "Again?"]);
});

test("Stop takes the requests away at once, and nothing answers them after the cancel", async () => {
    const chat = await placed();
    chat.route(call("a", { rawInput: "ls" }), ask("p", "a"), ask("q", "a"));
    chat.scheduler.advance(600);
    const [allow] = chat.options();
    chat.stop.fire("click", { detail: 1 });
    allow.fire("click");
    assert.deepEqual([chat.options().length, chat.question(), chat.transport.commands], [0, "", ["cancel"]]);
});

test("the card says so when the Markdown of the call does not show all of its text", async () => {
    const NOT_ALL = "What this would allow is not shown in full.";
    for (const [contentText, hint] of [
        ["Runs **all** the `tests`.", ""],
        ["See [the page](https://a.example).", NOT_ALL],
        ["Safe.\n\n[x]: rm -rf", NOT_ALL],
    ]) {
        const chat = await placed();
        chat.route(call("a", { contentText }), ask("p", "a"));
        assert.equal(chat.hint(), hint, contentText);
    }
    const chat = await placed();
    chat.route(call("a", { contentText: "a&#x202E;b" }), ask("p", "a"));
    assert.equal(textOf(one(chat.root, ".cv-richtext")), "a<U+202E>b", "an entity hides nothing either");
});
