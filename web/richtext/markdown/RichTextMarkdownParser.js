import { isMarkdownNumber, isMarkdownWhitespace, trimMarkdownWhitespace } from "../RichTextHelpers.js";
import { RichTextBlock, RichTextColumnAlignment, RichTextInline } from "../model/RichTextModel.js";
import { RichTextAutolinker } from "./RichTextAutolinker.js";

// A small, dependency-free Markdown parser. A line-based block parser plus a recursive inline parser covering
// the subset a chat / document surface uses: ATX headings, paragraphs, fenced code, block quotes, ordered /
// unordered / nested lists, thematic breaks, GFM tables; inline **strong**, *emphasis*, ***both***, ~~strike~~,
// `code`, [links](url), <autolinks>, escapes, entities, hard breaks.
//
// Emphasis follows CommonMark's flanking rules, so a * or _ opens or closes only where CommonMark's would:
// snake_case_word and 2 * 3 * 4 stay literal, as they do in Apple's AttributedString(markdown:).
//
// The parser is TOTAL: malformed or INCOMPLETE input never throws and never loses text (an unterminated
// `**bold` renders as literal "**bold" until it closes). That property is what makes STREAMING safe. A port of
// android/richtext/.../markdown/RichTextMarkdownParser.kt, itself a 1:1 semantic port of
// Sources/RichText/Markdown/RichTextMarkdownParser.swift - the function decomposition and names are kept
// parallel so future Swift fixes cross-port as a diff.
//
// Representation note: where the Swift inline parser and scanner operate over `[Character]` (grapheme clusters),
// this port operates over UTF-16 code units (string indices), as the Kotlin port does. All structural delimiters
// are ASCII and text is reassembled losslessly, so the parsed output is identical for the supported dialect;
// only the internal chunking of non-ASCII text differs, which the model does not observe.

// A mutable line cursor, standing in for Swift's `inout Int` index parameter.
class Cursor {
    constructor(i) {
        this.i = i;
    }
}

// Kotlin's Char.isWhitespace on the JVM: Character.isWhitespace or Character.isSpaceChar. That is the ASCII
// controls 9-13 and 28-31, the space, and every character in Unicode categories Zs, Zl and Zp.
const SEPARATOR = /^[\p{Zs}\p{Zl}\p{Zp}]$/u;

function isWhitespace(c) {
    if (c < "\u0080") {
        return c === " " || (c >= "\t" && c <= "\r") || (c >= "\u001C" && c <= "\u001F");
    }
    return SEPARATOR.test(c);
}

// ICU regex `\s` = [\t\n\f\r\p{Z}] (Zs + Zl + Zp), matching the Swift NSRegularExpression semantics.
function isIcuWhitespace(c) {
    if (c === "\t" || c === "\n" || c === "\f" || c === "\r") return true;
    if (c < "\u0080") return c === " ";
    return SEPARATOR.test(c);
}

// The number of leading characters of `s` equal to `c`.
function countLeading(s, c) {
    let n = 0;
    while (n < s.length && s[n] === c) n++;
    return n;
}

// Kotlin: s.all { it == c }
function allEqual(s, c) {
    for (let k = 0; k < s.length; k++) {
        if (s[k] !== c) return false;
    }
    return true;
}

// Kotlin: s.toIntOrNull() for a string of ASCII digits (Swift's Int(String) takes ASCII digits only; any other
// character, or a value past Int.MAX_VALUE, gives null).
function toIntOrNull(s) {
    if (s.length === 0 || s.length > 10) return null;
    for (let k = 0; k < s.length; k++) {
        if (s[k] < "0" || s[k] > "9") return null;
    }
    const value = Number(s);
    return value <= 2147483647 ? value : null;
}

function firstOrNull(s) {
    return s.length > 0 ? s[0] : null;
}

// Nesting cap for block quotes / lists. Deep enough that real documents never reach it, shallow enough that
// unbounded nesting (e.g. "> " repeated thousands of times) cannot recurse into a stack overflow.
const MAX_BLOCK_DEPTH = 48;

export const RichTextMarkdownParser = Object.freeze({
    parse(source) {
        const normalized = source
            .replace(/\r\n/g, "\n")
            .replace(/\r/g, "\n");
        const lines = normalized.split("\n");
        const [kept, references] = extractLinkReferences(lines);
        return parseBlocks(kept, references, 0);
    },
});

/** The parser entry point: Markdown text to its block array (RichTextMarkdownParser.parse). */
export function parseMarkdown(source) {
    return RichTextMarkdownParser.parse(source);
}

// MARK: Link reference definitions

// Pulls "[label]: url [optional title]" definition lines out of the document (they render nothing) and
// returns the remaining lines plus a label -> url map used to resolve reference-style links. Lines inside a
// fenced code block are left alone.
function extractLinkReferences(lines) {
    const references = new Map();
    const kept = [];
    let inFence = false;
    let fenceChar = "`";
    let fenceLength = 0;
    for (const line of lines) {
        const trimmed = trimMarkdownWhitespace(line);
        if (inFence) {
            kept.push(line);
            // Match parseFence's close rule: a closing fence is a line of only the fence char whose run is at
            // least as long as the opener. A shorter run (e.g. ``` inside a ```` block) stays code.
            if (trimmed.length > 0 && allEqual(trimmed, fenceChar) && trimmed.length >= fenceLength) {
                inFence = false;
            }
            continue;
        }
        if (trimmed.startsWith("```") || trimmed.startsWith("~~~")) {
            inFence = true;
            fenceChar = trimmed[0];
            fenceLength = countLeading(trimmed, fenceChar);
            kept.push(line);
            continue;
        }
        const definition = parseLinkReferenceDefinition(line);
        if (definition !== null) {
            if (!references.has(definition[0])) {
                references.set(definition[0], definition[1]);
            }
            continue;   // drop the definition line
        }
        kept.push(line);
    }
    return [kept, references];
}

