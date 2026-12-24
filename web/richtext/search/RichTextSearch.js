// The find engine: pure functions from a text and a query to match ranges, with nothing platform specific. Port of
// android/richtext/.../search/RichTextSearch.kt (itself a port of Sources/RichText/Search/RichTextSearch.swift).
// A find controller and bar (a later stage) sit on top of it; an indexer can use it alone.
//
// Ranges are { start, end } in UTF-16 code units of the searched text, end excluded, as JavaScript string indices are
// (and as NSRange and Kotlin String indices are, so the Swift and Kotlin tests port unchanged).
//
// Regular expressions. Apple uses ICU and the Kotlin port java.util.regex with Unicode classes; JavaScript is close
// (lookbehind, named groups, Unicode case folding with the u and i flags), but its \d, \w and \b are ASCII only, even
// with the u flag. Before compiling, unicodeClasses() rewrites them, outside escapes, into the Unicode classes ICU
// uses: \d is \p{Nd}, \w is letters, marks, decimal digits, connector punctuation and join controls, and \b and \B
// are lookarounds over that \w. Inside a character class \W stays ASCII (a class cannot hold the complement of a
// union without the v flag). A backslash before any character other than an ASCII letter or digit quotes it, as in
// ICU ("\-", "\#"). Letter escapes JavaScript lacks (\h, \R, \X, ...) make the pattern invalid.

import { inlinePlainText } from "./RichTextPlainText.js";

/** The options of a search. All default to the forgiving setting a find bar wants. */
export const defaultSearchOptions = Object.freeze({
    caseSensitive: false,
    diacriticSensitive: false,
    /** Match only where the query is bounded by non-word characters (letters, digits, underscore) or the ends. */
    wholeWord: false,
    /** Read the query as a regular expression; ^ and $ match at line boundaries and . stops at a newline. */
    regularExpression: false,
    /** Stop after this many matches (null: no limit). */
    limit: null,
    /** How many characters of context a snippet keeps on either side of the match. */
    snippetContext: 40,
});

function optionsOf(options) {
    return { ...defaultSearchOptions, ...(options ?? {}) };
}

const BLANK = /^\s*$/;
const MARK = /^\p{M}$/u;
const MARKS = /\p{M}/gu;
const WORD_CHARACTER = /^[\p{L}\p{Nd}_]$/u;
const NOT_BLANK = /\S/;
const WHITESPACE = /^\s$/;

function isHighSurrogate(unit) {
    return unit >= 0xd800 && unit <= 0xdbff;
}

function isLowSurrogate(unit) {
    return unit >= 0xdc00 && unit <= 0xdfff;
}

/**
 * Every non-overlapping match of the query in the text, in order, ranges only. An empty or all-whitespace query
 * matches nothing: a find bar being cleared must not light up the document.
 */
export function ranges(text, query, options) {
    const o = optionsOf(options);
    if (typeof text !== "string" || typeof query !== "string" || BLANK.test(query)) {
        return [];
    }
    if (o.regularExpression) {
        return regularExpressionRanges(text, query, o);
    }
    const haystack = fold(text, !o.diacriticSensitive, !o.caseSensitive);
    const needle = fold(query, !o.diacriticSensitive, !o.caseSensitive).text;
    if (needle.length === 0) {
        return [];
    }
    const result = [];
    let cursor = 0;
    while (cursor < haystack.text.length) {
        if (o.limit !== null && o.limit !== undefined && result.length >= o.limit) break;
        const at = haystack.text.indexOf(needle, cursor);
        if (at < 0) break;
        const found = { start: haystack.origin[at], end: haystack.originEnd(at + needle.length) };
        if (found.end <= found.start) {
            cursor = at + 1;
            continue;
        }
        if (!o.wholeWord || isWholeWord(found, text)) {
            result.push(found);
            cursor = at + needle.length;
        } else {
            // A rejected candidate may still hold the start of an accepted one ("kno no no" for "no no"): move one
            // unit on, not past the whole candidate.
            cursor = at + 1;
        }
    }
    return result;
}

/** ranges() plus a snippet for each match, for a result list: { range, snippet, rangeInSnippet }. */
export function matches(text, query, options) {
    const o = optionsOf(options);
    return ranges(text, query, o).map((range) => {
        const [snippetText, inner] = snippet(range, text, o.snippetContext);
        return { range, snippet: snippetText, rangeInSnippet: inner };
    });
}

/**
 * Whether the query can be searched for at all: always for literal text, and for a regular expression only when
 * the pattern compiles. A find bar says "Invalid expression" rather than "No matches" when this is false.
 */
export function isValidQuery(query, options) {
    const o = optionsOf(options);
    if (!o.regularExpression) return true;
    return compiled(String(query ?? ""), o) !== null;
}

