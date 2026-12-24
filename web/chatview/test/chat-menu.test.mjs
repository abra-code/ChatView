// The menus of a chat (src/view/ChatMenu.js) and where they stand (src/view/ChatMenuPlace.js).

import { beforeEach, test } from "node:test";
import assert from "node:assert/strict";
import { TestScheduler } from "./chat-scheduler.mjs";
import { all, at, click, inShadowRoot, installPage, key, moveTo, send, words } from "./view-page.mjs";
import { ChatEnabled } from "../src/ChatEnabled.js";
import { ChatMenu } from "../src/view/ChatMenu.js";
import { isOnTheWay, menuPlace, submenuPlace } from "../src/view/ChatMenuPlace.js";

let page;
beforeEach(() => { page = installPage(); });

/**
 * A menu of React with a submenu, Reply, Edit, Copy and Delete, opened from a button that has the keyboard. Each row is 20 high,
 * the menu 100 wide at 100, 100 and the submenu at its right.
 */
function open(options = {}) {
    const enabled = new ChatEnabled();
    const chat = page.body.appendChild(enabled.node);
    const before = chat.appendChild(document.createElement("button"));
    before.focus();
    const told = [];
    const seenAround = [];
    for (const type of ["keydown", "click", "pointerdown", "mousedown", "contextmenu"]) chat.addEventListener(type, () => seenAround.push(type));
    const run = (name) => ({ title: name, run: () => told.push(name) });
    const entries = [
        { title: "React", entries: ["A", "B", "C"].map(run), isRow: true },
        run("Reply"), run("Edit"), run("Copy"), { ...run("Delete"), isDestructive: true },
    ];
    const scheduler = new TestScheduler();
    const menu = new ChatMenu({
        enabled, entries, label: "Actions", anchor: { left: 100, top: 100, right: 100, bottom: 100 }, scheduler,
        onClose: (reason) => told.push(reason.isFocusLost ? "closed, lost" : "closed"), ...options,
    });
    const layer = () => all(chat, "cv-layer")[0];
    const panels = () => all(chat, "cv-menu");
    const rows = (index = 0) => panels()[index].children.flatMap((node) => (node.localName === "button" ? [node] : node.children));
    const lay = () => panels().forEach((panel, index) => {
        at(panel, 100 + 100 * index, 100, 100, 100);
        rows(index).forEach((row, place) => at(row, 100 + 100 * index, 100 + 20 * place, 100, 20));
    });
    const row = (title) => { lay(); return panels().flatMap((_, index) => rows(index)).find((node) => node.textContent === title); };
    return {
        enabled, chat, before, told, seenAround, scheduler, menu, layer, panels, rows, row,
        isSubmenuOpen: () => panels().length === 2,
        /** The rows with the mark, that of the menu first. */
        marked: () => words(all(chat, "cv-menu-current")),
        focused() {
            const node = document.activeElement;
            if (node === before) return "before";
            return panels().includes(node) ? "menu" : node.textContent;
        },
    };
}

// MARK: - What a screen reader is told

test("the roles and names", () => {
    const { panels, rows } = open();
    const get = (node, ...names) => names.map((name) => node.getAttribute(name));
    assert.deepEqual(get(panels()[0], "role", "aria-label"), ["menu", "Actions"]);
    assert.deepEqual(words(rows()), ["React", "Reply", "Edit", "Copy", "Delete"]);
    const seen = rows().slice(0, 2).map((row) => get(row, "role", "aria-haspopup", "aria-expanded"));
    assert.deepEqual(seen, [["menuitem", "menu", "false"], ["menuitem", null, null]]);
    key("Home");
    key("ArrowRight");
    assert.deepEqual([get(rows()[0], "aria-expanded"), get(panels()[1], "role", "aria-label")], [["true"], ["menu", "React"]]);
});

test("choices of which one is made", () => {
    const { rows } = open({ entries: [{ title: "Fast", isChecked: false, run() {} }, { title: "Best", isChecked: true, run() {} }] });
    assert.deepEqual(rows().map((row) => [row.getAttribute("role"), row.getAttribute("aria-checked"), all(row, "svg").length]),
        [["menuitemradio", "false", 0], ["menuitemradio", "true", 1]]);
});

