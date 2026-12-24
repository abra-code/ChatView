// The document as the plain text a reader sees, for indexing and for searching many documents without rendering any:
// blocks one per line, images as their alt text, table rows as comma-separated cells, code verbatim, no Markdown
// syntax. Port of RichTextPlainText in android/richtext/.../search/RichTextSearch.kt (and of
// RichTextAccessibility.label(for:) on Apple): what a screen reader speaks, what an index stores and what a find bar
// matches are one linearization.
//
// Ranges found in this text are not ranges in a rendered document; the find controller searches the text of the
// rendered DOM when a range must be painted.

/** The inline runs flattened to plain text, formatting dropped; a line break reads as a space. */
export function inlinePlainText(inlines) {
    let out = "";
    for (const node of inlines ?? []) {
        switch (node?.kind) {
        case "Text":
        case "Code":
            out += String(node.value ?? "");
            break;
        case "LineBreak":
            out += " ";
            break;
        case "Emphasis":
        case "Strong":
        case "Strikethrough":
            out += inlinePlainText(node.children);
            break;
        case "Link":
            out += inlinePlainText(node.text);
            break;
        case "Image":
            out += String(node.alt ?? "");
            break;
        default:
            break;
        }
    }
    return out;
}

function rowText(cells) {
    return (cells ?? []).map((cell) => inlinePlainText(cell)).join(", ");
}

function append(blocks, lines) {
    for (const block of blocks ?? []) {
        switch (block?.kind) {
        case "Heading":
        case "Paragraph":
            lines.push(inlinePlainText(block.inlines));
            break;
        case "CodeBlock":
            lines.push(String(block.code ?? "").replace(/^[\n\r]+|[\n\r]+$/g, ""));
            break;
        case "BlockQuote":
            append(block.blocks, lines);
            break;
        case "ListBlock":
            for (const item of block.items ?? []) append(item, lines);
            break;
        case "Table":
            lines.push(rowText(block.headers));
            for (const row of block.rows ?? []) lines.push(rowText(row));
            break;
        default:
            break;
        }
    }
}

/** The plain text of a parsed document (the blocks from parseMarkdown): one line per block, empty lines dropped. */
export function plainText(blocks) {
    const lines = [];
    append(blocks, lines);
    return lines.filter((line) => line.length > 0).join("\n");
}

export const RichTextPlainText = Object.freeze({ text: plainText, inlinePlainText });