// MARK: regular expressions

function regularExpressionRanges(text, pattern, o) {
    const regex = compiled(pattern, o);
    if (regex === null) return [];
    // Diacritic folding: JavaScript has no diacritic-insensitive mode, so the text is folded first (case is left to
    // the i flag; the pattern is folded the same way when it is compiled) and each match is mapped back.
    const folded = o.diacriticSensitive ? null : fold(text, true, false);
    const haystack = folded ? folded.text : text;
    const result = [];
    let cursor = 0;
    while (cursor < haystack.length) {
        if (o.limit !== null && o.limit !== undefined && result.length >= o.limit) break;
        // lastIndex keeps the whole input as the subject, so ^ still means a line start (not the resume point) and a
        // lookbehind still sees the character before it.
        regex.lastIndex = cursor;
        let match = null;
        try {
            match = regex.exec(haystack);
        } catch {
            // A pattern like (a|b)* over a text of millions of characters overflows the backtracking stack
            // (RangeError): keep the matches found so far rather than throw at the caller.
            break;
        }
        if (match === null) break;
        const start = match.index;
        // An empty match at the very end ($) is the last thing the pattern can find.
        if (start >= haystack.length) break;
        const end = start + match[0].length;
        const mapped = folded ? { start: folded.originStart(start), end: folded.originEnd(end) } : { start, end };
        if (mapped.end > mapped.start && (!o.wholeWord || isWholeWord(mapped, text))) {
            result.push(mapped);
            cursor = Math.max(end, cursor + 1);
        } else {
            // An empty match, or a whole-word rejection: one code point on, as in the literal search.
            cursor = start + (isHighSurrogate(haystack.charCodeAt(start)) && isLowSurrogate(haystack.charCodeAt(start + 1)) ? 2 : 1);
        }
    }
    return result;
}

// The last compiled pattern, keyed by the raw query and the options that shape the compile: a search over many
// messages with one query compiles once, and a pattern that does not compile is remembered as null. isValidQuery
// and the search share it, so the pattern the bar calls valid is the pattern that runs.
let cache = null;

function compiled(pattern, o) {
    if (cache !== null && cache.pattern === pattern && cache.caseSensitive === o.caseSensitive && cache.diacriticSensitive === o.diacriticSensitive) {
        return cache.regex;
    }
    // Under diacritic folding the pattern is folded like the text, so "resume" and "r\u00e9sum\u00e9" are one pattern.
    // The fold only rewrites non-ASCII code points, so the syntax survives, but a combining mark in the pattern is
    // dropped, so a quantifier after a decomposed accent binds to the base letter, or to nothing.
    const searched = o.diacriticSensitive ? pattern : fold(pattern, true, false).text;
    let regex = null;
    try {
        regex = new RegExp(unicodeClasses(searched), o.caseSensitive ? "gmu" : "gimu");
    } catch {
        regex = null;
    }
    cache = { pattern, caseSensitive: o.caseSensitive, diacriticSensitive: o.diacriticSensitive, regex };
    return regex;
}

const WORD = String.raw`\p{Alphabetic}\p{M}\p{Nd}\p{Pc}\p{Join_Control}`;
const OUTSIDE = Object.freeze({
    d: String.raw`\p{Nd}`,
    D: String.raw`\P{Nd}`,
    w: "[" + WORD + "]",
    W: "[^" + WORD + "]",
    b: "(?:(?<![" + WORD + "])(?=[" + WORD + "])|(?<=[" + WORD + "])(?![" + WORD + "]))",
    B: "(?:(?<=[" + WORD + "])(?=[" + WORD + "])|(?<![" + WORD + "])(?![" + WORD + "]))",
});
const INSIDE = Object.freeze({ d: String.raw`\p{Nd}`, D: String.raw`\P{Nd}`, w: WORD });
const ASCII_ALPHANUMERIC = /^[A-Za-z0-9]$/;

/** The pattern with \d, \D, \w, \W, \b and \B made Unicode aware, as they are in ICU (see the top of this file). */
export function unicodeClasses(pattern) {
    let out = "";
    let inClass = false;
    for (let i = 0; i < pattern.length; i++) {
        const c = pattern[i];
        if (c === "\\" && i + 1 < pattern.length) {
            const escaped = pattern.codePointAt(i + 1);
            if (!ASCII_ALPHANUMERIC.test(String.fromCodePoint(escaped))) {
                // ICU and java.util.regex read a backslash before any other character as that character; JavaScript
                // with the u flag allows it only before syntax characters, so "\-" or "\#" would not compile.
                out += "\\u{" + escaped.toString(16) + "}";
                i += escaped > 0xffff ? 2 : 1;
                continue;
            }
            const next = pattern[i + 1];
            const replacement = inClass ? INSIDE[next] : OUTSIDE[next];
            out += replacement ?? c + next;
            i++;
            continue;
        }
        if (c === "[" && !inClass) inClass = true;
        else if (c === "]" && inClass) inClass = false;
        out += c;
    }
    return out;
}