test("a screen reader opens and chooses with clicks that have no press", () => {
    const { rows, row, told, focused } = open({ focus: "first" });
    assert.equal(focused(), "React");
    send(rows()[0], "click");
    assert.equal(focused(), "A");
    send(row("B"), "click");
    assert.deepEqual([told, focused()], [["closed", "B"], "before"]);
    const other = open();
    send(other.layer(), "click");
    assert.deepEqual(other.told, ["closed"]);
});

// MARK: - The keyboard

test("the arrows, Home and End go through the rows, and round", () => {
    const { focused, marked, panels } = open();
    const seen = (name) => { key(name); return focused(); };
    assert.deepEqual([focused(), marked()], ["menu", []], "opened with the mouse, no row is chosen");
    assert.equal(seen("ArrowUp"), "Delete");
    assert.deepEqual(["ArrowDown", "ArrowDown", "End", "ArrowUp", "Home", "ArrowUp", "PageUp", "PageDown"].map(seen),
        ["React", "Reply", "Delete", "Copy", "React", "Delete", "React", "Delete"]);
    assert.deepEqual([marked(), panels().length], [["Delete"], 1]);
    assert.equal(seen("ArrowRight"), "Delete", "it has no submenu");
});

test("Return and Space choose, and the keyboard goes back first", () => {
    for (const name of ["Enter", " "]) {
        let atRun;
        const { focused, before, told, layer } = open({ focus: "first", entries: [{ title: "Edit", run() { atRun = document.activeElement; } }] });
        assert.equal(key(name).defaultPrevented, true);
        assert.ok(atRun === before);
        assert.deepEqual([told, focused(), layer()], [["closed"], "before", undefined]);
    }
    const none = open();
    key("Enter");
    assert.equal(none.menu.isOpen, true, "without a row there is nothing to choose");
});

test("a held key does one thing", () => {
    const { focused, told, seenAround, isSubmenuOpen } = open({ focus: "first" });
    key("Enter", { repeat: true }); // the one that has opened the menu
    assert.deepEqual([focused(), isSubmenuOpen()], ["React", false]);
    key("ArrowDown");
    key("ArrowDown", { repeat: true });
    assert.equal(focused(), "Edit", "but the arrows go on");
    key("Enter");
    key("Enter", { repeat: true }); // it would open the menu again from the message
    assert.deepEqual([told, seenAround], [["closed", "Edit"], []]);
    send(document.activeElement, "keyup", { key: "Enter" });
    key("Enter");
    assert.deepEqual(seenAround, ["keydown"]);
    assert.equal(page.count(), 0);
});

test("a submenu opens with the arrow toward it, Return and Space, and closes with the other arrow", () => {
    for (const [direction, into, out] of [["ltr", "ArrowRight", "ArrowLeft"], ["rtl", "ArrowLeft", "ArrowRight"]]) {
        page = installPage();
        document.direction = direction;
        const { focused, marked, isSubmenuOpen, rows } = open({ focus: "first" });
        key(out);
        assert.deepEqual([focused(), isSubmenuOpen()], ["React", false]);
        for (const name of [into, "Enter", " "]) {
            key(name);
            assert.deepEqual([focused(), marked()], ["A", ["React", "A"]], name);
            key("ArrowUp");
            assert.equal(focused(), "C");
            key(out);
            assert.deepEqual([focused(), isSubmenuOpen(), rows()[0].getAttribute("aria-expanded")], ["React", false, "false"]);
        }
    }
});

test("each Escape closes one thing, and nothing around the menu sees it", () => {
    const { focused, isSubmenuOpen, menu, seenAround, told } = open({ focus: "first" });
    key("ArrowRight");
    key("Escape");
    assert.deepEqual([focused(), isSubmenuOpen(), menu.isOpen], ["React", false, true]);
    key("Escape", { repeat: true });
    assert.equal(menu.isOpen, true);
    assert.equal(key("Escape").defaultPrevented, true);
    assert.deepEqual([focused(), menu.isOpen, told, seenAround], ["before", false, ["closed"], []]);
});

test("Tab closes the menu, and goes nowhere", () => {
    const { focused, menu } = open({ focus: "first" });
    key("ArrowRight");
    assert.equal(key("Tab").defaultPrevented, true);
    assert.deepEqual([focused(), menu.isOpen], ["before", false]);
});