function parseLinkReferenceDefinition(line) {
    const trimmed = trimMarkdownWhitespace(line);
    if (!trimmed.startsWith("[")) return null;
    const close = trimmed.indexOf("]");
    if (close < 0) return null;
    const afterClose = close + 1;
    if (afterClose >= trimmed.length || trimmed[afterClose] !== ":") return null;
    const label = trimMarkdownWhitespace(trimmed.substring(1, close));
    if (label.length === 0) return null;
    const rest = trimMarkdownWhitespace(trimmed.substring(afterClose + 1));
    if (rest.length === 0) return null;
    // Kotlin: rest.substringBefore(' ')
    const space = rest.indexOf(" ");
    let url = space < 0 ? rest : rest.substring(0, space);
    if (url.startsWith("<") && url.endsWith(">")) {
        url = url.substring(1, url.length - 1);
    }
    return [label.toLowerCase(), url];
}

function parseBlocks(lines, references, depth) {
    // Past the cap, stop descending into quotes / lists: emit the remaining lines as plain paragraphs so
    // nesting is bounded and no text is lost (the leftover markers just render literally).
    if (depth > MAX_BLOCK_DEPTH) {
        return flattenToParagraphs(lines, references);
    }
    const blocks = [];
    const cursor = new Cursor(0);
    while (cursor.i < lines.length) {
        const line = lines[cursor.i];
        if (trimMarkdownWhitespace(line).length === 0) {
            cursor.i++;
            continue;
        }
        const fence = parseFence(lines, cursor);
        if (fence !== null) {
            blocks.push(fence);
            continue;
        }
        if (isThematicBreak(line)) {
            blocks.push(RichTextBlock.ThematicBreak);
            cursor.i++;
            continue;
        }
        const heading = parseHeading(line, references);
        if (heading !== null) {
            blocks.push(heading);
            cursor.i++;
            continue;
        }
        if (isBlockQuote(line)) {
            blocks.push(parseBlockQuote(lines, cursor, references, depth));
            continue;
        }
        const table = parseTable(lines, cursor, references);
        if (table !== null) {
            blocks.push(table);
            continue;
        }
        if (listItemMatch(line) !== null) {
            blocks.push(parseList(lines, cursor, references, depth));
            continue;
        }
        blocks.push(parseParagraph(lines, cursor, references));
    }
    return blocks;
}

// Emits lines as plain paragraphs (blank lines separate them) without recursing into any nested-block
// parsing. Used when the nesting cap is hit - preserves all text while bounding recursion.
function flattenToParagraphs(lines, references) {
    const blocks = [];
    const group = [];
    function flush() {
        if (group.length > 0) {
            blocks.push(RichTextBlock.Paragraph(RichTextInlineParser.parse(joinParagraph(group), references)));
            group.length = 0;
        }
    }
    for (const line of lines) {
        if (trimMarkdownWhitespace(line).length === 0) {
            flush();
        } else {
            group.push(line);
        }
    }
    flush();
    return blocks;
}

// MARK: Fenced code

function isFenceStartLine(line) {
    const t = trimMarkdownWhitespace(line);
    return t.startsWith("```") || t.startsWith("~~~");
}

function parseFence(lines, cursor) {
    const trimmed = trimMarkdownWhitespace(lines[cursor.i]);
    let fenceChar;
    if (trimmed.startsWith("```")) {
        fenceChar = "`";
    } else if (trimmed.startsWith("~~~")) {
        fenceChar = "~";
    } else {
        return null;
    }
    const openLength = countLeading(trimmed, fenceChar);
    if (openLength < 3) return null;
    const info = trimMarkdownWhitespace(trimmed.substring(openLength));
    let language = null;
    if (info.length > 0) {
        let n = 0;
        while (n < info.length && !isMarkdownWhitespace(info[n])) n++;
        language = info.substring(0, n);
    }

    const codeLines = [];
    let j = cursor.i + 1;
    while (j < lines.length) {
        const candidate = trimMarkdownWhitespace(lines[j]);
        const isClose = candidate.length > 0 &&
            allEqual(candidate, fenceChar) &&
            candidate.length >= openLength;
        if (isClose) {
            j++;
            break;
        }
        codeLines.push(lines[j]);
        j++;
    }
    cursor.i = j;
    return RichTextBlock.CodeBlock(language, codeLines.join("\n"));
}

// MARK: Headings / rules

function parseHeading(line, references = new Map()) {
    const trimmed = line.substring(countLeading(line, " "));
    const level = countLeading(trimmed, "#");
    if (level < 1 || level > 6) return null;
    const rest = trimmed.substring(level);
    const first = firstOrNull(rest);
    if (first !== null && first !== " ") return null;
    const content = stripClosingHashSequence(trimMarkdownWhitespace(rest));
    return RichTextBlock.Heading(level, RichTextInlineParser.parse(content, references));
}

