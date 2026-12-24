// Document model -> DOM. The web counterpart of Sources/RichText/Rendering/RichTextAttributedBuilder.swift: the same
// blocks and inline runs, drawn as semantic HTML (headings, lists, a real table, image alt text) so a screen reader
// reads the structure, with the look in richtext.css (the rt-* classes and --rt-* variables).
//
// Nodes are made with createElement and createTextNode only; the renderer never parses HTML, so nothing in the
// document can become markup. URLs pass the link and image policy (RichTextURLPolicy.js) before they reach an
// attribute, and the host decides what a link and an image become through two callbacks:
//
//   makeLink(url, source)  url is the allowed URL (a URL object), source the raw string from the document. Returns
//                          the element the link text goes into, or null to show the text plain. The default is an
//                          <a href> with rel="noopener noreferrer". An element with no class gets rt-link.
//   makeImage(image)       image is { alt, url, inTableCell, document }; url is the raw string. Returns the node to
//                          show. The default is a placeholder that shows the alt text, so no image loads unless the
//                          host makes one load.
//
// A fenced code block with a language is colored by RichTextSyntaxTokenizer.js (keywords, strings, numbers,
// comments as rt-syntax-* spans), as RichTextTheme.syntaxHighlighting does on Apple; options.syntaxHighlighting
// false draws every code block plain.
//
// A link whose target is refused (javascript:, a relative path, ...) keeps its text, plain, as on Apple.

import { allowedLink } from "../RichTextURLPolicy.js";
import { syntaxProfile, tokenize } from "./RichTextSyntaxTokenizer.js";

/** The placeholder text of an image that is not shown: its alt text, or "Image" when it has none. */
export function imagePlaceholderText(alt) {
    return typeof alt === "string" && alt.length > 0 ? alt : "Image";
}

function defaultMakeLink(url, _source, doc) {
    const anchor = doc.createElement("a");
    anchor.setAttribute("href", url.href);
    anchor.setAttribute("rel", "noopener noreferrer");
    return anchor;
}

function defaultMakeImage(image) {
    const span = image.document.createElement("span");
    span.className = "rt-image-placeholder";
    span.setAttribute("role", "img");
    span.setAttribute("aria-label", imagePlaceholderText(image.alt));
    span.appendChild(image.document.createTextNode(imagePlaceholderText(image.alt)));
    return span;
}

// A fenced code info string becomes a class token: only the characters the Swift serializer keeps, so a crafted
// string cannot make a class list that means something else.
function sanitizeLanguage(language) {
    return typeof language === "string" ? language.replace(/[^A-Za-z0-9._+-]/g, "") : "";
}

const ALIGNMENT_CLASS = Object.freeze({ LEFT: "rt-align-left", CENTER: "rt-align-center", RIGHT: "rt-align-right" });

class Renderer {
    constructor(options) {
        this.doc = options.document ?? globalThis.document;
        if (!this.doc || typeof this.doc.createElement !== "function") {
            throw new TypeError("renderDocument needs a document (options.document or a global one)");
        }
        const makeLink = options.makeLink;
        this.makeLink = typeof makeLink === "function" ? (url, source) => makeLink(url, source) : (url, source) => defaultMakeLink(url, source, this.doc);
        this.makeImage = typeof options.makeImage === "function" ? options.makeImage : defaultMakeImage;
        this.inTableCell = false;
        this.syntaxHighlighting = options.syntaxHighlighting !== false;
    }

    // The code as text nodes, with each token of its language in an rt-syntax-<type> span.
    codeText(text, language, parent) {
        const tokens = this.syntaxHighlighting ? tokenize(text, syntaxProfile(language)) : [];
        let at = 0;
        for (const token of tokens) {
            if (token.start < at || token.length <= 0) continue;
            if (token.start > at) parent.appendChild(this.doc.createTextNode(text.slice(at, token.start)));
            const span = this.element("span", "rt-syntax-" + token.type);
            span.appendChild(this.doc.createTextNode(text.slice(token.start, token.start + token.length)));
            parent.appendChild(span);
            at = token.start + token.length;
        }
        if (at < text.length || tokens.length === 0) parent.appendChild(this.doc.createTextNode(text.slice(at)));
    }

    element(tag, className) {
        const node = this.doc.createElement(tag);
        if (className) {
            node.className = className;
        }
        return node;
    }

    // MARK: blocks

    blocks(blocks, parent) {
        for (const block of blocks ?? []) {
            const node = this.block(block);
            if (node) {
                parent.appendChild(node);
            }
        }
    }