test("letters go to the row that begins with them", () => {
    const names = ["Reply", "Edit", "\u00C9clair", "Export all", "Export it", "New York"];
    const { focused, scheduler } = open({ entries: names.map((title) => ({ title, run() {} })) });
    const typed = (text) => { for (const letter of text) key(letter); const found = focused(); scheduler.advance(1000); return found; };
    assert.equal(typed("e"), "Edit");
    assert.equal(typed("E"), "\u00C9clair", "the next one, without case and accents");
    assert.equal(typed("eee"), "Edit", "the same letter goes on, and round");
    assert.equal(typed("ex"), "Export all");
    assert.equal(typed("export i"), "Export it", "a space belongs to a word that was begun");
    assert.equal(typed("z"), "Export it");
    assert.equal(typed("new y"), "New York");
});

test("the keys of the browser stay with it, and no other key goes to the chat", () => {
    const { seenAround, focused } = open();
    for (const more of [{ metaKey: true }, { ctrlKey: true }, { altKey: true }, { isComposing: true }]) {
        assert.equal(key("r", more).defaultPrevented, false);
    }
    assert.equal(key("F5").defaultPrevented, false);
    seenAround.length = 0;
    for (const name of ["x", "ArrowDown", "Backspace", "Enter"]) assert.equal(key(name).defaultPrevented, true);
    assert.deepEqual([seenAround, focused()], [[], "A"]);
});

test("after a finger the keyboard stays in the text, and the keys still go to the menu", () => {
    const { focused, menu } = open({ focus: "none" });
    assert.equal(focused(), "before");
    assert.equal(key("a").defaultPrevented, true);
    key("Escape");
    assert.deepEqual([focused(), menu.isOpen], ["before", false]);
});

// MARK: - The mouse and the finger

test("a press beside the menu closes it, and does nothing else", () => {
    for (const pointerType of ["mouse", "touch"]) {
        const { chat, layer, panels, told, seenAround, scheduler, focused } = open();
        const isPrevented = [];
        for (const type of ["touchend", "contextmenu", "mousedown"]) {
            layer().addEventListener(type, (event) => isPrevented.push(event.defaultPrevented));
        }
        send(layer(), "pointerdown", { pointerType, pointerId: 1, buttons: 1 });
        assert.deepEqual([panels().length, told, focused()], [0, ["closed"], "before"], "when the press begins");
        assert.ok(layer(), "the layer waits for the end of the press");
        send(layer(), "mousedown", { pointerType });
        send(layer(), "pointermove", { pointerType, buttons: 1 });
        send(layer(), "pointerup", { pointerType });
        send(layer(), "touchend", { pointerType });
        send(layer(), "click", { pointerType, detail: 1 });
        send(layer(), "contextmenu", { pointerType });
        assert.deepEqual([told, seenAround, isPrevented], [["closed"], [], [true, true, true]]);
        scheduler.advance(50);
        assert.equal(layer(), undefined);
        assert.equal(chat.children.length, 1);
    }
    const lost = open();
    send(lost.layer(), "pointerdown", { pointerId: 1, buttons: 1 });
    send(lost.layer(), "pointermove", { pointerType: "mouse", buttons: 0 });
    assert.equal(lost.layer(), undefined, "the end of the press was not told");
    assert.equal(page.count(), 0);
});

test("a click chooses, and one between the rows does nothing", () => {
    for (const pointerType of ["mouse", "touch"]) {
        const { told, row, panels, menu } = open();
        click(panels()[0], { pointerType });
        assert.equal(menu.isOpen, true);
        click(row("Copy"), { pointerType });
        assert.deepEqual(told, ["closed", "Copy"]);
    }
});

test("the mark follows the mouse, and goes with it", () => {
    const { row, panels, layer, marked, focused } = open();
    moveTo(row("Edit"));
    assert.deepEqual([marked(), focused()], [["Edit"], "Edit"]);
    key("ArrowDown");
    moveTo(row("Edit")); // the pointer rests where it was
    assert.deepEqual(marked(), ["Copy"]);
    moveTo(row("Edit"), { x: 151, y: 151 });
    assert.deepEqual(marked(), ["Edit"]);
    moveTo(layer(), { x: 500, y: 500 });
    assert.deepEqual([marked(), focused()], [[], "menu"]);
    send(panels()[0], "pointermove", { pointerType: "touch", clientX: 150, clientY: 150 });
    assert.deepEqual(marked(), []);
});