// Strips a GFM ATX closing sequence: the trailing `\s+#+\s*$` the Swift reference removes with a regex. Done
// as an explicit backward scan (not a regex) so it is O(1) in the no-match case and can never catastrophically
// backtrack - a `Regex("\\s+#+\\s*$")` on a long interior-whitespace, no-'#' heading line (e.g.
// "a" + " ".repeat(100_000) + "b") is O(n^2) in a backtracking engine, which would break the parser's totality /
// streaming-safety guarantee. Semantically identical to the reference: the closing '#'s are only a closing
// sequence when preceded by whitespace, so "# C#" keeps its '#'. Whitespace here is ICU's `\s`
// (`[\t\n\f\r\p{Z}]`) - what the reference's NSRegularExpression uses.
function stripClosingHashSequence(content) {
    let end = content.length;
    while (end > 0 && isIcuWhitespace(content[end - 1])) end--;   // \s*$
    const hashEnd = end;
    while (end > 0 && content[end - 1] === "#") end--;            // #+
    if (end === hashEnd) return content;                          // no '#' run -> not a closing sequence
    const wsEnd = end;
    while (end > 0 && isIcuWhitespace(content[end - 1])) end--;   // \s+ (required before the '#'s)
    if (end === wsEnd) return content;                            // no whitespace before the '#'s ("# C#")
    return content.substring(0, end);
}

function isThematicBreak(line) {
    const t = trimMarkdownWhitespace(line);
    if (t.length < 3) return false;
    const distinct = new Set();
    for (let k = 0; k < t.length; k++) {
        if (t[k] !== " ") distinct.add(t[k]);
    }
    if (distinct.size !== 1) return false;
    const c = distinct.values().next().value;
    if (c !== "-" && c !== "*" && c !== "_") return false;
    let count = 0;
    for (let k = 0; k < t.length; k++) {
        if (t[k] === c) count++;
    }
    return count >= 3;
}

// MARK: Block quote

function isBlockQuote(line) {
    return firstOrNull(line.substring(countLeading(line, " "))) === ">";
}

function parseBlockQuote(lines, cursor, references, depth) {
    const inner = [];
    while (cursor.i < lines.length) {
        const stripped = lines[cursor.i].substring(countLeading(lines[cursor.i], " "));
        if (firstOrNull(stripped) === ">") {
            let rest = stripped.substring(1);
            if (firstOrNull(rest) === " ") {
                rest = rest.substring(1);
            }
            inner.push(rest);
            cursor.i++;
        } else {
            break;
        }
    }
    return RichTextBlock.BlockQuote(parseBlocks(inner, references, depth + 1));
}

// MARK: Lists

// A list marker: { ordered, start, indent, contentIndent, content }.
function ListMarker(ordered, start, indent, contentIndent, content) {
    return { ordered, start, indent, contentIndent, content };
}

function listItemMatch(line) {
    const indent = countLeading(line, " ");
    const afterIndent = line.substring(indent);
    const first = firstOrNull(afterIndent);
    if (first === null) return null;

    if (first === "-" || first === "*" || first === "+") {
        const afterMarker = afterIndent.substring(1);
        if (firstOrNull(afterMarker) !== " ") return null;
        const spaces = countLeading(afterMarker, " ");
        const content = afterMarker.substring(spaces);
        return ListMarker(false, 1, indent, indent + 1 + spaces, content);
    }

    let digitCount = 0;
    while (digitCount < afterIndent.length && isMarkdownNumber(afterIndent[digitCount])) digitCount++;
    if (digitCount > 0) {
        const digits = afterIndent.substring(0, digitCount);
        const afterDigits = afterIndent.substring(digitCount);
        const delim = firstOrNull(afterDigits);
        if (delim !== "." && delim !== ")") return null;
        const afterDelim = afterDigits.substring(1);
        if (firstOrNull(afterDelim) !== " ") return null;
        const spaces = countLeading(afterDelim, " ");
        const content = afterDelim.substring(spaces);
        const parsed = toIntOrNull(digits);
        return ListMarker(true, parsed === null ? 1 : parsed, indent, indent + digits.length + 1 + spaces, content);
    }

    return null;
}

function parseList(lines, cursor, references, depth) {
    const first = listItemMatch(lines[cursor.i]);
    const ordered = first.ordered;
    const baseIndent = first.indent;
    const items = [];
    let loose = false;

    while (cursor.i < lines.length) {
        const marker = listItemMatch(lines[cursor.i]);
        if (marker === null || marker.indent !== baseIndent || marker.ordered !== ordered) {
            break;
        }
        const contentIndent = marker.contentIndent;
        const itemLines = [marker.content];
        cursor.i++;

        while (cursor.i < lines.length) {
            const line = lines[cursor.i];
            if (trimMarkdownWhitespace(line).length === 0) {
                const next = cursor.i + 1 < lines.length ? lines[cursor.i + 1] : null;
                let continues;
                if (next !== null) {
                    const lead = countLeading(next, " ");
                    if (lead >= contentIndent) {
                        continues = true;
                    } else {
                        const nextMarker = listItemMatch(next);
                        continues = nextMarker !== null && nextMarker.indent === baseIndent;
                    }
                } else {
                    continues = false;
                }
                if (continues) {
                    loose = true;
                    itemLines.push("");
                    cursor.i++;
                    continue;
                }
                break;
            }
            const sibling = listItemMatch(line);
            if (sibling !== null && sibling.indent === baseIndent) {
                break;
            }
            const lead = countLeading(line, " ");
            if (lead >= contentIndent) {
                itemLines.push(line.substring(contentIndent));
                cursor.i++;
            } else if ((sibling !== null ? sibling.indent : -1) > baseIndent) {
                itemLines.push(line.substring(Math.min(contentIndent, lead)));
                cursor.i++;
            } else {
                itemLines.push(line);
                cursor.i++;
            }
        }
        items.push(parseBlocks(itemLines, references, depth + 1));
    }

    return RichTextBlock.ListBlock(ordered, first.start, !loose, items);
}