// MARK: folding

// A case- and diacritic-folded copy of the text with a map back to the original offsets, so a match found in the
// folded text is reported in the original. Folding is per code point, so the map is exact. Under diacritic folding a
// letter becomes its base letter and every combining mark (Mn, Mc, Me, which includes the emoji presentation selector
// U+FE0F) is dropped.
function fold(source, stripMarks, foldCase) {
    const pieces = [];
    const origin = [];
    let i = 0;
    while (i < source.length) {
        const cp = source.codePointAt(i);
        const width = cp > 0xffff ? 2 : 1;
        let piece = String.fromCodePoint(cp);
        // A combining mark of its own (decomposed text: "e" and U+0301) folds to nothing, so a decomposed accent
        // matches like a precomposed one and the reported range extends over it.
        if (stripMarks && MARK.test(piece)) {
            i += width;
            continue;
        }
        if (stripMarks) {
            piece = piece.normalize("NFD").replace(MARKS, "");
        }
        if (foldCase) {
            piece = piece.toLowerCase();
        }
        pieces.push(piece);
        for (let k = 0; k < piece.length; k++) origin.push(i);
        i += width;
    }
    const length = source.length;
    return {
        text: pieces.join(""),
        origin,
        originStart: (foldedStart) => (foldedStart >= origin.length ? length : origin[foldedStart]),
        originEnd: (foldedEnd) => (foldedEnd >= origin.length ? length : origin[foldedEnd]),
    };
}

function codePointBefore(text, index) {
    const low = text.charCodeAt(index - 1);
    if (index >= 2 && isLowSurrogate(low) && isHighSurrogate(text.charCodeAt(index - 2))) {
        return text.codePointAt(index - 2);
    }
    return low;
}

function isWordCharacter(cp) {
    return WORD_CHARACTER.test(String.fromCodePoint(cp));
}

function isWholeWord(range, text) {
    if (range.start > 0 && isWordCharacter(codePointBefore(text, range.start))) return false;
    if (range.end < text.length && isWordCharacter(text.codePointAt(range.end))) return false;
    return true;
}

// MARK: snippets

// The snippet and the range of the match in it, built by collapsing whitespace run by run while tracking where the
// two ends of the match land, so the inner range is exact.
function snippet(range, text, context) {
    // Whole units only: a fractional context would index between characters.
    const around = Math.max(0, Math.floor(Number(context)) || 0);
    // Stay on the line of the match: a snippet that runs into the next paragraph reads as nonsense.
    const before = range.start === 0 ? -1 : text.lastIndexOf("\n", range.start - 1);
    const lineStart = before < 0 ? 0 : before + 1;
    // The line the match ENDS on, so a match crossing a newline is never cut.
    const after = text.indexOf("\n", Math.max(range.start, range.end - 1));
    const lineEnd = after < 0 ? text.length : after;
    let start = Math.max(lineStart, range.start - around);
    let end = Math.min(lineEnd, range.end + around);
    // Do not cut a surrogate pair in half at either edge.
    if (start >= 1 && start < text.length && isLowSurrogate(text.charCodeAt(start))) start -= 1;
    if (end >= 1 && end < text.length && isLowSurrogate(text.charCodeAt(end))) end += 1;

    const leadingCut = start > lineStart;
    const trailingCut = end < lineEnd && NOT_BLANK.test(text.substring(end, lineEnd));

    let out = leadingCut ? "..." : "";
    let matchStart = -1;
    let matchEnd = -1;
    let pendingSpace = false;
    for (let index = start; index < end; index++) {
        if (index === range.start) matchStart = out.length + (pendingSpace ? 1 : 0);
        if (index === range.end) matchEnd = out.length;
        const unit = text[index];
        if (unit === "\uFFFC") continue;
        if (WHITESPACE.test(unit)) {
            pendingSpace = out.length > 0 || leadingCut;
            continue;
        }
        if (pendingSpace) {
            out += " ";
            pendingSpace = false;
        }
        out += unit;
    }
    if (matchEnd < 0) matchEnd = out.length;
    if (trailingCut) out += "...";
    const inner = matchStart >= 0 && matchEnd >= matchStart ? { start: matchStart, end: matchEnd } : { start: 0, end: 0 };
    return [out, inner];
}

export const RichTextSearch = Object.freeze({ ranges, matches, isValidQuery, unicodeClasses, defaultSearchOptions, inlinePlainText });