test("a press that has opened the menu goes on: let go over a row, and it is chosen", () => {
    const held = open();
    send(held.layer(), "pointerup", { pointerType: "mouse" }); // at once, as a click with the right button
    assert.equal(held.menu.isOpen, true);
    moveTo(held.row("Edit"));
    send(held.row("Edit"), "pointerup", { pointerType: "mouse" });
    assert.deepEqual(held.told, ["closed", "Edit"]);
    assert.ok(held.layer(), "the end of this press is no click on what is behind");
    held.scheduler.advance(50);
    assert.equal(held.layer(), undefined);
    const still = open();
    send(still.row("React"), "pointerup", { pointerType: "mouse" }); // the menu came under the pointer
    assert.deepEqual([still.told, still.isSubmenuOpen()], [[], false]);
});

test("a submenu opens where the pointer rests, and stays on the way there", () => {
    const { row, scheduler, isSubmenuOpen, marked, layer, told } = open();
    moveTo(row("React"));
    scheduler.advance(149);
    assert.equal(isSubmenuOpen(), false);
    scheduler.advance(1);
    assert.deepEqual([isSubmenuOpen(), marked()], [true, ["React"]]);
    click(row("React"));
    assert.equal(isSubmenuOpen(), true, "a click does not close what the pointer has opened");
    row("A");
    moveTo(row("Reply"), { x: 170, y: 125 }); // to the right and down, toward C
    assert.deepEqual([isSubmenuOpen(), marked()], [true, ["React"]]);
    moveTo(row("C"));
    assert.deepEqual(marked(), ["React", "C"]);
    moveTo(row("React"));
    assert.deepEqual([isSubmenuOpen(), marked()], [true, ["React"]], "and back");
    moveTo(row("Reply"), { x: 140, y: 125 });
    assert.equal(isSubmenuOpen(), false, "to the left is not on the way");
    moveTo(row("React"));
    scheduler.advance(150);
    row("A");
    moveTo(row("Reply"), { x: 170, y: 125 });
    scheduler.advance(300);
    assert.deepEqual([isSubmenuOpen(), marked()], [false, ["Reply"]], "it rests on the other row");
    moveTo(row("React"));
    scheduler.advance(150);
    row("A");
    moveTo(layer(), { x: 20, y: 20 });
    assert.deepEqual([isSubmenuOpen(), marked()], [true, ["React"]]);
    click(row("B"));
    assert.deepEqual(told, ["closed", "B"]);
});

test("a finger opens a submenu and closes it", () => {
    const { row, isSubmenuOpen, told } = open({ focus: "none" });
    click(row("React"), { pointerType: "touch" });
    assert.equal(isSubmenuOpen(), true);
    click(row("React"), { pointerType: "touch" });
    assert.equal(isSubmenuOpen(), false);
    click(row("React"), { pointerType: "touch" });
    click(row("C"), { pointerType: "touch" });
    assert.deepEqual(told, ["closed", "C"]);
});

test("a compact menu has a submenu that asks for it in a row", () => {
    const { panels, rows, focused, told } = open({ isCompact: true, focus: "first" });
    const [group] = panels()[0].children;
    assert.deepEqual([group.getAttribute("role"), group.getAttribute("aria-label"), words(group.children)], ["group", "React", ["A", "B", "C"]]);
    assert.deepEqual(words(rows()), ["A", "B", "C", "Reply", "Edit", "Copy", "Delete"]);
    const seen = (name) => { key(name); return focused(); };
    assert.deepEqual(["ArrowRight", "ArrowRight", "ArrowRight", "ArrowDown", "ArrowUp", "ArrowLeft"].map(seen), ["B", "C", "C", "Reply", "C", "B"]);
    key("Enter");
    assert.deepEqual(told, ["closed", "B"]);
});