// MARK: Tables (GFM)

function parseTable(lines, cursor, references) {
    if (!lines[cursor.i].includes("|") || cursor.i + 1 >= lines.length || !isTableDelimiter(lines[cursor.i + 1])) {
        return null;
    }
    const headers = splitTableRow(lines[cursor.i]).map((cell) => RichTextInlineParser.parse(cell, references));
    const alignments = parseAlignments(lines[cursor.i + 1]);
    const rows = [];
    let j = cursor.i + 2;
    while (j < lines.length) {
        const line = lines[j];
        if (trimMarkdownWhitespace(line).length === 0 || !line.includes("|")) {
            break;
        }
        rows.push(splitTableRow(line).map((cell) => RichTextInlineParser.parse(cell, references)));
        j++;
    }
    cursor.i = j;
    return RichTextBlock.Table(headers, alignments, rows);
}

function isTableDelimiter(line) {
    const t = trimMarkdownWhitespace(line);
    if (!t.includes("-") || !t.includes("|")) return false;
    for (const c of t) {
        if (c !== "|" && c !== ":" && c !== "-" && c !== " ") return false;
    }
    return true;
}

function splitTableRow(line) {
    let t = trimMarkdownWhitespace(line);
    if (t.startsWith("|")) t = t.substring(1);
    if (t.endsWith("|")) t = t.substring(0, t.length - 1);
    return t.split("|").map((cell) => trimMarkdownWhitespace(cell));
}

function parseAlignments(line) {
    return splitTableRow(line).map((cell) => {
        const left = cell.startsWith(":");
        const right = cell.endsWith(":");
        if (left && right) return RichTextColumnAlignment.CENTER;
        if (right) return RichTextColumnAlignment.RIGHT;
        if (left) return RichTextColumnAlignment.LEFT;
        return RichTextColumnAlignment.NONE;
    });
}

// MARK: Paragraph

function parseParagraph(lines, cursor, references) {
    const collected = [];
    while (cursor.i < lines.length) {
        const line = lines[cursor.i];
        if (trimMarkdownWhitespace(line).length === 0) break;
        if (isThematicBreak(line) || isFenceStartLine(line) || isBlockQuote(line) ||
            parseHeading(line) !== null || listItemMatch(line) !== null
        ) {
            break;
        }
        if (line.includes("|") && cursor.i + 1 < lines.length && isTableDelimiter(lines[cursor.i + 1])) {
            break;
        }
        collected.push(line);
        cursor.i++;
    }
    return RichTextBlock.Paragraph(RichTextInlineParser.parse(joinParagraph(collected), references));
}

function joinParagraph(lines) {
    let result = "";
    for (let index = 0; index < lines.length; index++) {
        const raw = lines[index];
        const hardBreak = raw.endsWith("  ") || raw.endsWith("\\");
        // Kotlin: raw.trimEnd(' ')
        let end = raw.length;
        while (end > 0 && raw[end - 1] === " ") end--;
        let line = raw.substring(0, end);
        if (hardBreak && line.endsWith("\\")) {
            line = line.substring(0, line.length - 1);
        }
        result += line;
        if (index < lines.length - 1) {
            result += hardBreak ? "\u2028" : " ";
        }
    }
    return result;
}

// MARK: - Inline parser

// Recursion-depth cap for the structural helpers. Real inline nesting never approaches this; past it
// markup characters are emitted literally so a crafted deep/unbalanced nest cannot blow the stack.
const MAX_DEPTH = 32;

// Kotlin's Int.MAX_VALUE, the "no entry" value of the unclosedFrom map.
const INT_MAX = 2147483647;

// The characters a backslash may escape (Swift: "\\`*_{}[]()#+-.!~>|\"<&").
const ESCAPABLE = "\\`*_{}[]()#+-.!~>|\"<&";

// ASCII punctuation for the flanking rules (with Unicode punctuation, isFlankingPunctuation).
const ASCII_PUNCTUATION = "!\"#$%&'()*+,-./:;<=>?@[\\]^_`{|}~";

// Unicode general category P* (Pc, Pd, Ps, Pe, Pi, Pf, Po).
const PUNCTUATION = /^\p{P}$/u;

