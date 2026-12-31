// The rows of a transcript (src/view/ChatRows.js, ChatTranscriptView.js): what each item looks like, pictures, and how the view
// follows its end. When it scrolls: chat-scroll-pin.test.mjs. Between people: chat-dual.test.mjs.

import { test, beforeEach } from "node:test";
import assert from "node:assert/strict";
import { installChatPage, openTranscript, textOf } from "./chat-page.mjs";
import { LocalChatTransport } from "../src/LocalChatTransport.js";

let page;
beforeEach(() => { page = installChatPage(); });

const message = (id, text = id, role = "agent") => ({ type: "message", message: { id, role, text } });
const image = (url, more) => ({ type: "image", id: "i", role: "agent", image: { url, alt: "A chart", ...more } });
const start = (id) => ({ event: "messageStart", itemID: id, role: "agent" });
const delta = (itemID, text) => ({ event: "messageDelta", itemID, text });
const end = (itemID) => ({ event: "messageEnd", itemID, stopReason: "end_turn" });

/** A transcript with these properties. */
const placed = (properties, more) => openTranscript({ properties, ...more });

// MARK: - Rows

test("each item has its row, with the label and color of its role", async () => {
    const chat = await placed({ roles: { local: { tint: "Green" }, agent: { label: "Bot", tint: "nonsense" } } });
    chat.load(
        message("u", "Hello", "local"), message("a", "**Hi**"), { type: "system", id: "s", text: "A notice" }, { type: "error", id: "e", text: "No" },
        { type: "sessionEvent", sessionEvent: { id: "v", kind: "started", model: "M" } },
        { type: "thought", message: { id: "t", role: "agent", text: "hm" } },
        { type: "file", file: { id: "f", role: "remote", name: "a.txt", sizeBytes: 1 } },
    );
    assert.deepEqual(chat.texts(), ["YouHello", "BotHi", "A notice", "No", "Started with M", "Thoughts"]);
    const tints = chat.list.querySelectorAll(".cv-bubble").map(({ style }) => style.getPropertyValue("--cv-i-tint"));
    assert.deepEqual(tints, ["var(--cv-i-green)", ""]);
    assert.equal(chat.list.querySelectorAll("strong").length, 1);
    const [icon] = chat.list.querySelectorAll("svg");
    assert.deepEqual([icon.getAttribute("width"), icon.getAttribute("height")], ["1em", "1em"], "before there is a stylesheet");
});

test("the summary of a condensed session is folded under its line, in sections", async () => {
    const none = { establishedFacts: [], decisions: [], openThreads: [], userPreferences: [] };
    const event = (digest) => ({ type: "sessionEvent", sessionEvent: { id: "v", kind: "resumed", digest } });
    const chat = await placed();
    const headers = () => chat.list.querySelectorAll(".cv-disclosure-header");
    const sections = () => chat.list.querySelectorAll("section")
        .map(({ children: [title, list] }) => [textOf(title), ...list.children.map(textOf)]);
    chat.load(event({ ...none, summarizer: "x" }));
    assert.deepEqual([chat.texts(), headers().length], [["Resumed"], 0], "nothing to show");

    const digest = {
        summarizer: "Qwen", droppedTurns: 12, unresolvedIntent: "Ship <b>it</b>", establishedFacts: ["One", "**Two**"], decisions: ["Three"],
        openThreads: ["Four"], userPreferences: ["Five"],
    };
    chat.load(event(digest));
    assert.deepEqual(chat.texts(), ["Resumed - 12 earlier messages summarized by Qwen"]);
    assert.deepEqual([headers()[0].getAttribute("aria-expanded"), sections()], ["false", []]);
    headers()[0].fire("click");
    assert.deepEqual(sections(), [["Working on", "Ship <b>it</b>"], ["Established", "One", "**Two**"], ["Decisions", "Three"],
        ["Open threads", "Four"], ["Preferences", "Five"]]);
    assert.equal(chat.list.querySelectorAll("b, strong").length, 0, "it is text, and nothing else");
    headers()[0].fire("click");
    assert.deepEqual(sections(), []);

    chat.load(event({ ...none, unresolvedIntent: "", decisions: ["Three"] }));
    headers()[0].fire("click");
    assert.deepEqual(sections(), [["Decisions", "Three"]]);
});