test("a compact menu above its message has the first entry at the lower end", () => {
    const above = { left: 100, top: 700, right: 300, bottom: 790 };
    const chat = document.createElement("div");
    page.body.append(chat);
    const { createElement } = document;
    document.createElement = (tag) => at(createElement(tag), 0, 0, 250, 230);
    for (const [isCompact, anchor, expected] of [
        [true, above, ["Delete", "Copy", "Edit", "Reply", "A", "B", "C"]],
        [true, { ...above, top: 0, bottom: 20 }, ["A", "B", "C", "Reply", "Edit", "Copy", "Delete"]],
        [false, above, ["React", "Reply", "Edit", "Copy", "Delete"]],
    ]) {
        const { rows, focused, menu } = open({ isCompact, anchor, focus: "first" });
        assert.deepEqual(words(rows()), expected);
        assert.equal(focused(), isCompact ? "A" : "React");
        key("ArrowUp");
        assert.equal(focused(), isCompact && anchor === above ? "Reply" : "Delete", "the arrows go as the eye does");
        menu.close();
    }
});

test("the wheel moves nothing behind the menu, and a long menu itself", () => {
    const { layer, panels, seenAround } = open();
    const [panel] = panels();
    const isPrevented = (node, type) => send(node, type).defaultPrevented;
    assert.deepEqual(["wheel", "touchmove"].flatMap((type) => [isPrevented(layer(), type), isPrevented(panel, type)]), [true, true, true, true]);
    at(panel, 100, 100, 100, 60);
    panel.scrollHeight = 100;
    assert.deepEqual([isPrevented(layer(), "wheel"), isPrevented(panel, "wheel"), seenAround], [true, false, []]);
});

// MARK: - Its end

test("it is closed from outside, with all it listens to, and tells of it once", () => {
    for (const close of [({ menu }) => menu.close(), () => page.tellWindow("blur")]) {
        const chat = open({ focus: "first" });
        key("ArrowRight");
        assert.ok(page.count() > 0);
        close(chat);
        chat.menu.close();
        send(document.body, "keyup"); // of the key that is down
        assert.deepEqual([chat.told, chat.focused(), chat.layer(), page.count(), chat.scheduler.waiting], [["closed"], "before", undefined, 0, []]);
    }
});

test("what the keyboard was on is gone meanwhile", () => {
    const lost = open();
    lost.before.remove();
    lost.menu.close();
    assert.deepEqual(lost.told, ["closed, lost"]);
    assert.ok(document.activeElement === document.body);
    const elsewhere = open({ focus: "none" });
    elsewhere.menu.close();
    assert.deepEqual(elsewhere.told, ["closed"], "the keyboard was not in the menu");
    document.activeElement = document.body;
    const nowhere = [];
    new ChatMenu({
        enabled: elsewhere.enabled, entries: [], label: "x", anchor: {}, focus: "none", scheduler: new TestScheduler(),
        onClose: ({ isFocusLost }) => nowhere.push(isFocusLost),
    }).close();
    assert.deepEqual(nowhere, [false], "nor anywhere else");
});

test("in a shadow root the keyboard goes back to where it was", () => {
    const enabled = new ChatEnabled();
    const chat = page.body.appendChild(enabled.node);
    const before = chat.appendChild(document.createElement("button"));
    before.focus();
    const root = inShadowRoot(chat, page);
    const told = [];
    const entries = [{ title: "React", entries: [{ title: "A", run() {} }] }, { title: "Reply", run() {} }];
    const onClose = (reason) => told.push(reason);
    const menu = new ChatMenu({ enabled, entries, label: "x", anchor: {}, focus: "first", scheduler: new TestScheduler(), onClose });
    const name = () => root.activeElement?.textContent;
    send(root.activeElement, "keydown", { key: "ArrowRight" });
    assert.equal(name(), "A");
    send(root.activeElement, "keydown", { key: "Escape" });
    assert.equal(name(), "React", "back on the row of the submenu");
    send(root.activeElement, "keydown", { key: "Escape" });
    assert.deepEqual([menu.isOpen, root.activeElement === before, told], [false, true, [{ isFocusLost: false }]]);
});

test("in a page that has disabled the chat nothing is chosen, with the keys or the end of a press", () => {
    const { row, told, menu } = open({ focus: "first" });
    for (const title of ["Reply", "Edit"]) row(title).matches = (selector) => selector === ":disabled"; // in a fieldset of the page
    key("ArrowDown");
    key("Enter");
    moveTo(row("Edit"));
    send(row("Edit"), "pointerup", { pointerType: "mouse" });
    assert.deepEqual([told, menu.isOpen], [[], true]);
    key("ArrowDown");
    key("Enter");
    assert.deepEqual(told, ["closed", "Copy"]);
});

