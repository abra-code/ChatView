import { RichTextInline } from "../model/RichTextModel.js";

// A post-pass over inline nodes that turns bare URLs and email addresses in plain text into links (GFM's
// autolink extension), so a URL typed without [](...) is still tappable. It runs after inline parsing, walking
// only `Text` nodes and recursing into emphasis / strong / strikethrough - it deliberately does NOT touch `Code`
// or an existing `Link` (so a URL inside inline code, or the visible text of a real link, is left alone).
//
// A port of android/richtext/.../markdown/RichTextAutolinker.kt, itself a 1:1 port of the Swift
// RichTextAutolinker: the rules are those of cmark-gfm's autolink extension, the parser behind Apple's
// AttributedString(markdown:), so a bare URL links where it does in SwiftUI's Text:
// - http://, https:// and ftp:// URLs, and www. hosts (lower case, after a space, a line start or one of
//   * _ ~ ( ), which get http://; a bare domain such as example.com stays text.
// - email addresses, which get mailto:, and mailto: and xmpp: addresses as written.
// - the URL runs to a space or a '<', then trailing ? ! . , : * _ ~ ' " are dropped, an unbalanced ')', and a
//   trailing entity-like "&name;".
// - a host with an underscore in one of its last two labels is not linked, unless it has more than 10 labels.
// It works on code points, as the Swift version works on Unicode scalars.

const TRAILING = "?!.,:*_~'\"";
const ASCII_PUNCTUATION = "!\"#$%&'()*+,-./:;<=>?@[\\]^_`{|}~";

// Zs, Pc, Pd, Ps, Pe, Pi, Pf, Po: the categories Kotlin's isHostChar rejects for non-ASCII characters.
const NON_HOST_CATEGORY = /^[\p{Zs}\p{Pc}\p{Pd}\p{Ps}\p{Pe}\p{Pi}\p{Pf}\p{Po}]$/u;

// The code points of a string (Kotlin: text.codePoints().toArray()).
function codePointsOf(text) {
    return Array.from(text, (ch) => ch.codePointAt(0));
}

// A Found: a link found in the text, as a code point range and the URL to link to.
function Found(start, end, url) {
    return { start, end, url };
}

export const RichTextAutolinker = Object.freeze({
    link(nodes) {
        const result = [];
        let index = 0;
        while (index < nodes.length) {
            const node = nodes[index];
            switch (node.kind) {
            case "Text": {
                // Adjacent text nodes are scanned as one text, as a URL may span them.
                let end = index;
                let text = "";
                while (end < nodes.length) {
                    const piece = nodes[end];
                    if (piece.kind !== "Text") break;
                    text += piece.value;
                    end++;
                }
                const linked = split(text, wwwMayFollowInline(index === 0 ? null : nodes[index - 1]));
                if (linked.length === 1 && linked[0].kind === "Text") {
                    for (let k = index; k < end; k++) result.push(nodes[k]);
                } else {
                    for (const item of linked) result.push(item);
                }
                index = end;
                break;
            }
            case "Emphasis":
                result.push(RichTextInline.Emphasis(RichTextAutolinker.link(node.children)));
                index++;
                break;
            case "Strong":
                result.push(RichTextInline.Strong(RichTextAutolinker.link(node.children)));
                index++;
                break;
            case "Strikethrough":
                result.push(RichTextInline.Strikethrough(RichTextAutolinker.link(node.children)));
                index++;
                break;
            default:
                // Code, Link, Image, LineBreak
                result.push(node);
                index++;
                break;
            }
        }
        return result;
    },
});

// Whether a www. host at the start of a text may link after `previous`: cmark-gfm allows one after a line
// start, a space, or * _ ~ (, which is what precedes text that begins a paragraph or an emphasis span or
// follows one; not after the backtick of a code span or the ')' of a link or image.
// (The Kotlin overload taking an inline node; the overload taking a code point is wwwMayFollow.)
function wwwMayFollowInline(previous) {
    if (previous === null) return true;
    switch (previous.kind) {
    case "Emphasis":
    case "Strong":
    case "Strikethrough":
    case "LineBreak":
        return true;
    default:
        // Text, Code, Link, Image
        return false;
    }
}

// MARK: Splitting a text