// The named entities decoded: the common ones. Others stay literal.
const NAMED_ENTITIES = new Map([
    ["amp", "&"], ["lt", "<"], ["gt", ">"], ["quot", "\""], ["apos", "'"], ["nbsp", "\u00A0"],
    ["copy", "\u00A9"], ["reg", "\u00AE"], ["trade", "\u2122"], ["hellip", "\u2026"],
    ["mdash", "\u2014"], ["ndash", "\u2013"], ["lsquo", "\u2018"], ["rsquo", "\u2019"],
    ["ldquo", "\u201C"], ["rdquo", "\u201D"], ["laquo", "\u00AB"], ["raquo", "\u00BB"],
    ["bull", "\u2022"], ["middot", "\u00B7"], ["deg", "\u00B0"], ["plusmn", "\u00B1"],
    ["times", "\u00D7"], ["divide", "\u00F7"], ["euro", "\u20AC"], ["pound", "\u00A3"],
    ["yen", "\u00A5"], ["cent", "\u00A2"], ["sect", "\u00A7"], ["para", "\u00B6"],
    ["larr", "\u2190"], ["rarr", "\u2192"], ["uarr", "\u2191"], ["darr", "\u2193"],
    ["harr", "\u2194"], ["ne", "\u2260"], ["le", "\u2264"], ["ge", "\u2265"],
]);

// Whitespace for flanking: the start and end of the text count as whitespace, as do line breaks.
// (c is a one-character string, or null outside the text.)
function isFlankingWhitespace(c) {
    return c === null || isWhitespace(c);
}

// ASCII punctuation, or a Unicode punctuation character (general category P*).
function isFlankingPunctuation(c) {
    if (c === null) return false;
    if (ASCII_PUNCTUATION.includes(c)) return true;
    if (c < "\u0080") return false;
    return PUNCTUATION.test(c);
}

function isAsciiLetter(c) {
    return (c >= "a" && c <= "z") || (c >= "A" && c <= "Z");
}

function isAsciiLetterOrDigit(c) {
    return isAsciiLetter(c) || (c >= "0" && c <= "9");
}

// A scheme of 2 to 32 letters, digits, + . or - (starting with a letter), a colon, and the rest.
function isAutolinkURI(s) {
    const colon = s.indexOf(":");
    if (colon < 0) return false;
    const scheme = s.substring(0, colon);
    if (scheme.length < 2 || scheme.length > 32 || !isAsciiLetter(scheme[0])) return false;
    for (const c of scheme) {
        if (!(isAsciiLetterOrDigit(c) || c === "+" || c === "." || c === "-")) return false;
    }
    return true;
}

// user@host.domain: the local part of letters, digits and .!#$%&'*+/=?^_`{|}~-, the host of labels of
// letters, digits and hyphens.
function isAutolinkEmail(s) {
    const parts = s.split("@");
    if (parts.length !== 2 || parts[0].length === 0 || parts[1].length === 0) return false;
    const localAllowed = ".!#$%&'*+/=?^_`{|}~-";
    for (const c of parts[0]) {
        if (!(isAsciiLetterOrDigit(c) || localAllowed.includes(c))) return false;
    }
    return parts[1].split(".").every((label) => {
        if (label.length === 0 || label.length > 63 || label[0] === "-" || label[label.length - 1] === "-") {
            return false;
        }
        for (const c of label) {
            if (!(isAsciiLetterOrDigit(c) || c === "-")) return false;
        }
        return true;
    });
}

// The destination inside (...): <with spaces> (spaces as %20, as Apple's parser gives them), else up to
// the first whitespace; a title after it ("Title", 'Title', (Title)) is left out.
function linkDestination(raw) {
    const trimmed = trimMarkdownWhitespace(raw);
    if (trimmed.startsWith("<")) {
        const close = trimmed.indexOf(">");
        if (close >= 0) {
            return trimmed.substring(1, close).split(" ").join("%20");
        }
    }
    let n = 0;
    while (n < trimmed.length && !isWhitespace(trimmed[n])) n++;
    return trimmed.substring(0, n);
}

// The result of parseRuns: the nodes, and whether the stop marker was found.
function Runs(nodes, matched) {
    return { nodes, matched };
}

// The flanking facts of a marker run.
function Flanking(left, right, before, after) {
    return { left, right, before, after };
}

class RichTextInlineParser {
    constructor(text, references) {
        this.references = references;
        this.chars = text;
        this.pos = 0;

        // Precomputed last index of ']' / ')' (or -1). Lets a link/image bail out in O(1) when no closing
        // delimiter exists ahead - without it an unbalanced run like "[[[[..." makes every failed parse scan to
        // end-of-input, which combined with the retry-by-one caller is catastrophic (O(2^n) / polynomial).
        this.lastCloseBracket = text.lastIndexOf("]");
        this.lastCloseParen = text.lastIndexOf(")");

        // Where an opener of each marker run ("*", "**", "_", "~~"...) first searched to the end of its scope
        // (the text, or the link text it is in) without finding its closer: a later opener of the same run in
        // that scope finds none either, so it stays literal at once. Without it, openers that cannot close each
        // other (a long run of "*" or "_") nest attempts inside attempts and the parse takes exponential time.
        // parseLink gives the link text a scope of its own.
        this.unclosedFrom = new Map();
        // Openers that found their closer: the failed search of an earlier opener ran past them, so they lie
        // after its unclosedFrom entry, yet their own search succeeds ("*a *b* c": *b* still emphasizes).
        this.closedAt = new Set();
        // The marker run measured last, as { first, last } (inclusive): each position in a long run asks for the
        // same run, and measuring it anew every time made a run of n markers take n * n steps. The empty range.
        this.lastRun = { first: 1, last: 0 };
    }

