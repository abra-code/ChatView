// The view of a line diff: the web counterpart of Sources/DiffView/DiffView.swift. It draws what the SwiftUI view draws,
// from the same model and with the same words; the look is in diffview.css (the dv-* classes and --dv-* variables), which
// the page links.
//
// It takes two texts and nothing from its host. Nodes are made with createElement and textContent only, so nothing in a
// text can become markup.

import {
    computeDiff, visibleLines, fallbackText, gapNote, truncatedNote,
    DEFAULT_CONTEXT, DEFAULT_RENDERED_LINES, IDENTICAL_NOTE, MARKERS, TOO_LARGE_NOTE,
} from "./DiffModel.js";

function make(tag, className, text) {
    const node = document.createElement(tag);
    node.className = className;
    if (text !== undefined) node.textContent = text;
    return node;
}

// A count as the reader's language writes it ("1,234" in English).
const written = (count) => count.toLocaleString();

function lineRow(line) {
    const row = make("div", `dv-row dv-${line.kind}`);
    const text = make("div", "dv-text", line.text);
    // An empty line keeps its height, and its place in a copy.
    if (line.text === "") text.append(document.createElement("br"));
    row.append(
        make("span", "dv-number", line.oldNumber === undefined ? "" : String(line.oldNumber)),
        make("span", "dv-number", line.newNumber === undefined ? "" : String(line.newNumber)),
        make("span", "dv-marker", MARKERS[line.kind]),
        text,
    );
    return row;
}

const gap = (count) => make("div", "dv-gap", gapNote(count, written(count)));
const note = (text) => make("div", "dv-note", text);

// The nodes of a diff, and whether they show all of the difference.
function content({ oldText, newText, contextLines, maxRenderedLines }) {
    const result = computeDiff(oldText, newText, contextLines);
    if (result.exceedsSizeLimit) {
        return { nodes: [note(TOO_LARGE_NOTE), make("div", "dv-fallback", fallbackText(newText))], isComplete: false };
    }
    if (result.isIdentical) return { nodes: [note(IDENTICAL_NOTE)], isComplete: oldText === newText };

    const visible = visibleLines(result, maxRenderedLines);
    const nodes = [];
    result.hunks.slice(0, visible.hunkCount).forEach((hunk, index) => {
        if (hunk.skippedBefore > 0) nodes.push(gap(hunk.skippedBefore));
        const count = index === visible.hunkCount - 1 ? visible.linesInLastHunk : hunk.lines.length;
        for (const line of hunk.lines.slice(0, count)) nodes.push(lineRow(line));
    });
    if (visible.truncatedLineCount > 0) nodes.push(note(truncatedNote(written(visible.truncatedLineCount))));
    else if (result.trailingSkippedLines > 0) nodes.push(gap(result.trailingSkippedLines));
    return { nodes, isComplete: visible.truncatedLineCount === 0 };
}

/**
 * A diff of two texts, in `node`. The inputs, all optional (null is the same as left out):
 *
 *   oldText, newText    the two sides ("")
 *   contextLines        unchanged lines kept around each change (3); the rest collapse to "N unchanged lines"
 *   maxRenderedLines    the lines drawn before a note says how many more there are (300)
 */
export class DiffView {
    /** The element to put into the page: as wide as it is offered, and as tall as its rows. */
    node = make("div", "dv-view");
    /**
     * Whether all of the difference is told: false when lines are cut off, when the texts are too large to compare, and when
     * they differ only in what a line diff leaves out, such as the line endings. For a host that asks the reader to
     * approve a change.
     */
    isComplete = true;
    #shown;

    constructor(inputs) {
        this.show(inputs);
    }

    /** Draws another diff. One that is left out or null has its default again, and the same inputs change nothing. */
    show(given) {
        const { oldText, newText, contextLines, maxRenderedLines } = given ?? {};
        const inputs = {
            oldText: oldText ?? "",
            newText: newText ?? "",
            contextLines: contextLines ?? DEFAULT_CONTEXT,
            maxRenderedLines: maxRenderedLines ?? DEFAULT_RENDERED_LINES,
        };
        if (this.#shown && Object.keys(inputs).every((name) => inputs[name] === this.#shown[name])) return;
        this.#shown = inputs;
        const { nodes, isComplete } = content(inputs);
        this.isComplete = isComplete;
        this.node.replaceChildren(...nodes);
    }
}