function split(text, wwwAllowedAtStart) {
    const s = codePointsOf(text);
    const found = [];
    // URLs and www. hosts, left to right, as cmark-gfm finds them while it parses the line.
    let position = 0;
    let segmentStart = 0;
    while (position < s.length) {
        const c = s[position];
        let match = null;
        if (c === 0x3A) { // ':'
            match = urlMatch(s, position, segmentStart);
        } else if (c === 0x77) { // 'w'
            const allowed = position === 0 ? wwwAllowedAtStart : wwwMayFollow(s[position - 1]);
            match = allowed ? wwwMatch(s, position) : null;
        }
        if (match !== null) {
            found.push(match);
            position = match.end;
            segmentStart = match.end;
        } else {
            position++;
        }
    }
    // Then email addresses, in the text left between them (cmark-gfm's pass after parsing).
    const all = [];
    let cursor = 0;
    for (const link of found.concat([Found(s.length, s.length, "")])) {
        for (const email of emailMatches(s, cursor, link.start)) all.push(email);
        if (link.start < link.end) all.push(link);
        cursor = link.end;
    }
    if (all.length === 0) return [RichTextInline.Text(text)];
    const result = [];
    cursor = 0;
    for (const link of all) {
        if (link.start > cursor) result.push(RichTextInline.Text(string(s, cursor, link.start)));
        result.push(RichTextInline.Link([RichTextInline.Text(string(s, link.start, link.end))], link.url));
        cursor = link.end;
    }
    if (cursor < s.length) result.push(RichTextInline.Text(string(s, cursor, s.length)));
    return result;
}

function wwwMayFollow(c) {
    return c === 0x2A || c === 0x5F || c === 0x7E || c === 0x28 || isSpace(c); // * _ ~ (
}

// MARK: Matchers (cmark-gfm's extensions/autolink.c)

// A URL whose "://" starts at `colon`: the scheme is the letters before it (not before `from`, the end of the
// previous link), and must be http, https or ftp.
function urlMatch(s, colon, from) {
    if (colon + 3 >= s.length || s[colon + 1] !== 0x2F || s[colon + 2] !== 0x2F) return null;
    let start = colon;
    while (start > from && isAlpha(s[start - 1])) start--;
    const scheme = string(s, start, colon).toLowerCase();
    if ((scheme !== "http" && scheme !== "https" && scheme !== "ftp") || !isHostChar(s[colon + 3])) return null;
    const domain = domainLength(s, colon + 3, true);
    if (domain === null) return null;
    let end = colon + 3 + domain;
    while (end < s.length && !isSpace(s[end]) && s[end] !== 0x3C) end++;
    end = trimmedEnd(s, start, end);
    return Found(start, end, string(s, start, end));
}

function wwwMatch(s, start) {
    if (start + 4 > s.length || s[start] !== 0x77 || s[start + 1] !== 0x77 || s[start + 2] !== 0x77 ||
        s[start + 3] !== 0x2E
    ) return null;
    const domain = domainLength(s, start, false);
    if (domain === null) return null;
    let end = start + domain;
    while (end < s.length && !isSpace(s[end]) && s[end] !== 0x3C) end++;
    end = trimmedEnd(s, start, end);
    if (end <= start) return null;
    return Found(start, end, "http://" + string(s, start, end));
}

// The length of the host at `from` (its first character is taken as valid), or null when an underscore is in
// one of its last two labels, or when `allowShort` is false and it has no dot. Like cmark-gfm's check_domain,
// it never looks at the text's last character.
function domainLength(s, from, allowShort) {
    const size = s.length - from;
    let i = 1;
    let dots = 0;
    let underscoresBefore = 0;
    let underscores = 0;
    while (i < size - 1) {
        if (s[from + i] === 0x5C && i < size - 2) i++; // backslash
        const c = s[from + i];
        if (c === 0x5F) { // '_'
            underscores++;
        } else if (c === 0x2E) { // '.'
            underscoresBefore = underscores;
            underscores = 0;
            dots++;
        } else if (!isHostChar(c) && c !== 0x2D) { // '-'
            break;
        }
        i++;
    }
    // A host of more than 10 labels is taken despite the underscores, as cmark-gfm does: without this a run of
    // "_www." hosts makes the scan quadratic.
    if ((underscoresBefore > 0 || underscores > 0) && dots <= 10) return null;
    if (!allowShort && dots === 0) return null;
    return Math.max(i, 1);
}