    static parse(text, references = new Map()) {
        const parser = new RichTextInlineParser(text, references);
        return RichTextAutolinker.link(parser.parseRuns(null, 0).nodes);
    }

    // `inLink`: the runs are inside link text, where a span opened there must also close there.
    parseRuns(stop, depth, inLink = false) {
        const chars = this.chars;
        const nodes = [];
        let buffer = "";
        // Past the cap, stop treating markup as structural: emit it literally (advance by one). No text is lost -
        // everything becomes plain text - and recursion is bounded.
        const allowStructural = depth <= MAX_DEPTH;

        const flush = () => {
            if (buffer.length > 0) {
                nodes.push(RichTextInline.Text(buffer));
                buffer = "";
            }
        };

        while (this.pos < chars.length) {
            if (stop !== null && this.matches(stop, this.pos) && this.isCloser(stop, this.pos)) {
                this.pos += stop.length;
                flush();
                return Runs(nodes, true);
            }
            // The ']' ending the link text ends a span opened inside it unclosed, as in CommonMark: "[*a](u) b*"
            // is a link "*a", not emphasis reaching out of the brackets.
            if (inLink && chars[this.pos] === "]") {
                flush();
                return Runs(nodes, false);
            }

            const c = chars[this.pos];
            switch (c) {
            case "\\":
                if (this.pos + 1 < chars.length && this.isEscapable(chars[this.pos + 1])) {
                    buffer += chars[this.pos + 1];
                    this.pos += 2;
                } else {
                    buffer += c;
                    this.pos += 1;
                }
                break;
            case "\u2028":
                flush();
                nodes.push(RichTextInline.LineBreak);
                this.pos += 1;
                break;
            case "`": {
                const node = allowStructural ? this.parseCodeSpan() : null;
                if (node !== null) {
                    flush();
                    nodes.push(node);
                } else {
                    buffer += c;
                    this.pos += 1;
                }
                break;
            }
            case "*":
            case "_":
            case "~": {
                const node = allowStructural ? this.parseEmphasis(c, depth, inLink) : null;
                if (node !== null) {
                    flush();
                    nodes.push(node);
                } else {
                    buffer += c;
                    this.pos += 1;
                }
                break;
            }
            case "!": {
                const node = allowStructural ? this.parseImage() : null;
                if (node !== null) {
                    flush();
                    nodes.push(node);
                } else {
                    buffer += c;
                    this.pos += 1;
                }
                break;
            }
            case "[": {
                const link = allowStructural ? this.parseLink(depth) : null;
                if (link !== null) {
                    flush();
                    for (const item of link) nodes.push(item);
                } else {
                    buffer += c;
                    this.pos += 1;
                }
                break;
            }
            case "<": {
                const node = allowStructural ? this.parseAngleAutolink() : null;
                if (node !== null) {
                    flush();
                    nodes.push(node);
                } else {
                    buffer += c;
                    this.pos += 1;
                }
                break;
            }
            case "&": {
                const decoded = this.parseEntity();
                if (decoded !== null) {
                    buffer += decoded;
                } else {
                    buffer += c;
                    this.pos += 1;
                }
                break;
            }
            default:
                buffer += c;
                this.pos += 1;
                break;
            }
        }

        flush();
        return Runs(nodes, false);
    }

    matches(s, index) {
        return this.chars.startsWith(s, index);
    }

    isEscapable(c) {
        return ESCAPABLE.includes(c);
    }

    // MARK: Flanking (CommonMark 0.29, "left-flanking delimiter run")

    charAt(index) {
        return index >= 0 && index < this.chars.length ? this.chars[index] : null;
    }

    // The whole run of `marker` around `index`, so a run is judged as one, as CommonMark does. Returns
    // { first, last } (inclusive), like Kotlin's IntRange.
    runAround(marker, index) {
        const chars = this.chars;
        const cached = this.lastRun;
        if (index >= cached.first && index <= cached.last && chars[index] === marker) return cached;
        let start = index;
        while (start > 0 && chars[start - 1] === marker) start -= 1;
        let end = index;
        while (end < chars.length && chars[end] === marker) end += 1;
        this.lastRun = { first: start, last: end - 1 };
        return this.lastRun;
    }

    flanking(run) {
        const before = this.charAt(run.first - 1);
        const after = this.charAt(run.last + 1);
        const left = !isFlankingWhitespace(after) &&
            (!isFlankingPunctuation(after) || isFlankingWhitespace(before) || isFlankingPunctuation(before));
        const right = !isFlankingWhitespace(before) &&
            (!isFlankingPunctuation(before) || isFlankingWhitespace(after) || isFlankingPunctuation(after));
        return Flanking(left, right, before, after);
    }

    // Whether the run of `marker` at `index` can open emphasis: `*` when left-flanking; `_` also not inside a
    // word (snake_case_word).
    canOpen(marker, index) {
        const f = this.flanking(this.runAround(marker, index));
        return marker === "_" ? f.left && (!f.right || isFlankingPunctuation(f.before)) : f.left;
    }

    // Whether the run of `marker` at `index` can close emphasis: `*` when right-flanking; `_` also not inside a
    // word.
    canClose(marker, index) {
        const f = this.flanking(this.runAround(marker, index));
        return marker === "_" ? f.right && (!f.left || isFlankingPunctuation(f.after)) : f.right;
    }

