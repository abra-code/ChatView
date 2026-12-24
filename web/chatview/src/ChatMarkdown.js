// What Markdown leaves unsaid. A call that a user is asked to allow describes itself in Markdown, and Markdown does not
// draw everything: where a link leads, the title of one, the definition of a reference that nothing uses. No DOM.

import { visibleText } from "./ChatText.js";

const isTextKey = (key) => key === "value" || key === "code" || key === "alt";

/** The blocks of the RichText parser with `visibleText` for what they show: "&#x202E;" has become a character by now. */
export function visibleBlocks(node) {
    if (Array.isArray(node)) return node.map(visibleBlocks);
    if (typeof node !== "object" || node === null) return node;
    return Object.fromEntries(Object.entries(node).map(([key, value]) => (
        [key, isTextKey(key) && typeof value === "string" ? visibleText(value) : visibleBlocks(value)])));
}

/**
 * Whether `blocks`, which the parser has made of `source`, show all of its words, and the address of every link. The words
 * of both are compared, and not the rules of the parser repeated here, so that nothing it leaves out is missed. It can say
 * no to a text that is all there, such as one with an unusual entity, and never yes to one that is not.
 */
export function isAllDrawn(source, blocks) {
    // How often each address may be taken out of the source and of what is drawn: twice and once for a link that shows
    // its address, and once and not at all for the longer address that it leads to. Each time it was taken out of all of
    // a text, "[s](s)" made every "s" an address, and the definition "[x]: secret" a text that is all drawn.
    const addresses = new Map();
    const count = (address, inSource, inDrawn) => {
        const [source = 0, drawn = 0] = addresses.get(address) ?? [];
        addresses.set(address, [source + inSource, drawn + inDrawn]);
    };
    const drawn = [];
    let isAll = true;

    const inlineText = (nodes) => nodes.map((node) => {
        switch (node.kind) {
            case "Text":
            case "Code": return node.value;
            case "LineBreak": return "\n";
            case "Image": // its address is not to be seen
                isAll = false;
                return node.alt;
            case "Link": {
                const text = inlineText(node.text);
                if (isAddress(text, node.url)) {
                    count(node.url, 1, 0);
                    count(text, 1, 1);
                } else {
                    isAll = false;
                }
                return text;
            }
            default: return inlineText(node.children ?? []);
        }
    }).join("");
    const visit = (block) => {
        switch (block.kind) {
            case "Heading":
            case "Paragraph": return drawn.push(inlineText(block.inlines));
            case "CodeBlock": return drawn.push(block.code);
            case "BlockQuote": return block.blocks.forEach(visit);
            case "ListBlock": return block.items.flat().forEach(visit);
            case "Table": return [block.headers, ...block.rows].flat().forEach((cell) => drawn.push(inlineText(cell)));
            default: return undefined;
        }
    };
    blocks.forEach(visit);
    if (!isAll) return false;
    // "[https://a.example](https://a.example)" has the address twice, and it is drawn once. The longer ones first, as one
    // can be the beginning of another.
    const seen = [...addresses].filter(([address]) => address !== "").sort(([a], [b]) => b.length - a.length);
    return words(source, seen, 0) === words(drawn.join("\n"), seen, 1);
}

const isAddress = (text, url) => [text, `http://${text}`, `https://${text}`, `mailto:${text}`].includes(url);

// Without what Markdown takes for itself: the punctuation, the number of a list item, the language of a code block, and
// the entities of punctuation.
function words(text, addresses, side) {
    return addresses.reduce((rest, [address, times]) => without(rest, address, times[side]), text)
        .replace(/^[\s>]*(?:[-*+]\s+)*\d{1,9}[.)](?=\s)/gm, "")
        .replace(/^([\s>]*(?:`{3,}|~{3,}))[ \t]*[\w+#.-]+[ \t]*$/gm, "$1")
        .replace(/&(?:amp|lt|gt|quot|apos|nbsp|#39);/g, "")
        .replace(/[\s!-/:-@[-`{-~]+/g, "");
}

// `text` with the first `times` of `part` taken out.
function without(text, part, times) {
    const pieces = [];
    let from = 0;
    for (let index = text.indexOf(part); index >= 0 && pieces.length < times; index = text.indexOf(part, from)) {
        pieces.push(text.slice(from, index));
        from = index + part.length;
    }
    return pieces.length === 0 ? text : `${pieces.join(" ")} ${text.slice(from)}`;
}