// Where a link from `start` to `end` really ends: before any '<', without trailing punctuation, an unbalanced
// ')' or a trailing "&name;" (cmark-gfm's autolink_delim).
function trimmedEnd(s, start, end) {
    for (let k = start; k < end; k++) {
        if (s[k] === 0x3C) {
            end = k;
            break;
        }
    }
    let opening = 0;
    let closing = 0;
    for (let k = start; k < end; k++) {
        if (s[k] === 0x28) opening++; else if (s[k] === 0x29) closing++;
    }
    while (end > start) {
        const last = s[end - 1];
        if (last < 128 && TRAILING.indexOf(String.fromCharCode(last)) >= 0) {
            end--;
        } else if (last === 0x3B) { // ';'
            let entityStart = end - 2;
            while (entityStart > start && isAlpha(s[entityStart])) entityStart--;
            if (entityStart < end - 2 && s[entityStart] === 0x26) end = entityStart; else end--;
        } else if (last === 0x29 && closing > opening) {
            // Only a ')' changes the counts: the other dropped characters are not brackets.
            closing--;
            end--;
        } else {
            break;
        }
    }
    return end;
}

// Email addresses in s[from until to] (cmark-gfm's postprocess_text): local part letters, digits and
// . + - _, a domain of letters, digits, - and _ with a dot followed by a letter or digit, ending in a letter
// or a dot (dropped). "mailto:" or "xmpp:" right before the local part is kept in the link.
function emailMatches(s, from, to) {
    const result = [];
    let offset = from;
    while (offset < to) {
        let at = -1;
        for (let k = offset; k < to; k++) {
            if (s[k] === 0x40) { // '@'
                at = k;
                break;
            }
        }
        if (at < 0) break;
        let rewind = 0;
        let autoMailto = true;
        let isXMPP = false;
        while (at - rewind > offset) {
            const c = s[at - rewind - 1];
            if (isAlnum(c) || (c < 128 && ".+-_".indexOf(String.fromCharCode(c)) >= 0)) {
                rewind++;
                continue;
            }
            if (c === 0x3A) { // ':'
                if (hasProtocol("mailto:", s, at - rewind, offset)) {
                    autoMailto = false;
                    rewind++;
                    continue;
                }
                if (hasProtocol("xmpp:", s, at - rewind, offset)) {
                    autoMailto = false;
                    isXMPP = true;
                    rewind++;
                    continue;
                }
            }
            break;
        }
        if (rewind === 0) {
            offset = at + 1;
            continue;
        }
        let end = at;
        let ats = 0;
        let dots = 0;
        while (end < to) {
            const c = s[end];
            if (isAlnum(c)) {
                end++;
                continue;
            }
            if (c === 0x40) {
                ats++;
                // No address now: stopping here keeps a long run of @s linear.
                if (ats > 1) break;
            } else if (c === 0x2E && end < to - 1 && isAlnum(s[end + 1])) {
                dots++;
            } else if (c === 0x2F && isXMPP) { // '/'
                end++;
                continue;
            } else if (c !== 0x2D && c !== 0x5F) { // '-' '_'
                break;
            }
            end++;
        }
        const length = end - at;
        if (length < 2 || ats !== 1 || dots === 0 || (!isAlpha(s[end - 1]) && s[end - 1] !== 0x2E)) {
            offset = at + 1;
            continue;
        }
        end = trimmedEnd(s, at, end);
        if (end === at) {
            offset = at + 1;
            continue;
        }
        const start = at - rewind;
        const address = string(s, start, end);
        result.push(Found(start, end, autoMailto ? "mailto:" + address : address));
        offset = end;
    }
    return result;
}

// Whether `name` ("mailto:") ends right before `before`, at `from` or after a character that is not a letter or
// digit.
function hasProtocol(name, s, before, from) {
    const start = before - name.length;
    if (start < from || string(s, start, before) !== name) return false;
    return start === from || !isAlnum(s[start - 1]);
}

// MARK: Character classes (cmark's, which are ASCII but for the host characters)

function isAlpha(c) {
    return (c >= 0x61 && c <= 0x7A) || (c >= 0x41 && c <= 0x5A);
}

function isAlnum(c) {
    return isAlpha(c) || (c >= 0x30 && c <= 0x39);
}

function isSpace(c) {
    return c === 0x20 || (c >= 9 && c <= 13);
}

// A host character: not white space and not punctuation, in Unicode's sense.
function isHostChar(c) {
    if (c < 128) return !isSpace(c) && ASCII_PUNCTUATION.indexOf(String.fromCharCode(c)) < 0;
    return !NON_HOST_CATEGORY.test(String.fromCodePoint(c));
}

// The text of the code points s[start until end] (Kotlin: String(s, start, end - start)).
function string(s, start, end) {
    let out = "";
    for (let k = start; k < end; k++) out += String.fromCodePoint(s[k]);
    return out;
}
