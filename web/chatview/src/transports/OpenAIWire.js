// The form of what goes to a server with the chat completions API of OpenAI, and of what comes back. A port of the parsing
// in OpenAIChatTransport.swift of the ChatView package. Servers differ in what they send, so what has another type than
// expected is taken as absent.

import { readObject, sortedJSON } from "../ChatModel.js";

/** The most characters that are shown of an error inside an answer. */
export const ERROR_LIMIT = 8192;

/** The body of a request for the next message. `params` of the host come first, so that they change none of the rest. */
export function requestBody(model, messages, params) {
    const body = { ...params, model, messages, stream: true, stream_options: { include_usage: true } };
    if (body.max_tokens === 0) delete body.max_tokens; // as much as it likes, and servers refuse a 0
    return JSON.stringify(body);
}

/** What stands after `data:` in a line of server-sent events, or null for every other line. */
export function eventData(line) {
    return line.startsWith("data:") ? line.slice(5).replace(/^[ \t]+|[ \t]+$/g, "") : null;
}

/**
 * What a piece of the answer holds: `{ content, reasoning, toolCalls: [{ index, id, name, argumentsText }], finishReason,
 * usage }`, each absent when the piece has none. The usage comes in a piece without choices.
 */
export function readChunk(chunk) {
    const choice = objectOrNull(listOf(chunk.choices)[0]);
    const delta = objectOrNull(choice?.delta);
    return {
        content: textOf(delta?.content),
        reasoning: textOf(delta?.reasoning_content) ?? textOf(delta?.reasoning),
        toolCalls: listOf(delta?.tool_calls).map(objectOrNull).filter(Boolean).map(({ index, id, function: called }) => ({
            index: countOf(index) ?? 0, id: textOf(id), name: textOf(called?.name), argumentsText: textOf(called?.arguments),
        })),
        finishReason: textOf(choice?.finish_reason),
        usage: readUsage(objectOrNull(chunk.usage)),
    };
}

// The size of the context and the cost are not in it.
function readUsage(usage) {
    const prompt = countOf(usage?.prompt_tokens);
    const used = countOf(usage?.total_tokens) ?? (prompt === undefined ? undefined : prompt + (countOf(usage.completion_tokens) ?? 0));
    return used === undefined ? undefined : { used };
}

/** The first model in the answer to a GET of /models, or undefined. */
export function firstModel(text) {
    return listOf(readObject(text)?.data).map((model) => textOf(model?.id)).find(Boolean);
}

/** The arguments of a tool call for a person to read, or undefined when there are none. */
export function readableArguments(text) {
    const trimmed = text.trim();
    if (trimmed === "") return undefined;
    // A number of so many digits would come out as another one.
    if (/\d{16}/.test(trimmed)) return trimmed;
    try {
        return JSON.stringify(JSON.parse(sortedJSON(JSON.parse(trimmed))), null, 2);
    } catch {
        return trimmed; // the answer ended inside it
    }
}

/** What the server says about a request it has refused: its message, or all of a body that has none. */
export function refusalText(status, body) {
    const message = textOf(objectOrNull(readObject(body)?.error)?.message) ?? body.trim();
    return message === "" ? `openai-sse HTTP ${status}` : `openai-sse HTTP ${status}: ${message}`;
}

/**
 * What the server says when it gives up in the middle of an answer, or null when the piece holds no error. Many servers
 * have an `error` of null in every piece. Of one without a message, all is shown.
 */
export function errorInAnswer(chunk) {
    const { error } = chunk;
    const message = textOf(error)?.trim() ?? (textOf(objectOrNull(error)?.message)?.trim() || (objectOrNull(error) && JSON.stringify(error)));
    return message || null;
}

const objectOrNull = (value) => (typeof value === "object" && value !== null && !Array.isArray(value) ? value : null);
const listOf = (value) => (Array.isArray(value) ? value : []);
const textOf = (value) => (typeof value === "string" ? value : undefined);
const countOf = (value) => (Number.isSafeInteger(value) ? value : undefined);
