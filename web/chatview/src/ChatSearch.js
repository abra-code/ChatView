// Search in the items of a transcript: a port of ChatSearch.swift of the ChatView package. No view and no store, so a host
// can look through conversations it has saved, with the rules of the find of the chat. No DOM.
//
// A HIT IS A PLACE IN WHAT THE READER SEES, not in the source: "un**believ**able" has "unbelievable" in it. For Markdown that
// is the text of its drawing as RichText's own find reads it (documentText). The same two functions make it here, on a
// document that keeps nothing but text, so that the ranges fit what is on screen.

import { documentText, matches, parseMarkdown, plainText, ranges, renderDocument } from "./ChatRichText.js";
import { visibleBlocks } from "./ChatMarkdown.js";
import { itemID } from "./ChatModel.js";
import { callEventCaption, cappedToolDetail, memberEventCaption, sessionEventLines, toolDetail, visibleText } from "./ChatText.js";

/**
 * What is looked through: the messages with all captions and file names, and, when asked for, the thoughts and the tool
 * calls, which are long and mostly folded.
 */
export const defaultSearchScope = Object.freeze({ messages: true, thoughts: false, toolCalls: false });

/**
 * Every hit in the items of a decoded transcript, in their order: `{ itemID, field, range: { start, end }, snippet }`. `field`
 * is "body" (Markdown), "title", "input" or "output" (of a tool call), "caption" or "fileName". `options` are those of
 * RichTextSearch.js; a `limit` is for each field. A deleted message is passed over, and so is what is still arriving.
 */
export function searchItems(items, query, { options, scope } = {}) {
    return items.flatMap((item) => searchableFields(item, scope).flatMap(({ field, text, isToolCall }) => (
        matches(field === "body" ? renderedText(text, isToolCall) : text, query, options)
            .map(({ range, snippet }) => ({ itemID: itemID(item), field, range, snippet })))));
}

/**
 * The hits in the fields of one item, without a snippet, which takes long for a text with very long lines.
 * `render(markdown, isToolCall)` can remember the texts it has made.
 */
export function rangesInFields(id, fields, query, options, render) {
    return fields.flatMap(({ field, text, isToolCall }) => ranges(field === "body" ? render(text, isToolCall) : text, query, options)
        .map((range) => ({ itemID: id, field, range })));
}

/**
 * All that an item shows, as plain text for an index of the host's own, or "" when nothing of it is in the scope. The name of
 * a file is the one it has, and not the one with "<U+202E>" for a character that cannot be seen.
 */
export const searchableText = (item, scope) => searchableFields(item, scope).map(({ field, text }) => {
    if (field === "fileName") return item.file.name;
    return field === "body" ? plainText(parseMarkdown(text)) : text;
}).join("\n");

/**
 * The texts an item shows, in the order of its row: `[{ field, text, isToolCall? }]`. The rows draw the same ones. `limit` is
 * how much the card of a tool call shows of each.
 */
export function searchableFields(item, scope = defaultSearchScope, limit) {
    return fieldsOf(item, scope, limit).filter(({ text }) => text !== undefined && text !== "");
}

function fieldsOf(item, scope, limit) {
    if (item.type === "thought") return scope.thoughts && !item.message.isStreaming ? [{ field: "body", text: item.message.text }] : [];
    if (item.type === "toolCall") return scope.toolCalls ? toolCallFields(item.toolCall, limit) : [];
    if (!scope.messages) return [];
    switch (item.type) {
        case "message": {
            const { deleted, isStreaming, text } = item.message;
            return deleted || isStreaming ? [] : [{ field: "body", text }];
        }
        case "image": return [{ field: "body", text: item.caption }];
        case "file": return [{ field: "fileName", text: visibleText(item.file.name) }, { field: "body", text: item.file.caption }];
        case "system":
        case "error": return [{ field: "caption", text: item.text }];
        case "sessionEvent": return [{ field: "caption", text: sessionEventLines(item.sessionEvent).headline }];
        case "memberEvent": return [{ field: "caption", text: memberEventCaption(item.memberEvent) }];
        case "callEvent": return [{ field: "caption", text: callEventCaption(item.callEvent) }];
        default: return [];
    }
}

// Its text comes in pieces until it is over, as that of a message does. What the card cuts off is not on screen.
function toolCallFields(call, limit) {
    if (call.status === "pending" || call.status === "in_progress") return [];
    const shown = (text) => (text === undefined ? undefined : visibleText(cappedToolDetail(text, limit)));
    return [
        { field: "title", text: visibleText(call.title) },
        { field: "body", text: shown(toolDetail(call)), isToolCall: true },
        { field: "input", text: shown(call.rawInput) },
        { field: "output", text: shown(call.rawOutput) },
    ];
}

/** The text of a Markdown body as its row shows it. */
export function renderedText(markdown, isToolCall = false) {
    const blocks = parseMarkdown(markdown);
    // An image shows a picture, or a box that is no part of the text.
    const root = renderDocument(isToolCall ? visibleBlocks(blocks) : blocks, { document: TEXT_DOCUMENT, makeImage: () => null });
    return documentText(root).text;
}

// What the renderer needs of a document, and documentText of its nodes.
class TextElement {
    nodeType = 1;
    childNodes = [];
    className = "";
    constructor(tagName) {
        this.tagName = tagName;
    }
    appendChild(node) {
        this.childNodes.push(node);
    }
    setAttribute() {}
    getAttribute() {
        return null;
    }
}
const TEXT_DOCUMENT = { createElement: (tagName) => new TextElement(tagName), createTextNode: (data) => ({ nodeType: 3, data }) };
