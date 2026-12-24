// Model -> HTML. A real <table> (and the other blocks), for web and rich paste targets. Blocks carry INLINE styles
// (style="...", not a <style> block or CSS classes) so the look survives paste into targets that strip stylesheets
// and classes (Notes, Word, Pages): table borders and header shade, the code-block and inline-code background, the
// block-quote bar, heading sizes, and the rule. Colors are fixed light-mode hexes: a pasted document is static, so it
// cannot track the system appearance. A 1:1 port of android/richtext/.../serialization/RichTextHTMLSerializer.kt
// (itself a port of Sources/RichText/Serialization/RichTextHTMLSerializer.swift); the output must match
// byte-for-byte (Fixtures/expected/<name>.html, test/serializers.test.mjs).
//
// Takes the block array the parser returns (the web port has no document type). `images` resolves an image URL to
// its loaded bytes, `{ mimeType, bytes }` with bytes a Uint8Array, so they can be embedded as a data: URI; an
// unresolved image keeps its URL.

import { allowedLink, allowsImage } from "../RichTextURLPolicy.js";

const noImages = () => null;

// Style palette (fixed light-mode values; inline so they survive paste).
const BORDER = "#c8c8c8";
const FILL = "#f0f0f0";
const SECONDARY = "#6b6b6b";
const LINK = "#0066cc";
const MONO = "ui-monospace, SFMono-Regular, Menlo, Consolas, monospace";
const Css = Object.freeze({
    TABLE: "border-collapse:collapse;margin:0.5em 0",
    CELL: `border:1px solid ${BORDER};padding:5px 7px`,
    HEADER_CELL: `border:1px solid ${BORDER};padding:5px 7px;background:${FILL}`,
    CODE_BLOCK: `background:${FILL};border-radius:6px;padding:8px 10px;overflow:auto;font-family:${MONO};font-size:0.94em;white-space:pre`,
    INLINE_CODE: `background:${FILL};border-radius:4px;padding:0.1em 0.3em;font-family:${MONO};font-size:0.94em`,
    QUOTE: `border-left:3px solid ${BORDER};margin:0.5em 0;padding:0 0 0 10px;color:${SECONDARY}`,
    RULE: `border:none;border-top:1px solid ${BORDER};margin:0.6em 0`,
    ANCHOR: `color:${LINK}`,
});

function headingCss(level) {
    const size = level === 1 ? "1.6em" : level === 2 ? "1.4em" : level === 3 ? "1.2em" : level === 4 ? "1.05em" : "1em";
    return `font-weight:600;margin:0.5em 0 0.2em;font-size:${size}`;
}

/** An HTML fragment (no <html> or <body> wrapper). */
export function fragment(blocks, images = noImages) {
    return blocks.map((b) => block(b, images)).join("\n");
}

/** A full HTML document. */
export function htmlDocument(blocks, images = noImages) {
    return "<!DOCTYPE html>\n<html><head><meta charset=\"utf-8\"></head><body>\n" + fragment(blocks, images) + "\n</body></html>";
}

function block(b, images) {
    switch (b.kind) {
        case "Heading":
            return `<h${b.level} style="${headingCss(b.level)}">` + inline(b.inlines, images) + `</h${b.level}>`;
        case "Paragraph":
            return "<p>" + inline(b.inlines, images) + "</p>";
        case "CodeBlock": {
            // The language comes from an untrusted fenced-code info string; it is restricted to a safe class token so
            // it cannot break out of the attribute or the <code> tag (an HTML-injection vector into clipboard HTML).
            const language = b.language == null ? "" : sanitizeLanguage(b.language);
            const cls = language === "" ? "" : ` class="language-${language}"`;
            return `<pre style="${Css.CODE_BLOCK}"><code${cls}>` + escape(b.code) + "</code></pre>";
        }
        case "BlockQuote":
            return `<blockquote style="${Css.QUOTE}">\n` + b.blocks.map((child) => block(child, images)).join("\n") + "\n</blockquote>";
        case "ListBlock": {
            const tag = b.ordered ? "ol" : "ul";
            const startAttr = b.ordered && b.start !== 1 ? ` start="${b.start}"` : "";
            const body = b.items.map((item) => "<li>" + item.map((child) => block(child, images)).join("\n") + "</li>").join("\n");
            return `<${tag}${startAttr}>\n` + body + `\n</${tag}>`;
        }
        case "ThematicBreak":
            return `<hr style="${Css.RULE}">`;
        case "Table":
            return table(b.headers, b.alignments, b.rows, images);
        default:
            return "";
    }
}

