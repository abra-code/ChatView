// What an agent says in the Agent Client Protocol, as the events of a chat (ChatTransport.js). A port of ACPWireParsing.swift
// of the ChatView package. It comes from another program: a field that has another type than expected is taken as absent.

import { isObject, sortedJSON } from "../ChatModel.js";

const TOOL_KINDS = ["read", "edit", "delete", "move", "search", "execute", "think", "fetch", "other"];
const TOOL_STATUSES = ["pending", "in_progress", "completed", "failed"];
const PLAN_STATUSES = ["pending", "in_progress", "completed"];
const OPTION_KINDS = ["allow_once", "allow_always", "reject_once", "reject_always"];

const textOf = (value) => (typeof value === "string" ? value : undefined);
const oneOf = (values, value) => (values.includes(value) ? value : undefined);
const objects = (value) => (Array.isArray(value) ? value.filter(isObject) : []);
export const integerOf = (value) => (Number.isSafeInteger(value) ? value : undefined);

/** The text of a content block, or of a list of them. What is no text is named. */
export function contentText(content) {
    if (isObject(content)) return blockText(content);
    return objects(content).map(blockText).filter((text) => text !== "").join("\n\n");
}

function blockText(block) {
    switch (block.type) {
        case "text": return textOf(block.text) ?? "";
        case "resource_link": return `[${textOf(block.name) ?? textOf(block.uri) ?? "resource"}]`;
        case "resource": return `[${textOf(block.resource?.uri) ?? "resource"}]`;
        case "image": return "[image]";
        case "audio": return "[audio]";
        default: return "";
    }
}

/** A `tool_call` as a ToolCallModel. */
export function readToolCall(update) {
    const { id, title = "Tool call", kind = "other", status = "pending", contentText: text = "", ...more } = readToolCallUpdate(update);
    return { id, title, kind, status, contentText: text, ...more };
}

/** A `tool_call_update`, with the fields it changes. One that is null changes nothing. */
export function readToolCallUpdate({ toolCallId, title, kind, status, content, rawInput, rawOutput }) {
    const entries = objects(content);
    const diff = entries.find(({ type, path, newText }) => type === "diff" && textOf(path) !== undefined && textOf(newText) !== undefined);
    return withoutAbsent({
        id: textOf(toolCallId) ?? "acp-tool-unidentified",
        title: textOf(title),
        kind: oneOf(TOOL_KINDS, kind),
        status: oneOf(TOOL_STATUSES, status),
        contentText: Array.isArray(content) ? entries.map(entryText).filter((text) => text !== "").join("\n\n") : undefined,
        diff: diff && withoutAbsent({ path: diff.path, oldText: textOf(diff.oldText), newText: diff.newText }),
        rawInput: readableJSON(rawInput),
        rawOutput: readableJSON(rawOutput),
    });
}

function entryText(entry) {
    if (entry.type === "content") return contentText(entry.content);
    return entry.type === "terminal" ? "[terminal output]" : "";
}

/**
 * What a permission request says about its tool call, for the card of that call, or null when there is nothing to add. Some
 * agents say it only there. The title is that of the question.
 */
export function readToolCallOfPermission(toolCall) {
    if (textOf(toolCall?.toolCallId) === undefined) return null;
    const { id, kind, contentText: text, diff, rawInput } = readToolCallUpdate(toolCall);
    const update = withoutAbsent({ id, kind, contentText: text, diff, rawInput });
    return Object.keys(update).length > 1 ? update : null;
}

/** The options a permission request offers. */
export function readPermissionOptions(options) {
    return objects(options).filter(({ optionId }) => textOf(optionId) !== undefined)
        .map(({ optionId, name, kind }) => ({ id: optionId, name: textOf(name) ?? optionId, kind: oneOf(OPTION_KINDS, kind) ?? "allow_once" }));
}

/** The options of a session: its `configOptions`, or the older `modes` as one option. Only those with a list are shown. */
export function readConfigOptions({ configOptions, modes }) {
    if (Array.isArray(configOptions)) {
        return objects(configOptions)
            .filter(({ id, currentValue, type }) => textOf(id) !== undefined && textOf(currentValue) !== undefined
                && (textOf(type) ?? "select") === "select")
            .map(({ id, name, category, currentValue, options }) => withoutAbsent({
                id, name: textOf(name) ?? id, category: textOf(category), currentValue, options: readChoices(options, "value"),
            }));
    }
    const current = textOf(modes?.currentModeId);
    if (current === undefined) return [];
    return [{ id: "mode", name: "Mode", category: "mode", currentValue: current, options: readChoices(modes.availableModes, "id") }];
}

const readChoices = (choices, key) => objects(choices).filter((choice) => textOf(choice[key]) !== undefined)
    .map((choice) => withoutAbsent({ value: choice[key], name: textOf(choice.name) ?? choice[key], description: textOf(choice.description) }));

/** The steps of a plan. They have no ids, so each is known by its place. */
export function readPlan({ entries }) {
    return objects(entries).map(({ content, priority, status }, id) => withoutAbsent({
        id, content: textOf(content), priority: textOf(priority), status: oneOf(PLAN_STATUSES, status) ?? "pending",
    })).filter(({ content }) => content !== undefined);
}

export function readCommands({ availableCommands }) {
    return objects(availableCommands).filter(({ name }) => (textOf(name) ?? "") !== "")
        .map(({ name, description }) => ({ name, description: textOf(description) ?? "" }));
}

/** The usage, or null without a number of tokens. */
export function readUsage({ used, size, cost }) {
    if (!Number.isFinite(used)) return null;
    return withoutAbsent({
        used: Math.trunc(used),
        size: Number.isFinite(size) ? Math.trunc(size) : undefined,
        costAmount: Number.isFinite(cost?.amount) ? cost.amount : undefined,
        costCurrency: textOf(cost?.currency),
    });
}

/** What a tool was given or has returned, for people. */
function readableJSON(value) {
    if (value === undefined || value === null) return undefined;
    if (typeof value === "string") return value;
    try {
        return JSON.stringify(JSON.parse(sortedJSON(value)), null, 2);
    } catch { // nested deeper than JSON.stringify goes
        return "(too deeply nested to show)";
    }
}

const withoutAbsent = (object) => Object.fromEntries(Object.entries(object).filter(([, value]) => value !== undefined));