test("a chat that becomes disabled closes its menu, and tells when nothing can have the keyboard", () => {
    const { enabled, told, layer } = open();
    enabled.isEnabled = true; // no change
    assert.deepEqual(told, []);
    enabled.isEnabled = false;
    assert.deepEqual([told, layer(), document.activeElement === page.body], [["closed, lost"], undefined, true], "the button before is disabled too");
    enabled.isEnabled = true;
    enabled.isEnabled = false;
    assert.deepEqual([told.length, page.count()], [1, 0]);
    let count = 0;
    const counting = { node: enabled.node, subscribe() { count += 1; return () => { count -= 1; }; } };
    const menu = new ChatMenu({ enabled: counting, entries: [], label: "x", anchor: {}, scheduler: new TestScheduler() });
    assert.equal(count, 1);
    menu.close();
    assert.equal(count, 0, "it does not listen any more");
});

test("all titles begin in one column when a row has an icon or a check", () => {
    const parts = (entries, options) => {
        const { rows, menu } = open({ entries: entries.map((entry) => ({ title: "x", run() {}, ...entry })), ...options });
        const partOf = (node) => `${node.className.split("-").at(-1)}${node.children.length > 0 ? "+" : ""}`;
        const seen = rows().map((row) => row.children.map(partOf).join(" "));
        menu.close();
        return seen;
    };
    const icon = () => document.createElement("svg");
    for (const isCompact of [false, true]) {
        assert.deepEqual(parts([{}, {}], { isCompact }), ["title", "title"]);
        assert.deepEqual(parts([{ icon: icon() }, {}], { isCompact }), ["icon+ title", "icon title"]);
        assert.deepEqual(parts([{}, { isChecked: true }, { isChecked: false }], { isCompact }), ["check title", "check+ title", "check title"]);
        assert.deepEqual(parts([{ icon: icon() }, { isChecked: true }], { isCompact }), ["check icon+ title", "check+ icon title"]);
    }
    // The reactions stand beside each other on an iPhone, and the icon of their entry is not shown.
    const react = { icon: icon(), isRow: true, entries: [{ title: "A", run() {} }] };
    assert.deepEqual(parts([react, {}], { isCompact: true }), ["title", "title"]);
    assert.deepEqual(parts([react, {}]), ["icon+ title chevron+", "icon title"]);
});

test("what is chosen opens another menu", () => {
    const next = () => new ChatMenu({ enabled, entries: [{ title: "Next", run() {} }], label: "x", anchor: {}, scheduler: new TestScheduler() });
    const { chat, enabled, told } = open({ entries: [{ title: "More", run: next }] });
    key("ArrowDown");
    key("Enter");
    assert.deepEqual([told, words(all(chat, "cv-menu"))], [["closed"], ["Next"]]);
    key("ArrowDown");
    assert.deepEqual(words(all(chat, "cv-menu-current")), ["Next"]);
});

// MARK: - Its place

const bounds = { left: 0, top: 0, right: 1000, bottom: 800 };
const point = (x, y) => ({ left: x, top: y, right: x, bottom: y });
const size = { width: 200, height: 300 };

test("a menu stands at the point of the click, on the side with room", () => {
    const place = (x, y, more) => { const { left, top } = menuPlace({ anchor: point(x, y), ...size, bounds, ...more }); return [left, top]; };
    assert.deepEqual(place(100, 100), [100, 100]);
    assert.deepEqual(place(900, 100), [700, 100]);
    assert.deepEqual(place(100, 700), [100, 400]);
    assert.deepEqual(place(990, 790), [790, 490]);
    assert.deepEqual(place(500, 100, { isRTL: true }), [300, 100]);
    assert.deepEqual(place(100, 700, { isRTL: true }), [100, 400]);
    assert.deepEqual(place(1000, 400, { bounds: { ...bounds, bottom: 500 } }), [800, 100]);
    assert.deepEqual(place(100, 200, { bounds: { ...bounds, bottom: 400 } }), [100, 100], "neither below nor above");
});

