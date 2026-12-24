// Model -> Markdown. The inverse of the parser, used as the plain-text form on the clipboard. A 1:1 port of
// android/richtext/.../serialization/RichTextMarkdownSerializer.kt (itself a port of
// Sources/RichText/Serialization/RichTextMarkdownSerializer.swift). Takes the block array the parser returns.

/** The blocks as Markdown. */
export function markdownString(blocks) {
    return blockList(blocks, "");
}

function blockList(blocks, indent) {
    return blocks.map((b) => block(b, indent)).join("\n\n");
}

function block(b, indent) {
    switch (b.kind) {
        case "Heading": return "#".repeat(b.level) + " " + inline(b.inlines);
        case "Paragraph": return inline(b.inlines);
        case "CodeBlock": return "```" + (b.language ?? "") + "\n" + b.code + "\n```";
        case "BlockQuote": return blockList(b.blocks, "").split("\n").map((line) => "> " + line).join("\n");
        case "ListBlock": return list(b.ordered, b.start, b.items, indent);
        case "ThematicBreak": return "---";
        case "Table": return table(b.headers, b.alignments, b.rows);
        default: return "";
    }
}

function list(ordered, start, items, indent) {
    const lines = [];
    items.forEach((itemBlocks, offset) => {
        const marker = ordered ? `${start + offset}. ` : "- ";
        const parts = blockList(itemBlocks, indent + "  ").split("\n");
        parts.forEach((part, lineIndex) => {
            lines.push(lineIndex === 0 ? indent + marker + part : indent + "  " + part);
        });
    });
    return lines.join("\n");
}

function table(headers, alignments, rows) {
    const columns = Math.max(headers.length, rows.reduce((most, row) => Math.max(most, row.length), 0));
    const cell = (cells, c) => (c < cells.length ? inline(cells[c]) : "");
    const delimiter = (c) => {
        const a = c < alignments.length ? alignments[c] : "NONE";
        if (a === "LEFT") return ":---";
        if (a === "CENTER") return ":---:";
        if (a === "RIGHT") return "---:";
        return "---";
    };
    const indices = [...Array(columns).keys()];
    const lines = [
        "| " + indices.map((c) => cell(headers, c)).join(" | ") + " |",
        "| " + indices.map(delimiter).join(" | ") + " |",
    ];
    for (const row of rows) lines.push("| " + indices.map((c) => cell(row, c)).join(" | ") + " |");
    return lines.join("\n");
}

/** Inline runs as Markdown. */
export function inline(nodes) {
    let out = "";
    for (const node of nodes) {
        switch (node.kind) {
            case "Text": out += node.value; break;
            case "Emphasis": out += "*" + inline(node.children) + "*"; break;
            case "Strong": out += "**" + inline(node.children) + "**"; break;
            case "Strikethrough": out += "~~" + inline(node.children) + "~~"; break;
            case "Code": out += "`" + node.value + "`"; break;
            case "Link": out += "[" + inline(node.text) + "](" + node.url + ")"; break;
            case "Image": out += "![" + node.alt + "](" + node.url + ")"; break;
            case "LineBreak": out += "  \n"; break;
            default: break;
        }
    }
    return out;
}

export const RichTextMarkdownSerializer = Object.freeze({ string: markdownString, inline });