    // A stop closes the runs it ends: an emphasis stop only where its run can close.
    isCloser(stop, index) {
        if (stop.length === 0) return true;
        const marker = stop[0];
        if (marker !== "*" && marker !== "_") return true;
        return this.canClose(marker, index);
    }

    // MARK: Entities

    // &name; (a common named entity), &#123; or &#x1F600; at pos: its text, pos past it; null when there is none
    // (the & is literal).
    parseEntity() {
        const chars = this.chars;
        let j = this.pos + 1;
        let body = "";
        while (j < chars.length && chars[j] !== ";" && body.length < 32) {
            body += chars[j];
            j += 1;
        }
        if (!(j < chars.length && chars[j] === ";") || body.length === 0) return null;
        const name = body;
        let decoded = null;
        if (name.startsWith("#")) {
            const digits = name.substring(1);
            const hex = digits.startsWith("x") || digits.startsWith("X");
            const number = hex ? digits.substring(1) : digits;
            const maxDigits = hex ? 6 : 7;
            const radix = hex ? 16 : 10;
            // ASCII digits only: parseInt would also stop at, not take, other scripts' digits.
            const isDigit = (c) => (c >= "0" && c <= "9") || (hex && ((c >= "a" && c <= "f") || (c >= "A" && c <= "F")));
            let allDigits = true;
            for (const c of number) {
                if (!isDigit(c)) {
                    allDigits = false;
                    break;
                }
            }
            if (number.length > 0 && number.length <= maxDigits && allDigits) {
                const value = parseInt(number, radix);
                const valid = value !== 0 && value <= 0x10FFFF && !(value >= 0xD800 && value <= 0xDFFF);
                decoded = valid ? String.fromCodePoint(value) : "\uFFFD";
            }
        } else {
            let allAlnum = true;
            for (const c of name) {
                if (!isAsciiLetterOrDigit(c)) {
                    allAlnum = false;
                    break;
                }
            }
            if (allAlnum) {
                const named = NAMED_ENTITIES.get(name);
                decoded = named === undefined ? null : named;
            }
        }
        if (decoded === null) return null;
        this.pos = j + 1;
        return decoded;
    }

    // MARK: Autolinks

    // <scheme:...> or <user@host> at pos: a link showing the address (mailto: for an email); null when the
    // brackets hold neither (HTML, "a < b > c").
    parseAngleAutolink() {
        const chars = this.chars;
        let j = this.pos + 1;
        let content = "";
        while (j < chars.length && chars[j] !== ">") {
            const c = chars[j];
            if (c === "<" || isWhitespace(c)) return null;
            content += c;
            j += 1;
        }
        if (j >= chars.length || content.length === 0) return null;
        const text = content;
        let url;
        if (isAutolinkURI(text)) {
            url = text;
        } else if (isAutolinkEmail(text)) {
            url = "mailto:" + text;
        } else {
            return null;
        }
        this.pos = j + 1;
        return RichTextInline.Link([RichTextInline.Text(text)], url);
    }

    // ![alt](url) - the alt text is taken literally (image alt is plain text).
    parseImage() {
        const chars = this.chars;
        const start = this.pos;
        if (!(this.pos + 1 < chars.length && chars[this.pos + 1] === "[")) return null;
        this.pos += 2;   // consume '!['
        if (this.pos > this.lastCloseBracket) {   // no ']' ahead: alt text can never close - bail before scanning
            this.pos = start;
            return null;
        }
        let alt = "";
        while (this.pos < chars.length && chars[this.pos] !== "]") {
            alt += chars[this.pos];
            this.pos += 1;
        }
        if (!(this.pos < chars.length && chars[this.pos] === "]" && this.pos + 1 < chars.length && chars[this.pos + 1] === "(")) {
            this.pos = start;
            return null;
        }
        this.pos += 2;   // consume ']('
        if (this.pos > this.lastCloseParen) {   // no ')' ahead: url can never close - bail before scanning
            this.pos = start;
            return null;
        }
        let url = "";
        let depth = 1;
        while (this.pos < chars.length) {
            const c = chars[this.pos];
            if (c === "(") {
                depth += 1;
                url += c;
                this.pos += 1;
            } else if (c === ")") {
                depth -= 1;
                if (depth === 0) {
                    this.pos += 1;
                    return RichTextInline.Image(alt, linkDestination(url));
                }
                url += c;
                this.pos += 1;
            } else {
                url += c;
                this.pos += 1;
            }
        }
        this.pos = start;
        return null;
    }

    parseCodeSpan() {
        const chars = this.chars;
        const start = this.pos;
        let ticks = 0;
        while (this.pos < chars.length && chars[this.pos] === "`") {
            ticks += 1;
            this.pos += 1;
        }
        let j = this.pos;
        while (j < chars.length) {
            if (chars[j] !== "`") {
                j += 1;
                continue;
            }
            let run = 0;
            let k = j;
            while (k < chars.length && chars[k] === "`") {
                run += 1;
                k += 1;
            }
            if (run === ticks) {
                const content = chars.substring(this.pos, j);
                this.pos = k;
                return RichTextInline.Code(trimCodeSpan(content));
            }
            j = k;
        }
        this.pos = start;
        return null;
    }