test("without role labels there are none", async () => {
    const chat = await placed({ appearance: { showRoleLabels: false } });
    chat.load(message("a"), image("https://a.example/b.png"));
    assert.equal(chat.list.querySelectorAll(".cv-role").length, 0);
});

test("a streaming message changes in its row, and the other rows stay as they are", async () => {
    const chat = await placed();
    chat.load(message("a"));
    const [first] = chat.list.children;
    const document = first.querySelectorAll(".rt-document")[0];
    chat.route(start("m"));
    const [, second] = chat.list.children;
    assert.equal(textOf(second), "Agent\u2026");
    chat.route(delta("m", "# Ti"), delta("m", "tle"), end("m"));
    assert.deepEqual([chat.list.children[1] === second, textOf(second), second.querySelectorAll("h1").length], [true, "AgentTitle", 1]);
    assert.ok(chat.list.children[0] === first && first.querySelectorAll(".rt-document")[0] === document);
});

test("a change of something else leaves the text alone, so that a selection stays", async () => {
    const chat = await placed();
    chat.load({ type: "message", message: { id: "u", role: "local", text: "x", status: "sending" } });
    const [before] = chat.list.querySelectorAll(".rt-document");
    chat.route({ event: "messageStatusChanged", itemID: "u", status: "sent" });
    assert.ok(chat.list.querySelectorAll(".rt-document")[0] === before);
});

test("rows are put in, taken out and exchanged where their items are", async () => {
    const chat = await placed({}, { capabilities: ["messageIdentity"] });
    chat.load(message("c"), message("d"));
    chat.route({ event: "historyPage", hasMore: false, items: [message("a"), message("b")] });
    assert.deepEqual(chat.texts(), ["Agenta", "Agentb", "Agentc", "Agentd"]);
    chat.route({ event: "messageIDConfirmed", localID: "b", serverID: "d" });
    assert.deepEqual(chat.texts(), ["Agenta", "Agentc", "Agentd"]);
    chat.route({ event: "messageReceived", message: { id: "c", role: "local", text: "mine" } });
    assert.deepEqual(chat.texts(), ["Agenta", "Youmine", "Agentd"]);
    chat.load(message("z"));
    assert.deepEqual(chat.texts(), ["Agentz"]);
});

test("what a model writes is text, and its links follow the policy", async () => {
    const allowsLink = (address) => !address.startsWith("tel:");
    const chat = await placed({}, { allowsLink });
    chat.load(
        message("a", "<img src=x onerror=alert(1)> [bad](javascript:alert(1)) [web](https://a.example/) [call](tel:123)"),
        { type: "system", id: "s", text: "<b>bold</b>" },
    );
    assert.equal(chat.list.querySelectorAll("img, b").length, 0);
    assert.match(chat.texts()[1], /<b>bold<\/b>/);
    const links = chat.list.querySelectorAll("a").map((link) => link.getAttribute("href"));
    assert.deepEqual(links, ["https://a.example/", null]);
});

test("a host that fails to judge a link is reported once, however often its message is drawn", async () => {
    const chat = await placed({}, { allowsLink() { throw new TypeError("https://a.example/"); } });
    chat.load(message("a", "[web](https://a.example/)"));
    chat.load(message("a", "[web](https://a.example/)"), message("b"));
    assert.equal(chat.logger.warningCount(), 1);
    assert.equal(chat.logger.warned("a.example"), false);
});