function table(headers, alignments, rows, images) {
    const alignmentCss = (c) => {
        const a = c < alignments.length ? alignments[c] : "NONE";
        if (a === "LEFT") return ";text-align:left";
        if (a === "CENTER") return ";text-align:center";
        if (a === "RIGHT") return ";text-align:right";
        return "";
    };
    let out = `<table style="${Css.TABLE}">\n<thead>\n<tr>`;
    headers.forEach((cell, c) => {
        out += `<th style="${Css.HEADER_CELL}${alignmentCss(c)}">` + inline(cell, images) + "</th>";
    });
    out += "</tr>\n</thead>\n<tbody>\n";
    for (const row of rows) {
        out += "<tr>";
        row.forEach((cell, c) => {
            out += `<td style="${Css.CELL}${alignmentCss(c)}">` + inline(cell, images) + "</td>";
        });
        out += "</tr>\n";
    }
    return out + "</tbody>\n</table>";
}

function inline(nodes, images) {
    let out = "";
    for (const node of nodes) {
        switch (node.kind) {
            case "Text": out += escape(node.value); break;
            case "Emphasis": out += "<em>" + inline(node.children, images) + "</em>"; break;
            case "Strong": out += "<strong>" + inline(node.children, images) + "</strong>"; break;
            case "Strikethrough": out += "<del>" + inline(node.children, images) + "</del>"; break;
            case "Code": out += `<code style="${Css.INLINE_CODE}">` + escape(node.value) + "</code>"; break;
            case "Link":
                // Only an allow-listed scheme becomes an <a href>; otherwise just the text, so a javascript: target
                // cannot survive into clipboard HTML.
                if (allowedLink(node.url) != null) {
                    out += `<a href="${escapeAttribute(node.url)}" style="${Css.ANCHOR}">` + inline(node.text, images) + "</a>";
                } else {
                    out += inline(node.text, images);
                }
                break;
            case "Image": {
                const loaded = images(node.url);
                if (loaded) {
                    // Resolved: the bytes embedded as a data: URI (survives paste). Only images that passed the
                    // load-time scheme gate are ever resolved, so an embedded data: URI here is safe. The type is a
                    // string from the caller here (an enum in Kotlin), so it is escaped as well.
                    const src = "data:" + loaded.mimeType + ";base64," + base64(loaded.bytes);
                    out += `<img src="${escapeAttribute(src)}" alt="${escapeAttribute(node.alt)}" style="max-width:100%">`;
                } else if (allowsImage(node.url) && new URL(node.url).protocol !== "file:") {
                    // The scheme is read from the parsed URL, as allowsImage reads it: the URL parser drops tabs and
                    // leading control characters, so "fi\tle:" is a file: URL that a test of the raw string misses.
                    // Unresolved but an allow-listed scheme (http, https, data): the URL stays the src.
                    out += `<img src="${escapeAttribute(node.url)}" alt="${escapeAttribute(node.alt)}" style="max-width:100%">`;
                } else {
                    // A disallowed scheme, or a local file: image not loaded: the alt text. A file: src means nothing
                    // once the HTML is pasted elsewhere.
                    out += escape(node.alt);
                }
                break;
            }
            case "LineBreak": out += "<br>"; break;
            default: break;
        }
    }
    return out;
}

function escape(s) {
    return s.replaceAll("&", "&amp;").replaceAll("<", "&lt;").replaceAll(">", "&gt;");
}

function escapeAttribute(s) {
    return escape(s).replaceAll("\"", "&quot;");
}

// A code-fence language goes into a `language-...` CSS class. Only characters valid in a restricted identifier are
// kept, so a crafted info string cannot close the attribute or the <code> tag.
function sanitizeLanguage(s) {
    return s.replace(/[^A-Za-z0-9._+-]/g, "");
}

function base64(bytes) {
    let binary = "";
    for (let i = 0; i < bytes.length; i += 0x8000) binary += String.fromCharCode(...bytes.subarray(i, i + 0x8000));
    return btoa(binary);
}

export const RichTextHTMLSerializer = Object.freeze({ fragment, document: htmlDocument });