    block(block) {
        switch (block?.kind) {
        case "Heading": {
            const level = Math.min(6, Math.max(1, Math.trunc(Number(block.level)) || 1));
            const node = this.element("h" + level, "rt-heading rt-h" + level);
            this.inlines(block.inlines, node, false);
            return node;
        }
        case "Paragraph": {
            const node = this.element("p", "rt-paragraph");
            this.inlines(block.inlines, node, false);
            return node;
        }
        case "CodeBlock": {
            const pre = this.element("pre", "rt-code-block");
            const code = this.element("code");
            const language = sanitizeLanguage(block.language);
            if (language) {
                code.className = "language-" + language;
            }
            this.codeText(String(block.code ?? ""), block.language, code);
            pre.appendChild(code);
            return pre;
        }
        case "BlockQuote": {
            const node = this.element("blockquote", "rt-quote");
            this.blocks(block.blocks, node);
            return node;
        }
        case "ListBlock": {
            const node = this.element(block.ordered ? "ol" : "ul", "rt-list");
            const start = Number.isInteger(block.start) ? block.start : 1;
            if (block.ordered && start !== 1) {
                node.setAttribute("start", String(start));
            }
            // The markers are drawn from data-rt-marker (richtext.css), as Apple draws them: text, left-aligned at the
            // start of the line. A list without its list style is no list to WebKit and VoiceOver unless it says so.
            node.setAttribute("role", "list");
            for (const [index, item] of (block.items ?? []).entries()) {
                const li = this.element("li", "rt-list-item");
                li.setAttribute("data-rt-marker", block.ordered ? `${start + index}.` : "\u2022");
                this.blocks(item, li);
                node.appendChild(li);
            }
            return node;
        }
        case "ThematicBreak":
            return this.element("hr", "rt-rule");
        case "Table":
            return this.table(block);
        default:
            return null;
        }
    }

    table(block) {
        const headers = block.headers ?? [];
        const rows = block.rows ?? [];
        // A loop, not Math.max(...rows): spreading a table of 100k+ rows overflows the stack.
        const columns = rows.reduce((widest, row) => Math.max(widest, row.length), headers.length);
        if (columns === 0) {
            return null;
        }
        const alignments = block.alignments ?? [];
        const table = this.element("table", "rt-table");
        const head = this.element("thead");
        head.appendChild(this.row(headers, columns, alignments, "th"));
        table.appendChild(head);
        const body = this.element("tbody");
        for (const row of rows) {
            body.appendChild(this.row(row, columns, alignments, "td"));
        }
        table.appendChild(body);
        return table;
    }

    // A short row is padded with empty cells, so the grid stays whole, as Apple draws it.
    row(cells, columns, alignments, tag) {
        const tr = this.element("tr");
        for (let column = 0; column < columns; column++) {
            const cell = this.element(tag, ALIGNMENT_CLASS[alignments[column]] ?? "");
            if (column < cells.length) {
                this.inTableCell = true;
                try {
                    this.inlines(cells[column], cell, false);
                } finally {
                    this.inTableCell = false;
                }
            } else {
                cell.className = (cell.className ? cell.className + " " : "") + "rt-cell-empty";
            }
            tr.appendChild(cell);
        }
        return tr;
    }

    // MARK: inlines

    // inLink: inside a link already, where a nested link keeps its text plain (an anchor inside an anchor is not
    // valid HTML, and the outer link still covers the text).
    inlines(nodes, parent, inLink) {
        for (const node of nodes ?? []) {
            switch (node?.kind) {
            case "Text":
                parent.appendChild(this.doc.createTextNode(String(node.value ?? "")));
                break;
            case "LineBreak":
                parent.appendChild(this.element("br"));
                break;
            case "Code": {
                const code = this.element("code", "rt-code");
                code.appendChild(this.doc.createTextNode(String(node.value ?? "")));
                parent.appendChild(code);
                break;
            }
            case "Emphasis":
                parent.appendChild(this.wrap("em", node.children, inLink));
                break;
            case "Strong":
                parent.appendChild(this.wrap("strong", node.children, inLink));
                break;
            case "Strikethrough":
                parent.appendChild(this.wrap("del", node.children, inLink));
                break;
            case "Link": {
                const url = inLink ? null : allowedLink(node.url);
                const anchor = url ? this.makeLink(url, node.url) : null;
                if (anchor) {
                    if (!anchor.className) {
                        anchor.className = "rt-link";
                    }
                    this.inlines(node.text, anchor, true);
                    parent.appendChild(anchor);
                } else {
                    this.inlines(node.text, parent, inLink);
                }
                break;
            }
            case "Image": {
                const shown = this.makeImage({ alt: String(node.alt ?? ""), url: String(node.url ?? ""), inTableCell: this.inTableCell, document: this.doc });
                if (shown) {
                    parent.appendChild(shown);
                }
                break;
            }
            default:
                break;
            }
        }
    }

    wrap(tag, children, inLink) {
        const node = this.element(tag);
        this.inlines(children, node, inLink);
        return node;
    }
}

/**
 * Renders a parsed document (the blocks from parseMarkdown) into a new <div class="rt-document">.
 * Options: document, makeLink, makeImage (see the top of this file).
 */
export function renderDocument(blocks, options = {}) {
    const renderer = new Renderer(options);
    const root = renderer.element("div", "rt-document");
    renderer.blocks(blocks, root);
    return root;
}

export const RichTextDOMRenderer = Object.freeze({ renderDocument, imagePlaceholderText });
