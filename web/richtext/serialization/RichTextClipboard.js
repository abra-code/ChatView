// Puts a document on the clipboard in two forms, so each paste target takes the richest it reads: HTML (with real
// tables) and Markdown as the plain text. The web counterpart of RichTextPasteboard (Apple), RichTextClipboard
// (Android) and RichTextGtkClipboard (Linux): the public hook for a "Copy as rich text" command. The selection copy
// of the rendered document stays the browser's own.
//
// The browser writes the clipboard only during a user action (a click or a key press) and only on a secure page
// (https or localhost); call write() from such a handler. Where the browser has no ClipboardItem it writes the
// Markdown alone.

import { htmlDocument } from "./RichTextHTMLSerializer.js";
import { markdownString } from "./RichTextMarkdownSerializer.js";

/** The forms written, richest first: { "text/html": string, "text/plain": string }. */
export function representations(blocks, images) {
    return { "text/html": htmlDocument(blocks, images), "text/plain": markdownString(blocks) };
}

/** Replaces the clipboard contents with `blocks` as HTML and Markdown. Resolves when written; rejects if refused. */
export async function write(blocks, images, clipboard = globalThis.navigator?.clipboard) {
    if (!clipboard) throw new Error("RichTextClipboard: no clipboard in this browser or page");
    const forms = representations(blocks, images);
    if (typeof clipboard.write === "function" && typeof globalThis.ClipboardItem === "function") {
        const item = new globalThis.ClipboardItem(Object.fromEntries(Object.entries(forms).map(
            ([type, text]) => [type, new Blob([text], { type })])));
        await clipboard.write([item]);
        return;
    }
    await clipboard.writeText(forms["text/plain"]);
}

export const RichTextClipboard = Object.freeze({ representations, write });
