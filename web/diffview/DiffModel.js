// The line diff of two texts and what a view shows of it: a port of Sources/DiffView/DiffModel.swift and
// DiffPresentation.swift, so a diff has the same lines and words on every platform. No DOM. Checked against the results
// of the Swift code (Fixtures/diff-cases.json).
//
// A result is { hunks, trailingSkippedLines, isIdentical, exceedsSizeLimit }, a hunk { lines, skippedBefore }, a line
// { kind: "context" | "removed" | "added", text, oldNumber?, newNumber? }.

import { markChanges } from "./LineChanges.js";

export const DEFAULT_CONTEXT = 3;
export const DEFAULT_RENDERED_LINES = 300;

/**
 * The line diff of `oldText` and `newText`, with `context` unchanged lines around each change; longer unchanged runs
 * collapse into the gaps between hunks. Texts of more than `sizeLimit` lines together are not compared: the search is
 * quadratic in the worst case, and a diff that long is not read anyway.
 */
export function computeDiff(oldText, newText, context = DEFAULT_CONTEXT, sizeLimit = 4000) {
    // Counted before the split: a text of several MB would otherwise make millions of strings only to be refused.
    if (lineCount(oldText) + lineCount(newText) > sizeLimit) {
        return { hunks: [], trailingSkippedLines: 0, isIdentical: false, exceedsSizeLimit: true };
    }
    const oldLines = linesOf(oldText);
    const newLines = linesOf(newText);
    // Equal lines share a number, so the search compares integers.
    const numbers = new Map();
    const old = numbered(oldLines, numbers);
    const new_ = numbered(newLines, numbers);
    if (old.length === new_.length && old.every((number, index) => number === new_[index])) {
        return { hunks: [], trailingSkippedLines: oldLines.length, isIdentical: true, exceedsSizeLimit: false };
    }
    const removed = new Uint8Array(old.length);
    const inserted = new Uint8Array(new_.length);
    markChanges(old, new_, removed, inserted);

    // One stream, the removed lines before the added ones where both changed. The other lines pair up.
    const all = [];
    let o = 0;
    let n = 0;
    while (o < old.length || n < new_.length) {
        if (o < old.length && removed[o]) {
            all.push({ kind: "removed", text: oldLines[o], oldNumber: ++o });
        } else if (n < new_.length && inserted[n]) {
            all.push({ kind: "added", text: newLines[n], newNumber: ++n });
        } else {
            all.push({ kind: "context", text: oldLines[o], oldNumber: ++o, newNumber: ++n });
        }
    }
    return { ...hunksOf(all, keptLines(all, context)), isIdentical: false, exceedsSizeLimit: false };
}

// Which lines are a change, or within `context` lines of one.
function keptLines(all, context) {
    const kept = new Uint8Array(all.length);
    const walk = (start, step) => {
        let distance = Infinity; // no change met yet
        for (let i = start; i >= 0 && i < all.length; i += step) {
            distance = all[i].kind === "context" ? distance + 1 : 0;
            if (distance <= context) kept[i] = 1;
        }
    };
    walk(0, 1);
    walk(all.length - 1, -1);
    return kept;
}

function hunksOf(all, kept) {
    const hunks = [];
    let current = null;
    let skipped = 0;
    all.forEach((line, index) => {
        if (!kept[index]) {
            current = null;
            skipped += 1;
            return;
        }
        if (current === null) {
            current = { lines: [], skippedBefore: skipped };
            hunks.push(current);
            skipped = 0;
        }
        current.lines.push(line);
    });
    return { hunks, trailingSkippedLines: skipped };
}

// Swift compares strings by canonical equivalence, so lines are compared in their composed form.
function numbered(lines, numbers) {
    return Int32Array.from(lines, (line) => {
        const key = line.normalize("NFC");
        if (!numbers.has(key)) numbers.set(key, numbers.size);
        return numbers.get(key);
    });
}

// The lines of a text. A "\n" at its end ends the last line and starts no other, so an empty text has none; a "\r"
// before a "\n" belongs to the line ending.
function linesOf(text) {
    const lines = text.split("\n");
    const last = lines.pop();
    const ended = lines.map((line) => (line.endsWith("\r") ? line.slice(0, -1) : line));
    return last === "" ? ended : [...ended, last];
}

function lineCount(text) {
    let count = 0;
    for (let at = text.indexOf("\n"); at >= 0; at = text.indexOf("\n", at + 1)) count += 1;
    return text === "" || text.endsWith("\n") ? count : count + 1;
}

// ---- What a view shows beside the lines ----

export const TOO_LARGE_NOTE = "Diff too large to render; showing the new text";
export const IDENTICAL_NOTE = "No changes";
export const MARKERS = Object.freeze({ context: "", removed: "-", added: "+" });

/** Shown after the last line when `number` more lines, written as the view writes numbers, are over the cap. */
export const truncatedNote = (number) => `\u2026 truncated (${number} more diff lines)`;

/** Stands for `count` unchanged lines left out; `number` is the count as the view writes it. */
export const gapNote = (count, number) => `\u22EF ${number} unchanged line${count === 1 ? "" : "s"}`;

/**
 * How much of a result fits in `limit` lines: { hunkCount, linesInLastHunk, truncatedLineCount }. Every hunk before the
 * last of `hunkCount` is shown whole.
 */
export function visibleLines(result, limit) {
    const cap = Math.max(limit, 0);
    const total = result.hunks.reduce((sum, hunk) => sum + hunk.lines.length, 0);
    if (total > cap) {
        let remaining = cap;
        for (const [index, hunk] of result.hunks.entries()) {
            if (hunk.lines.length >= remaining) {
                return { hunkCount: index + 1, linesInLastHunk: remaining, truncatedLineCount: total - cap };
            }
            remaining -= hunk.lines.length;
        }
    }
    return { hunkCount: result.hunks.length, linesInLastHunk: result.hunks.at(-1)?.lines.length ?? 0, truncatedLineCount: 0 };
}

const FALLBACK_LIMIT = 4000;

/** The new text as shown when the texts are too large to compare, cut at 4,000 characters. */
export function fallbackText(newText) {
    const start = firstCharacters(newText, FALLBACK_LIMIT);
    return start.length < newText.length ? `${start}\n\u2026 (truncated)` : newText;
}

/**
 * The first `limit` characters of a text. A character is one the reader sees, as in Swift: an emoji of several code
 * points, or a CRLF, counts once and is not split.
 */
export function firstCharacters(text, limit) {
    if (text.length <= limit) return text; // no more characters than UTF-16 units
    let end = 0;
    let count = 0;
    const characters = typeof Intl.Segmenter === "function" ? new Intl.Segmenter("en", { granularity: "grapheme" }).segment(text) : text;
    for (const character of characters) {
        if (count === limit) break;
        count += 1;
        end += (character.segment ?? character).length;
    }
    return text.slice(0, end);
}