test("a sign of waiting comes after two seconds, stays the last row, and goes with the first word", async () => {
    const { store, route, scheduler, list } = await placed();
    const isWaiting = () => list.children.map((row) => row.querySelectorAll(".cv-spinner").length === 1);
    store.send("one");
    scheduler.advance(1_999);
    assert.deepEqual(isWaiting(), [false]);
    scheduler.advance(1);
    assert.deepEqual(isWaiting(), [false, true]);
    const [spinner] = list.querySelectorAll(".cv-spinner");
    assert.deepEqual([spinner.getAttribute("role"), spinner.getAttribute("aria-label")], ["progressbar", "Waiting for an answer"]);
    store.addFromHost(message("b"));
    assert.deepEqual(isWaiting(), [false, false, true]);
    route(start("m"), delta("m", "Hi"));
    assert.deepEqual(isWaiting(), [false, false, false]);
    route(end("m"));
    store.send("two");
    scheduler.advance(1_000);
    store.close();
    scheduler.advance(5_000);
    assert.equal(isWaiting().includes(true), false);
});

// MARK: - Pictures

const pictures = ({ list }) => list.querySelectorAll("img").map((node) => node.src);

test("a picture sent as a message is asked for at once under automatic, as one in a message's text", async () => {
    for (const remoteImages of [undefined, "automatic"]) {
        const chat = await placed({ remoteImages });
        chat.load(image("https://pictures.example/a.png?who=me", { pixelWidth: 480, pixelHeight: 320 }));
        assert.equal(chat.list.querySelectorAll("button").length, 0, String(remoteImages));
        const [picture] = page.images();
        assert.deepEqual([picture.src, picture.getAttribute("referrerpolicy")], ["https://pictures.example/a.png?who=me", "no-referrer"]);
        picture.fire("load");
        assert.equal(pictures(chat).length, 1);
        page = installChatPage();
    }
});

test("under on-click no picture is asked for before the reader's click", async () => {
    for (const remoteImages of ["on-click", "nonsense"]) {
        const chat = await placed({ remoteImages });
        chat.load(image("https://pictures.example/a.png?who=me", { pixelWidth: 480, pixelHeight: 320 }));
        assert.deepEqual(page.images().length, 0, String(remoteImages));
        assert.match(chat.texts()[0], /A chart.*pictures\.example/);
        const [button] = chat.list.querySelectorAll("button");
        button.fire("click");
        assert.deepEqual(pictures(chat), []);
        const [picture] = page.images();
        assert.deepEqual([picture.src, picture.getAttribute("referrerpolicy")], ["https://pictures.example/a.png?who=me", "no-referrer"]);
        picture.fire("load");
        assert.equal(pictures(chat).length, 1);
        page = installChatPage();
    }
});

test("with never there is nothing to click, and a picture in the data needs no click", async () => {
    const chat = await placed({ remoteImages: "never" });
    chat.load(image("https://pictures.example/a.png"));
    assert.equal(chat.list.querySelectorAll("button").length, 0);
    chat.load(image("data:image/png;base64,AAAA"));
    assert.equal(page.images().length, 1);
});

test("an image in a message follows remoteImages, and one in a file of the computer is never loaded", async () => {
    for (const [remoteImages, count] of [["automatic", 1], ["on-click", 0], ["never", 0]]) {
        const chat = await placed({ remoteImages });
        chat.load(message("a", "![x](https://a.example/b.png) ![y](file://server/share/c.png)"), image("file://server/share/d.png"));
        const loaded = page.images().map(({ src }) => src);
        assert.deepEqual(loaded, count === 1 ? ["https://a.example/b.png"] : [], remoteImages);
        page = installChatPage();
    }
});

