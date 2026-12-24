// A copy of the whole rendered document (after Command-A, say) puts the serializer HTML on the clipboard: inline
// styles, so a table keeps its borders and code its background in Notes, Mail, Pages or Word, where the browser's
// own copy carries the page classes that a paste target drops. The plain text stays what the browser gives, the text
// the reader sees. A copy of part of the document is the browser's own, as on Apple, where only a whole document maps
// back to the model.
//
// The copy event writes the clipboard synchronously, so this needs no clipboard permission and works in every
// browser.

import { htmlDocument } from "./serialization/RichTextHTMLSerializer.js";

// The text of a range with every white space removed: a range holds the DOM text, whatever the CSS shows, so the two
// sides compare alike however the blocks break.
function compactText(text) {
    return String(text ?? "").replace(/\s+/g, "");
}

/** True when `range` holds all the text of `node` (by text alone: the copy handler checks that it stays in the container). */
export function rangeSelectsWholeNode(range, node) {
    if (!range || !node) return false;
    const whole = node.ownerDocument?.createRange?.();
    if (!whole) return false;
    whole.selectNodeContents(node);
    const nodeText = compactText(whole.toString());
    return nodeText.length > 0 && compactText(range.toString()) === nodeText;
}

// True for a field, whose copy is its own text.
function isEditable(node) {
    if (!node || node.nodeType !== 1) return false;
    if (node.isContentEditable) return true;
    const tag = String(node.tagName ?? "").toUpperCase();
    return tag === "INPUT" || tag === "TEXTAREA" || tag === "SELECT";
}

/**
 * Gives `container` the whole-document copy. `options.blocks()` returns the blocks drawn now (image URLs as drawn,
 * resolved against the base). `options.target()` names the drawn document node (default: the `.rt-document` in the
 * container). Every image keeps its URL, also one the view holds back: holding is for the reader here, and the copy
 * stays whole for whoever pastes it. `options.images` resolves loaded image bytes, as for the serializer. Returns a
 * function that removes it.
 */
export function attachDocumentCopy(container, options = {}) {
    const target = () => {
        const given = typeof options.target === "function" ? options.target() : null;
        if (given && given.isConnected !== false) return given;
        return container.querySelector?.(".rt-document") ?? null;
    };
    const onCopy = (event) => {
        if (event.defaultPrevented || !event.clipboardData) return;
        // A copy in a field (the find bar's) is the field's text: Firefox keeps the page selection while a field has
        // the focus, so the document selected before would stand in for it.
        if (isEditable(event.target)) return;
        const selection = globalThis.getSelection?.();
        if (!selection || selection.rangeCount !== 1) return;
        const range = selection.getRangeAt(0);
        // A selection that runs on past the container holds more than the document, though not more text when what
        // follows is an image or an empty view.
        const common = range?.commonAncestorContainer;
        if (common && typeof container.contains === "function" && !container.contains(common)) return;
        const node = target();
        if (!rangeSelectsWholeNode(range, node)) return;
        const blocks = typeof options.blocks === "function" ? options.blocks() : null;
        if (!Array.isArray(blocks)) return;
        event.clipboardData.setData("text/html", htmlDocument(blocks, options.images));
        event.clipboardData.setData("text/plain", selection.toString());
        event.preventDefault();
    };
    container.addEventListener("copy", onCopy);
    return () => container.removeEventListener("copy", onCopy);
}
