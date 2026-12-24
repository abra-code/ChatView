// Tests for when a web chat follows its end (src/ChatScrollPin.js), with a view that behaves as a
// browser's does.

import { test } from "node:test";
import assert from "node:assert/strict";
import { ChatScrollPin } from "../src/ChatScrollPin.js";

const VIEW = 400;

/** A scroll view of 400 with this much content, at its end. `set` changes a size, `scroll` moves it as the reader does. */
function view(contentHeight) {
    const pin = new ChatScrollPin();
    const state = { top: 0, contentHeight, viewHeight: VIEW };
    const end = () => Math.max(0, state.contentHeight - state.viewHeight);
    const measure = () => {
        const follows = pin.measured(state);
        if (follows) {
            state.top = end();
            pin.followed(state.top);
        }
        return follows;
    };
    measure();
    return {
        pin,
        get top() { return state.top; },
        get gap() { return end() - state.top; },
        set(sizes) {
            Object.assign(state, sizes);
            state.top = Math.min(state.top, end()); // the one move a browser makes itself
            return measure();
        },
        scroll(by) {
            state.top = Math.max(0, Math.min(end(), state.top + by));
            return measure();
        },
        overscroll(by) {
            state.top = end() + by;
            return measure();
        },
    };
}

test("the end is followed as the content grows and the view changes its size", () => {
    const shown = view(1000);
    assert.equal(shown.top, 600);
    for (const sizes of [{ contentHeight: 1010 }, { contentHeight: 3000 }, { viewHeight: 200 }, { viewHeight: 700 }, { contentHeight: 2500 }]) {
        shown.set(sizes);
        assert.deepEqual([shown.gap, shown.pin.isPinned], [0, true], JSON.stringify(sizes));
    }
});

test("a scroll up ends it, also while content comes, and growing content moves the reader no more", () => {
    const shown = view(1000);
    assert.equal(shown.scroll(-100), false);
    assert.equal(shown.pin.isPinned, false);
    shown.set({ contentHeight: 2000 });
    assert.deepEqual([shown.top, shown.pin.isPinned], [500, false]);
});

test("a slow scroll up is not undone by the next words, though it begins close to the end", () => {
    const shown = view(1000);
    shown.scroll(-5);
    shown.scroll(-5);
    assert.equal(shown.pin.isPinned, true, "still at the end, so there is no button");
    shown.set({ contentHeight: 1040 });
    assert.deepEqual([shown.top, shown.pin.isPinned], [590, false]);
});

test("a scroll up and down again near the end changes nothing", () => {
    const shown = view(1000);
    shown.scroll(-10);
    shown.scroll(10);
    shown.set({ contentHeight: 1040 });
    assert.deepEqual([shown.gap, shown.pin.isPinned], [0, true]);
});

test("content that gets shorter moves the view up, and that is not the reader", () => {
    const shown = view(1000);
    shown.set({ contentHeight: 900 });
    assert.deepEqual([shown.top, shown.pin.isPinned], [500, true]);
    shown.set({ contentHeight: 1200 });
    assert.deepEqual([shown.gap, shown.pin.isPinned], [0, true]);
});

test("the spring at the end of a phone's scroll view is not a scroll up", () => {
    const shown = view(1000);
    for (const by of [40, 20, 3, 0]) shown.overscroll(by);
    shown.set({ contentHeight: 1100 });
    assert.deepEqual([shown.gap, shown.pin.isPinned], [0, true]);
});

test("the reader who comes back down to the end is followed again", () => {
    const shown = view(1000);
    shown.scroll(-300);
    shown.scroll(200);
    assert.equal(shown.pin.isPinned, false);
    shown.scroll(90);
    assert.equal(shown.pin.isPinned, true);
    shown.set({ contentHeight: 1500 });
    assert.equal(shown.gap, 0);
});

test("a reader whom shorter content puts at the end is not followed, unless all of it is in view", () => {
    const shown = view(1000);
    shown.scroll(-300);
    shown.set({ contentHeight: 650 });
    assert.deepEqual([shown.gap, shown.pin.isPinned], [0, false]);
    shown.set({ contentHeight: 300 });
    assert.equal(shown.pin.isPinned, true);
});

test("the button pins again, wherever the reader is", () => {
    const shown = view(1000);
    shown.scroll(-600);
    shown.pin.pin();
    shown.set({});
    assert.deepEqual([shown.gap, shown.pin.isPinned], [0, true]);
});