test("the host's remoteImageRule answers for single pictures, and is not asked about a file", async () => {
    const asked = [];
    const remoteImageRule = (address) => {
        asked.push(address);
        if (address.startsWith("https://known.example/")) return "automatic";
        if (address.startsWith("https://refused.example/")) return "never";
        if (address.startsWith("https://odd.example/")) return "always";
        return undefined;
    };
    const chat = await placed({ remoteImages: "on-click" }, { remoteImageRule });
    chat.load(message("a", "![x](https://known.example/a.png) ![y](https://other.example/b.png) ![z](https://refused.example/c.png) ![o](https://odd.example/d.png) ![f](file://server/share/e.png)"),
        { ...image("https://known.example/f.png"), id: "i1" }, { ...image("https://other.example/g.png"), id: "i2" });
    assert.deepEqual(page.images().map(({ src }) => src), ["https://known.example/a.png", "https://known.example/f.png"]);
    assert.ok(asked.every((address) => address.startsWith("https://")), asked.join(" "));
    // The refused one has nothing to click; the other, the odd one and the second picture message wait for a click.
    assert.equal(chat.list.querySelectorAll("button").length, 3);
    page = installChatPage();

    const never = await placed({ remoteImages: "never" }, { remoteImageRule: () => "always" });
    never.load(message("a", "![x](https://known.example/a.png)"));
    assert.equal(page.images().length, 0, "an answer that is no name does not loosen never");
    assert.equal(never.list.querySelectorAll("button").length, 0);
    page = installChatPage();
});

test("the picture of the local transport waits for a click under on-click", async () => {
    const chat = await placed({ remoteImages: "on-click" });
    chat.store.attach(new LocalChatTransport({ logger: chat.logger, settings: { chunkMs: 0 } }));
    chat.store.send("an image please");
    await new Promise((resolve) => setTimeout(resolve, 30));
    assert.match(chat.texts().at(-1), /picsum\.photos/);
    assert.equal(page.images().length, 0);
    chat.store.close();
});

test("a picture stays as it is when something else about it changes", async () => {
    const chat = await placed({ remoteImages: "on-click" }, { capabilities: ["reactions"] });
    const url = "https://pictures.example/a.png";
    chat.load(image(url));
    chat.list.querySelectorAll("button")[0].fire("click");
    page.images()[0].fire("load");
    const [before] = chat.list.querySelectorAll(".cv-picture");
    chat.route({ event: "reactionsChanged", itemID: "i", reactions: [{ emoji: "x", count: 1, mine: false }] });
    assert.ok(chat.list.querySelectorAll(".cv-picture")[0] === before);
    chat.route({ event: "imageAdded", item: { id: "i", role: "agent", image: { url: "https://pictures.example/b.png", alt: "Another" } } });
    assert.match(chat.texts()[0], /Another/);
});

// MARK: - The end

/** Gives the transcript these sizes, as after a layout, and lets the element see them. */
function sized({ scroller }, sizes) {
    Object.assign(scroller, sizes);
    page.resized(scroller);
}

test("the transcript opens at its end, stops there when the reader scrolls up, and the button leads back", async () => {
    const chat = await placed();
    chat.load(message("a"));
    sized(chat, { clientHeight: 100, scrollHeight: 500, scrollTop: 0 });
    assert.equal(chat.scroller.scrollTop, 500);
    chat.scroller.scrollTop = 200;
    chat.scroller.fire("scroll");
    assert.equal(chat.latest.classList.contains("cv-latest-shown"), true);
    sized(chat, { scrollHeight: 900 });
    assert.equal(chat.scroller.scrollTop, 200);
    chat.latest.fire("click");
    assert.deepEqual([chat.scroller.scrollTop, chat.latest.classList.contains("cv-latest-shown")], [900, false]);
});

test("a place that the browser forgets is found again, after a move and after a time out of sight", async () => {
    const chat = await placed();
    sized(chat, { clientHeight: 100, scrollHeight: 500, scrollTop: 0 });
    chat.scroller.scrollTop = 200;
    chat.scroller.fire("scroll");
    chat.scroller.scrollTop = 0;
    chat.view.placed();
    assert.equal(chat.scroller.scrollTop, 200);
    sized(chat, { clientHeight: 0, scrollTop: 0 });
    sized(chat, { clientHeight: 100 });
    assert.equal(chat.scroller.scrollTop, 200);
    chat.latest.fire("click");
    chat.scroller.scrollTop = 0;
    chat.view.placed();
    assert.equal(chat.scroller.scrollTop, 500);
});

