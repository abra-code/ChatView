// Relative image paths resolved against the location of the document itself: `![](img/a.png)` in a Markdown file
// names a picture beside that file, and in a page served from https://example.test/docs/ a picture on that server.
// A string of Markdown has no location, so the caller supplies it.
// A port of Sources/RichText/Model/RichTextDocument+BaseURL.swift (Kotlin: model/RichTextDocumentBaseUrl.kt).
//
// The browser URL parser resolves the path. To give the strings Swift gives, the relative path is first
// percent-encoded as Swift URL(string:) encodes it (a space, a letter outside ASCII, "|", a "%" that starts no
// escape, a second "#"), so the parser leaves it as it is, and ".." stops at the root in both. Where the browser
// still differs, it gives what an <img src> on the page would load:
// - an apostrophe in a query becomes %27;
// - "%2e%2e" counts as "..";
// - the base is normalized (a host in lower case, a default port dropped, a Windows drive kept under "/");
// - "//[::1]/a.png" stays relative, as in Kotlin, since "[" is encoded first.
// Three or more slashes against a web page ("///a.png") stay relative: the browser would read "a.png" as a host,
// where Swift gives a URL with an empty host that never loads.

import { RichTextBlock, RichTextInline } from "./RichTextModel.js";

/**
 * A copy of `blocks` whose relative image URLs (those without a scheme, such as `img/a.png`, `../b.jpg` or
 * `/c.png`) are resolved against `base`, the URL of the document itself (a string or a URL): the URL of a file
 * (`file:///docs/read.md`), of a folder ending in "/", or of a web page. Resolved against a web page, the
 * images are remote and follow RichTextRemoteImages. Absolute URLs, links and everything else are left as they
 * are, and a path that cannot be resolved stays relative (its image is unavailable). A base the URL parser
 * refuses resolves nothing.
 */
export function resolvingImageURLs(blocks, base) {
    let baseURL;
    try {
        baseURL = base instanceof URL ? base : new URL(String(base));
    } catch {
        return blocks;
    }
    return blocks.map((block) => resolveBlock(block, baseURL));
}

function resolveBlock(block, base) {
    switch (block.kind) {
        case "Heading":
            return RichTextBlock.Heading(block.level, resolveInlines(block.inlines, base));
        case "Paragraph":
            return RichTextBlock.Paragraph(resolveInlines(block.inlines, base));
        case "BlockQuote":
            return RichTextBlock.BlockQuote(block.blocks.map((child) => resolveBlock(child, base)));
        case "ListBlock":
            return RichTextBlock.ListBlock(block.ordered, block.start, block.tight,
                block.items.map((item) => item.map((child) => resolveBlock(child, base))));
        case "Table":
            return RichTextBlock.Table(block.headers.map((cell) => resolveInlines(cell, base)), block.alignments,
                block.rows.map((row) => row.map((cell) => resolveInlines(cell, base))));
        default:
            return block;
    }
}

function resolveInlines(inlines, base) {
    return inlines.map((inline) => resolveInline(inline, base));
}

function resolveInline(inline, base) {
    switch (inline.kind) {
        case "Image":
            return RichTextInline.Image(inline.alt, resolvedImageURL(inline.url, base));
        case "Emphasis":
            return RichTextInline.Emphasis(resolveInlines(inline.children, base));
        case "Strong":
            return RichTextInline.Strong(resolveInlines(inline.children, base));
        case "Strikethrough":
            return RichTextInline.Strikethrough(resolveInlines(inline.children, base));
        case "Link":
            return RichTextInline.Link(resolveInlines(inline.text, base), inline.url);
        default:
            return inline;
    }
}

// A scheme as RFC 3986 spells it: a letter, then letters, digits, "+", "-" or ".", then ":".
const SCHEME = /^[A-Za-z][A-Za-z0-9+.-]*:/;

/** `url` resolved against `base` (a URL) when it has no scheme; otherwise, or when it does not parse, unchanged. */
export function resolvedImageURL(url, base) {
    if (typeof url !== "string" || url.length === 0 || SCHEME.test(url)) {
        return url;
    }
    if (url.startsWith("///") && base.protocol !== "file:") {
        return url;
    }
    try {
        return new URL(encodedReference(url), base).href;
    } catch {
        return url;
    }
}

const KEPT = "-._~!$&'()*+,;=:@/?";
const HEX = "0123456789ABCDEF";

function isHexDigit(byte) {
    return (byte >= 0x30 && byte <= 0x39) || (byte >= 0x41 && byte <= 0x46) || (byte >= 0x61 && byte <= 0x66);
}

// `reference` with what a URL may not hold percent-encoded as UTF-8, as Swift URL(string:) encodes it; "?" and
// the first "#" keep their meaning. A backslash is encoded too, so the browser parser does not read it as "/".
function encodedReference(reference) {
    const bytes = new TextEncoder().encode(reference);
    let out = "";
    let seenHash = false;
    for (let i = 0; i < bytes.length; i++) {
        const b = bytes[i];
        const c = String.fromCharCode(b);
        let keep;
        if (b >= 0x80) {
            keep = false;
        } else if ((c >= "a" && c <= "z") || (c >= "A" && c <= "Z") || (c >= "0" && c <= "9") || KEPT.includes(c)) {
            keep = true;
        } else if (c === "%") {
            keep = i + 2 < bytes.length && isHexDigit(bytes[i + 1]) && isHexDigit(bytes[i + 2]);
        } else if (c === "#") {
            keep = !seenHash;
        } else {
            keep = false;
        }
        if (c === "#") {
            seenHash = true;
        }
        out += keep ? c : "%" + HEX[b >> 4] + HEX[b & 0xf];
    }
    return out;
}

export const RichTextDocumentBaseURL = Object.freeze({ resolvingImageURLs, resolvedImageURL });