test("a menu stands below a box, in line with it, or above it", () => {
    const box = { left: 300, top: 200, right: 700, bottom: 250 };
    const place = (more) => { const { left, top } = menuPlace({ anchor: box, ...size, bounds, ...more }); return [left, top]; };
    assert.deepEqual(place(), [300, 254]);
    assert.deepEqual(place({ align: "end" }), [500, 254]);
    assert.deepEqual(place({ align: "center" }), [400, 254]);
    assert.deepEqual([place({ isRTL: true }), place({ isRTL: true, align: "end" })], [[500, 254], [300, 254]]);
    assert.deepEqual(place({ anchor: { ...box, top: 600, bottom: 650 } }), [300, 296]);
    assert.deepEqual(place({ anchor: { ...box, top: -500, bottom: 1500 } }), [300, 500], "a message larger than the window");
    assert.deepEqual(place({ anchor: { ...box, left: 0, right: 40 }, align: "center" }), [0, 254]);
    assert.deepEqual(place({ anchor: { ...box, left: 0, right: 40 }, align: "end" }), [0, 254]);
});

test("a submenu stands beside its row, on the side with room, or over the menu", () => {
    const place = (left, more) => {
        const parent = { left, top: 100, right: left + 200, bottom: 400 };
        const at = submenuPlace({ parent, row: { top: 105 }, ...size, bounds, ...more });
        return [at.left, at.top];
    };
    assert.deepEqual(place(100), [297, 100]);
    assert.deepEqual(place(700), [503, 100]);
    assert.deepEqual(place(700, { isRTL: true }), [503, 100]);
    assert.deepEqual(place(100, { isRTL: true }), [297, 100]);
    assert.deepEqual(place(50, { row: { top: 700 } }), [247, 500]);
    assert.deepEqual(place(20, { bounds: { ...bounds, right: 260 } }), [60, 100], "a window as narrow as that at 200 %");
});

test("whatever the window and the anchor, a menu that fits is in the window whole", () => {
    for (const width of [180, 390, 1000]) for (const height of [320, 800]) for (const isRTL of [false, true]) {
        const room = { left: 6, top: 6, right: width - 6, bottom: height - 6 };
        for (const x of [-50, 0, 6, width / 2, width, width + 50]) for (const y of [-50, 0, height / 2, height, height + 50]) {
            for (const anchor of [point(x, y), { left: x, top: y, right: x + 300, bottom: y + 60 }]) for (const align of ["start", "center", "end"]) {
                const menu = { width: 160, height: 300 };
                const parent = menuPlace({ anchor, ...menu, bounds: room, isRTL, align });
                const box = { ...parent, right: parent.left + 160, bottom: parent.top + 300 };
                const child = submenuPlace({ parent: box, row: { top: parent.top + 280 }, ...menu, bounds: room, isRTL });
                for (const { left, top } of [parent, child]) {
                    const isInside = left >= 6 && left + 160 <= width - 6 && top >= 6 && top + 300 <= height - 6;
                    assert.ok(isInside, JSON.stringify({ width, height, isRTL, anchor, align, left, top }));
                }
            }
        }
    }
});

test("the way to a submenu", () => {
    const box = { left: 200, top: 100, right: 300, bottom: 200 };
    const from = { x: 100, y: 110 };
    const isOn = (x, y) => isOnTheWay(from, { x, y }, box);
    assert.deepEqual([isOn(150, 130), isOn(110, 111)], [true, true]);
    assert.deepEqual([isOn(100, 130), isOn(90, 110), isOn(150, 170), isOn(150, 100)], [false, false, false, false]);
    assert.equal(isOnTheWay({ x: 400, y: 150 }, { x: 350, y: 150 }, box), true, "from the other side");
    assert.equal(isOnTheWay({ x: 250, y: 90 }, { x: 250, y: 95 }, box), false);
});

test("the menu is put where it fits when the window changes, and is no larger than it", () => {
    const { panels } = open({ anchor: point(990, 790) });
    const [panel] = panels();
    assert.deepEqual([panel.style.maxWidth, panel.style.maxHeight], ["988px", "788px"]);
    at(panel, 0, 0, 200, 300);
    document.documentElement = { clientWidth: 400, clientHeight: 500 };
    page.tellWindow("resize");
    assert.deepEqual([panel.style.left, panel.style.top, panel.style.maxHeight], ["194px", "194px", "488px"]);
});