test("a message counts as read when it is in view, in a page that is in front", async () => {
    const isRead = async ({ isHidden = false, isScrolledUp = false }) => {
        const chat = await placed({}, { capabilities: ["readReceipts"] });
        chat.store.people.setActive(!isHidden);
        sized(chat, { clientHeight: 100, scrollHeight: 500, scrollTop: 0 });
        if (isScrolledUp) {
            chat.scroller.scrollTop = 200;
            chat.scroller.fire("scroll");
        }
        chat.route({ event: "messageReceived", message: { id: "a", role: "remote", text: "Hi" } });
        chat.scheduler.advance(2_000);
        const before = chat.transport.commands.includes("markRead");
        chat.latest.fire("click");
        chat.store.people.setActive(true);
        chat.scheduler.advance(2_000);
        return [before, chat.transport.commands.includes("markRead")];
    };
    assert.deepEqual(await isRead({}), [true, true]);
    assert.deepEqual(await isRead({ isHidden: true }), [false, true]);
    assert.deepEqual(await isRead({ isScrolledUp: true }), [false, true]);
});

test("nothing counts as read in a transcript that is not shown, and it does once it is", async () => {
    const chat = await placed({}, { capabilities: ["readReceipts"] });
    chat.store.people.setActive(true);
    const receive = (id) => {
        chat.route({ event: "messageReceived", message: { id, role: "remote", text: "Hi" } });
        chat.scheduler.advance(2_000);
        return chat.transport.sent.filter(({ command }) => command === "markRead").map(({ upToItemID }) => upToItemID);
    };
    assert.deepEqual(receive("a"), [], "it was never shown");
    sized(chat, { clientHeight: 100, scrollHeight: 500, scrollTop: 0 });
    assert.deepEqual(receive("b"), ["b"]);
    sized(chat, { clientHeight: 0, scrollTop: 0 });
    assert.deepEqual(receive("c"), ["b"]);
    chat.load({ type: "message", message: { id: "d", role: "remote", text: "Another conversation" } });
    assert.deepEqual(receive("e"), ["b"]);
    sized(chat, { clientHeight: 100 });
    chat.scheduler.advance(2_000);
    assert.equal(chat.transport.sent.at(-1).upToItemID, "e");
});

test("what is read stays in its place in a browser that does not see to it, also inside a message", async (t) => {
    globalThis.CSS = { supports: () => false };
    t.after(() => { delete globalThis.CSS; });
    const chat = await placed();
    chat.load(message("a"), message("b", "one\n\ntwo\n\nthree"));
    const [first, second] = chat.list.children;
    const [, two] = second.querySelectorAll("p");
    const place = { list: 0, first: [0, 100], second: [100, 500], two: [250, 300] };
    const boxOf = (name) => () => {
        const [top, bottom] = place[name].map((y) => y - chat.scroller.scrollTop);
        return { top, bottom, height: bottom - top };
    };
    chat.scroller.getBoundingClientRect = () => ({ top: 0 });
    chat.list.getBoundingClientRect = () => ({ top: -chat.scroller.scrollTop });
    const nothing = () => ({ top: 0, bottom: 0, height: 0 });
    const inside = (node) => node.children.forEach((child) => { child.getBoundingClientRect = nothing; inside(child); });
    inside(chat.list);
    first.getBoundingClientRect = boxOf("first");
    for (let node = second; node !== two; node = node.children.find((child) => child.contains(two))) node.getBoundingClientRect = boxOf("second");
    two.getBoundingClientRect = boxOf("two");
    sized(chat, { clientHeight: 100, scrollHeight: 1_000, scrollTop: 0 });
    chat.scroller.scrollTop = 260;
    chat.scroller.fire("scroll");
    Object.assign(place, { two: [290, 340], second: [100, 540] }); // an image above, in the same message
    sized(chat, { scrollHeight: 1_040 });
    assert.equal(chat.scroller.scrollTop, 300);
    Object.assign(place, { first: [0, 150], second: [150, 590], two: [340, 390] });
    sized(chat, { scrollHeight: 1_090 });
    assert.equal(chat.scroller.scrollTop, 350);
    two.remove(); // drawn anew, as with each word of an answer: its row counts
    Object.assign(place, { first: [0, 170], second: [170, 700] });
    sized(chat, { scrollHeight: 1_200 });
    assert.equal(chat.scroller.scrollTop, 370);
});