    // Whether an opener at `start` that searches for `closer` is already known to find none.
    knownUnclosed(closer, start) {
        const from = this.unclosedFrom.has(closer) ? this.unclosedFrom.get(closer) : INT_MAX;
        return start >= from && !this.closedAt.has(start);
    }

    // Records the outcome of the search for `closer` from the opener at `start`. A success is kept only where the
    // search parsed structure (below the depth cap), so a cap artifact is not trusted later.
    record(closer, start, matched, depth) {
        if (matched) {
            if (depth + 1 <= MAX_DEPTH) {
                this.closedAt.add(start);
            }
        } else {
            this.closedAt.delete(start);
            const from = this.unclosedFrom.has(closer) ? this.unclosedFrom.get(closer) : INT_MAX;
            this.unclosedFrom.set(closer, Math.min(from, start));
        }
    }

    parseEmphasis(marker, depth, inLink) {
        const start = this.pos;
        const run = this.runAround(marker, start).last + 1 - start;

        if (marker === "~") {
            if (run < 2 || this.knownUnclosed("~~", start)) {
                this.pos = start;
                return null;
            }
            this.pos = start + 2;
            const inner = this.parseRuns("~~", depth + 1, inLink);
            this.record("~~", start, inner.matched, depth);
            if (inner.matched) {
                return RichTextInline.Strikethrough(inner.nodes);
            }
            this.pos = start;
            return null;
        }

        // A run that cannot open (snake_case_word, 2 * 3 * 4) stays literal.
        if (!this.canOpen(marker, start)) {
            this.pos = start;
            return null;
        }
        const level = Math.min(run, 3);
        const closer = marker.repeat(level);
        if (this.knownUnclosed(closer, start)) {
            this.pos = start;
            return null;
        }
        this.pos = start + level;
        const inner = this.parseRuns(closer, depth + 1, inLink);
        this.record(closer, start, inner.matched, depth);
        if (inner.matched) {
            switch (level) {
            case 1:
                return RichTextInline.Emphasis(inner.nodes);
            case 2:
                return RichTextInline.Strong(inner.nodes);
            default:
                return RichTextInline.Strong([RichTextInline.Emphasis(inner.nodes)]);
            }
        }
        this.pos = start;
        return null;
    }

    // [text](url), [text][ref], [text][] or [ref] at pos: the link; or, for an empty destination ([text]()), its
    // text alone, as Apple's parser shows it. null when it is no link.
    parseLink(depth) {
        const chars = this.chars;
        const start = this.pos;
        this.pos += 1;                              // consume '['
        if (this.pos > this.lastCloseBracket) {     // no ']' ahead: not a link in any form - bail in O(1)
            this.pos = start;
            return null;
        }
        const labelStart = this.pos;
        // The link text is a scope of its own for unclosedFrom: a span opened in it ends at its ']'.
        const outerUnclosed = this.unclosedFrom;
        this.unclosedFrom = new Map();
        const text = this.parseRuns("]", depth + 1, true);
        this.unclosedFrom = outerUnclosed;
        if (!text.matched) {
            this.pos = start;
            return null;
        }
        const labelString = chars.substring(labelStart, this.pos - 1);   // raw label ('pos' is past the ']')

        // Inline link: [text](url)
        if (this.pos < chars.length && chars[this.pos] === "(") {
            if (this.pos + 1 > this.lastCloseParen) {   // no ')' ahead: url can never close - bail before scanning
                this.pos = start;
                return null;
            }
            this.pos += 1;
            let url = "";
            let parenDepth = 1;
            while (this.pos < chars.length) {
                const c = chars[this.pos];
                if (c === "(") {
                    parenDepth += 1;
                    url += c;
                    this.pos += 1;
                } else if (c === ")") {
                    parenDepth -= 1;
                    if (parenDepth === 0) {
                        this.pos += 1;
                        const destination = linkDestination(url);
                        return destination.length === 0 ? text.nodes : [RichTextInline.Link(text.nodes, destination)];
                    }
                    url += c;
                    this.pos += 1;
                } else {
                    url += c;
                    this.pos += 1;
                }
            }
            this.pos = start;
            return null;
        }

        // Reference link: [text][ref] or [text][] (collapsed, reuse the text as the label).
        if (this.pos < chars.length && chars[this.pos] === "[") {
            let j = this.pos + 1;
            while (j < chars.length && chars[j] !== "]") {
                j += 1;
            }
            if (j < chars.length) {
                const refLabel = trimMarkdownWhitespace(chars.substring(this.pos + 1, j));
                const key = (refLabel.length === 0 ? labelString : refLabel).toLowerCase();
                const url = this.references.get(key);
                if (url !== undefined) {
                    this.pos = j + 1;
                    return [RichTextInline.Link(text.nodes, url)];
                }
            }
            this.pos = start;
            return null;
        }

        // Shortcut reference: [ref] - only a link when 'ref' is a defined label (else falls through to literal,
        // so documents without reference definitions are unaffected).
        const url = this.references.get(labelString.toLowerCase());
        if (url !== undefined) {
            return [RichTextInline.Link(text.nodes, url)];
        }

        this.pos = start;
        return null;
    }
}

function trimCodeSpan(s) {
    if (s.length >= 2 && s[0] === " " && s[s.length - 1] === " " && !allEqual(s, " ")) {
        return s.substring(1, s.length - 1);
    }
    return s;
}