test("the browser keeps the place of a reader further up, and not at the end", async () => {
    const chat = await placed();
    const isAnchored = () => chat.scroller.classList.contains("cv-scroller-anchored");
    sized(chat, { clientHeight: 100, scrollHeight: 500, scrollTop: 0 });
    assert.equal(isAnchored(), false);
    chat.scroller.scrollTop = 200;
    chat.scroller.fire("scroll");
    assert.equal(isAnchored(), true);
    chat.latest.fire("click");
    assert.equal(isAnchored(), false);
});

test("the button to the end hands the keyboard to the transcript, and takes it from nothing else", async () => {
    const chat = await placed();
    const other = document.body.appendChild(document.createElement("textarea"));
    const focusAfterClick = (from) => {
        from.focus();
        chat.latest.fire("click");
        return document.activeElement;
    };
    assert.ok(focusAfterClick(chat.latest) === chat.scroller);
    assert.ok(focusAfterClick(other) === other);
    // A browser moves the focus to a button that is pressed, unless it is told not to.
    assert.equal(chat.latest.fire("mousedown").defaultPrevented, true);
});

test("another conversation is shown at its end", async () => {
    const chat = await placed();
    chat.load(message("a"));
    sized(chat, { clientHeight: 100, scrollHeight: 500, scrollTop: 0 });
    chat.scroller.scrollTop = 10;
    chat.scroller.fire("scroll");
    chat.load(message("b"));
    assert.equal(chat.scroller.scrollTop, 500);
    await null;
    assert.equal(chat.latest.classList.contains("cv-latest-shown"), false);
});

test("an image in a streaming message is asked for once, also when it fails, and stays in its place", async () => {
    const chat = await placed();
    const flushed = () => chat.scheduler.advance(60); // streamed text is drawn every 50 ms
    chat.route(start("m"), delta("m", "![x](https://a.example/b.png) ![x](https://a.example/b.png) one"));
    flushed();
    const images = () => page.images();
    assert.equal(images().length, 2);
    images()[0].fire("error");
    for (const word of [" two", " three"]) {
        chat.route(delta("m", word));
        flushed();
    }
    chat.route(end("m"));
    assert.match(chat.texts()[0], /one two three$/);
    assert.equal(images().length, 2, "not asked for again with each word");
    assert.equal(chat.list.querySelectorAll("img").length, 0, "the one that failed shows its box, and the other is still loading");
    images()[1].fire("load");
    assert.equal(chat.list.querySelectorAll("img").length, 1);
});


test("in a disabled chat no link opens, and it does afterwards", async () => {
    const chat = await placed();
    chat.ctx.enabled.isEnabled = false;
    chat.load(message("a", "[web](https://a.example/)"));
    const [link] = chat.list.querySelectorAll("a");
    assert.equal(link.fire("click").defaultPrevented, true);
    chat.ctx.enabled.isEnabled = true;
    assert.equal(link.fire("click").defaultPrevented, false);
});

test("the links of a chat that is disabled are not in the order of Tab, also one that comes later", async () => {
    const chat = await placed({}, {});
    chat.load(message("a", "[web](https://a.example/)"));
    const tabs = () => chat.all(".cv-link").map((link) => link.getAttribute("tabindex"));
    chat.ctx.enabled.isEnabled = false;
    assert.deepEqual(tabs(), ["-1"]);
    chat.store.state.append(message("b", "[web](https://b.example/)"));
    assert.deepEqual(tabs(), ["-1", "-1"]);
    chat.ctx.enabled.isEnabled = true;
    assert.deepEqual(tabs(), [null, null]);
});
