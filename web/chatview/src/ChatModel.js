// The transcript of a chat, the events a transport sends, and their JSON: a port of ChatModel.swift of the ChatView
// package, whose Fixtures folder is the contract between the platforms.
//
// A value here is a plain object with the names and shape of its JSON: an item is `{ type: "message", message: { id,
// role, text } }`, or for the flat ones `{ type: "system", id, text }`. A field without a value is absent, never null. A
// message may also carry `isStreaming`, which is not written.
//
// Reading follows Swift's JSONDecoder: a missing or null optional field is left out, unknown fields are ignored, and
// a value of the wrong type, an unknown enum value or a missing required field refuses the value it is in.

class Unreadable extends Error {}

// MARK: - Field types: each reads a value or throws Unreadable, and may have its own `encode`

const type = (accepts) => ({
    decode(value) {
        if (!accepts(value)) throw new Unreadable();
        return value;
    },
});

// A half of a surrogate pair on its own is no text, and cannot be written as UTF-8.
const isText = (value) => typeof value === "string" && !/\p{Surrogate}/u.test(value);

/** The text with "\uFFFD" for each such half. */
export const wellFormed = (text) => text.replace(/\p{Surrogate}/gu, "\uFFFD");

const string = type(isText);
const boolean = type((value) => typeof value === "boolean");
const double = type((value) => Number.isFinite(value));
// Swift's Int: 1.0 is one too. Above 2^53 a number keeps only the digits a double has.
const integer = type((value) => Number.isInteger(value) && value >= -(2 ** 63) && value < 2 ** 63);
const oneOf = (...values) => type((value) => values.includes(value));
// An address, kept as it is written. It may be relative; an absolute one has to be well formed. As in Swift, a colon
// after the first character and before the first "/", "?" or "#" asks for a scheme, so " javascript:x" and
// "java\tscript:x", which a browser reads as absolute once it drops the blanks, are refused and not taken as relative.
// Nothing here says that an address is safe to load or open: that is for the view's trust policy.
const address = type((value) => isText(value) && value !== ""
    && (!/^[^/?#:][^/?#]*:/.test(value) || (/^[a-z][a-z\d+.-]*:/i.test(value) && isAbsoluteURL(value))));

function isAbsoluteURL(value) {
    try {
        new URL(value);
        return true;
    } catch {
        return false;
    }
}

const listOf = (element) => ({
    decode(value) {
        if (!Array.isArray(value)) throw new Unreadable();
        // Array.from, as map would skip the holes of a sparse array.
        return Array.from(value, (entry) => element.decode(entry));
    },
    encode: (value) => value.map((entry) => encodeValue(element, entry)),
});

const optional = (fieldType) => ({ ...fieldType, isOptional: true });
const withDefault = (fieldType, value) => ({ ...fieldType, isOptional: true, defaultValue: value });

const encodeValue = (fieldType, value) => (fieldType.encode ? fieldType.encode(value) : value);

/** An object with these fields; `finish` corrects the object read or written. */
const record = (fields, finish = (value) => value) => ({
    decode(value) {
        if (!isObject(value)) throw new Unreadable();
        const result = {};
        for (const [name, field] of Object.entries(fields)) {
            const decoded = decodeField(value, name, field);
            if (decoded !== undefined) result[name] = decoded;
        }
        return finish(result);
    },
    encode(value) {
        const result = {};
        for (const [name, field] of Object.entries(fields)) {
            // A field with a default is always written, as Swift does.
            const given = value[name] ?? field.defaultValue;
            if (given !== undefined) result[name] = encodeValue(field, given);
        }
        return finish(result);
    },
});

export const isObject = (value) => typeof value === "object" && value !== null && !Array.isArray(value);

/** The object's own value for `name`, undefined for none: a name the object inherits, such as "constructor", is none. */
export const ownValue = (object, name) => (Object.hasOwn(object, name) ? object[name] ?? undefined : undefined);

function decodeField(object, name, field) {
    const value = ownValue(object, name);
    if (value !== undefined) return field.decode(value);
    if (!field.isOptional) throw new Unreadable();
    return field.defaultValue;
}

// MARK: - The model

const role = oneOf("local", "agent", "remote", "system");
const messageStatus = oneOf("sending", "sent", "delivered", "read", "failed");
const reactions = listOf(record({ emoji: string, count: integer, mine: boolean }));

const message = record({
    id: string,
    role,
    text: string,
    senderID: optional(string),
    senderName: optional(string),
    avatarURL: optional(string),
    timestamp: optional(string),      // RFC 3339
    status: optional(messageStatus),
    reactions: optional(reactions),
    editedAt: optional(string),       // RFC 3339
    replyTo: optional(record({ itemID: string, excerpt: string, senderName: optional(string) })),
    deleted: optional(boolean),
});

// The size is both numbers or neither. As in Swift, the height is read only after a width, so without a width a height
// of the wrong type costs nothing.
const imageFields = record({
    url: address,
    alt: withDefault(string, ""),
    pixelWidth: optional(double),
    pixelHeight: optional(double),
}, (value) => {
    if (value.pixelWidth === undefined || value.pixelHeight === undefined) {
        delete value.pixelWidth;
        delete value.pixelHeight;
    }
    return value;
});
const image = {
    ...imageFields,
    decode: (value) => imageFields.decode(isObject(value) && ownValue(value, "pixelWidth") === undefined
        ? { url: ownValue(value, "url"), alt: ownValue(value, "alt") } : value),
};

const imageItem = record({
    id: string,
    role,
    senderID: optional(string),
    senderName: optional(string),
    timestamp: optional(string),
    status: optional(messageStatus),
    image,
    caption: optional(string),
    reactions: optional(reactions),
});

const toolCallKind = oneOf("read", "edit", "delete", "move", "search", "execute", "think", "fetch", "other");
const toolCallStatus = oneOf("pending", "in_progress", "completed", "failed");
const toolCallDiff = record({ path: string, oldText: optional(string), newText: string });

const toolCall = record({
    id: string,
    title: string,
    kind: toolCallKind,
    status: toolCallStatus,
    contentText: string,
    diff: optional(toolCallDiff),
    rawInput: optional(string),
    rawOutput: optional(string),
});

const transferStatus = oneOf("pending", "transferring", "completed", "failed", "cancelled");

const file = record({
    id: string,
    role,
    senderID: optional(string),
    senderName: optional(string),
    timestamp: optional(string),
    status: optional(messageStatus),
    name: string,
    sizeBytes: optional(integer),
    url: optional(address),
    kind: withDefault(oneOf("file", "voice"), "file"),
    durationSeconds: optional(integer),
    transferStatus: withDefault(transferStatus, "completed"),
    progress: optional(double),       // 0 to 1
    caption: optional(string),
    reactions: optional(reactions),
});

const memberEvent = record({
    id: string,
    timestamp: optional(string),
    kind: oneOf("joined", "left", "invited", "removed", "roleChanged", "renamed"),
    actorName: optional(string),
    subjectName: optional(string),
    detail: optional(string),
});

const callEvent = record({
    id: string,
    timestamp: optional(string),
    kind: oneOf("missedIncoming", "missedOutgoing", "completed", "declined"),
    durationSeconds: optional(integer),
    isVideo: optional(boolean),
});

// The four lists of a digest are required, empty or not.
const sessionEvent = record({
    id: string,
    kind: oneOf("started", "resumed", "modelChanged"),
    timestamp: optional(string),
    model: optional(string),
    digest: optional(record({
        summarizer: optional(string),
        droppedTurns: optional(integer),
        verbatimTurns: optional(integer),
        unresolvedIntent: optional(string),
        establishedFacts: listOf(string),
        decisions: listOf(string),
        openThreads: listOf(string),
        userPreferences: listOf(string),
    })),
});

const usage = record({ used: integer, size: optional(integer), costAmount: optional(double), costCurrency: optional(string) });
const plan = listOf(record({
    id: integer,
    content: string,
    priority: optional(string),
    status: oneOf("pending", "in_progress", "completed"),
}));
const participants = listOf(record({ id: string, name: string, avatarURL: optional(string), isSelf: optional(boolean) }));

// MARK: - Items

// The fields of an item beside its `type`: one named object for most, the item's own fields for the flat ones.
const ITEMS = new Map([
    ["message", record({ message })],
    ["thought", record({ message })],
    ["toolCall", record({ toolCall })],
    ["image", imageItem],
    ["system", record({ id: string, text: string })],
    ["error", record({ id: string, text: string })],
    ["memberEvent", record({ memberEvent })],
    ["callEvent", record({ callEvent })],
    ["file", record({ file })],
    ["sessionEvent", record({ sessionEvent })],
]);

const item = {
    decode(value) {
        const itemType = isObject(value) ? ownValue(value, "type") : undefined;
        const fields = ITEMS.get(itemType);
        if (!fields) throw new Unreadable();
        return { type: itemType, ...fields.decode(value) };
    },
    encode(value) {
        const fields = ITEMS.get(value.type);
        if (!fields) throw new TypeError(`no chat item type "${value.type}"`);
        return { type: value.type, ...fields.encode(value) };
    },
};

// The items whose fields sit beside their `type`.
const FLAT_ITEMS = new Set(["image", "system", "error"]);

/** The part of an item that holds its fields: its message, tool call, file and so on, or the item itself. */
export function itemContent(value) {
    if (FLAT_ITEMS.has(value.type)) return value;
    return value[value.type === "thought" ? "message" : value.type];
}

export const itemID = (value) => itemContent(value).id;

/** The item with these fields changed. */
export function withFields(value, fields) {
    if (FLAT_ITEMS.has(value.type)) return { ...value, ...fields };
    return { ...value, [value.type === "thought" ? "message" : value.type]: { ...itemContent(value), ...fields } };
}

/** The item with this time, when it has none and is of a type that has one. */
export function stamped(value, timestamp) {
    if (["toolCall", "system", "error"].includes(value.type) || itemContent(value).timestamp !== undefined) return value;
    return withFields(value, { timestamp });
}

/** The JSON object of an item, for the host or a transcript. */
export const encodeItem = (value) => item.encode(value);

/** An item from an object, JSON text or its UTF-8 bytes; null when it is no item this version knows. */
export const decodeItem = (value) => decodeOrNull(item, value);

// MARK: - Events

const permissionRequest = record({
    id: string,
    toolCallID: optional(string),
    title: string,
    options: listOf(record({ id: string, name: string, kind: oneOf("allow_once", "allow_always", "reject_once", "reject_always") })),
});

// `category` is "model", "mode" or the agent's own; `currentValue` is the value of one of the options.
const configOptions = listOf(record({
    id: string,
    name: string,
    category: optional(string),
    currentValue: string,
    options: listOf(record({ value: string, name: string, description: optional(string) })),
}));

const sessionInfo = record({
    sessionId: string,
    agentName: optional(string),
    agentVersion: optional(string),
    protocolVersion: optional(integer),
    agentPid: optional(integer),
    canLoadSession: boolean,
    canPrime: boolean,
    resumed: boolean,
});

// A piece of a stream may end within a surrogate pair, whose other half begins the next one.
const pieceOfText = type((value) => typeof value === "string");

// The fields of an event beside its `event`; ChatTransport.js says what each one means.
const EVENTS = new Map(Object.entries({
    sessionReady: { sessionID: string, configOptions },
    sessionInfo: { sessionInfo },
    sessionEvent: { sessionEvent },
    messageStart: { itemID: string, role },
    messageDelta: { itemID: string, text: pieceOfText },
    messageEnd: { itemID: string, stopReason: optional(string) },
    thoughtDelta: { itemID: string, text: pieceOfText },
    toolCall: { toolCall },
    toolCallUpdate: {
        update: record({
            id: string,
            title: optional(string),
            kind: optional(toolCallKind),
            status: optional(toolCallStatus),
            contentText: optional(string),
            diff: optional(toolCallDiff),
            rawInput: optional(string),
            rawOutput: optional(string),
        }),
    },
    permissionRequest: { request: permissionRequest },
    permissionResolved: { requestID: string },
    plan: { plan },
    usage: { usage },
    currentModeChanged: { modeID: string },
    commandsAvailable: { commands: listOf(record({ name: string, description: string })) },
    configOptionsChanged: { configOptions },
    image: { itemID: string, role, image },
    imageAdded: { item: imageItem },
    system: { text: string },
    transientSystem: { text: string },
    error: { message: string, recoverable: boolean },
    resumeCheckpoint: { sessionID: string, afterSeq: integer },
    messageReceived: { message },
    messageIDConfirmed: { localID: string, serverID: string },
    messageStatusChanged: { itemID: string, status: messageStatus },
    messageStatusWatermark: { status: messageStatus, upToItemID: string },
    reactionsChanged: { itemID: string, reactions },
    messageEdited: { itemID: string, newText: string, editedAt: string },
    messageDeleted: { itemID: string },
    memberEvent: { memberEvent },
    callEvent: { callEvent },
    fileAdded: { file },
    fileProgress: { itemID: string, progress: optional(double), transferStatus },
    typingChanged: { isTyping: boolean, senderID: optional(string), senderName: optional(string) },
    participantsChanged: { participants },
    historyPage: { items: listOf(item), hasMore: boolean },
    connectionStateChanged: { state: oneOf("connecting", "connected", "reconnecting", "offline") },
}).map(([name, fields]) => [name, record(fields)]));

/** An event of a transport from an object, JSON text or its UTF-8 bytes; null when it is none. */
export const decodeEvent = (value) => decodeOrNull({
    decode(given) {
        const name = isObject(given) ? ownValue(given, "event") : undefined;
        const fields = EVENTS.get(name);
        if (!fields) throw new Unreadable();
        return { event: name, ...fields.decode(given) };
    },
}, value);

// MARK: - Transcript

/** The JSON object of a transcript. An empty plan and the notes of what could not be read are left out. */
export function encodeTranscript({ version = 1, items, usage: used, plan: entries, title, participants: roster }) {
    const result = { version, items: items.map(encodeItem) };
    if (used) result.usage = usage.encode(used);
    if (entries?.length) result.plan = plan.encode(entries);
    if (title !== undefined && title !== null) result.title = title;
    if (roster) result.participants = participants.encode(roster);
    return result;
}

/**
 * A transcript from an object, JSON text or its UTF-8 bytes; null when it is none. `items` and `plan` are always there.
 *
 * An item that cannot be read becomes an error row in its place, and a `usage`, `plan`, `title` or `participants` that
 * cannot be read is left out, so that neither costs the conversation. `unreadableItemCount` and `unreadableFields` tell
 * of them. A host must not write such a transcript over the one it came from.
 */
export const decodeTranscript = (value) => decodeOrNull({ decode: transcriptFrom }, value);

function transcriptFrom(value) {
    // Every field of a transcript is optional, so any object would read as an empty one: a Promise, a Response or a
    // Blob handed over by mistake would then empty the conversation. Swift takes only a dictionary.
    if (!isDictionary(value)) throw new Unreadable();
    const version = decodeField(value, "version", withDefault(integer, 1));
    const { items, unreadableItemCount } = readItems(decodeField(value, "items", withDefault(anyList, [])));
    const result = { version, items, plan: [], unreadableItemCount, unreadableFields: [] };
    for (const [name, field] of Object.entries({ usage, plan, title: string, participants })) {
        try {
            const decoded = decodeField(value, name, optional(field));
            if (decoded !== undefined) result[name] = decoded;
        } catch (error) {
            if (!(error instanceof Unreadable)) throw error;
            result.unreadableFields.push(name);
        }
    }
    return result;
}

const isDictionary = (value) => isObject(value) && Object.prototype.toString.call(value) === "[object Object]";

const anyList = type(Array.isArray);

function readItems(values) {
    const read = Array.from(values, (value) => readOrNull(item, value));
    // A placeholder's id is by position and not one found in what could not be read: that is most likely the id of
    // another item, whose updates would then go to the placeholder.
    const taken = new Set(read.filter(Boolean).map(itemID));
    let unreadableItemCount = 0;
    const items = read.map((readItem, index) => {
        if (readItem) return readItem;
        unreadableItemCount += 1;
        const base = `unreadable-item-${index}`;
        let id = base;
        for (let bump = 1; taken.has(id); bump += 1) id = `${base}-${bump}`;
        taken.add(id);
        const given = isObject(values[index]) ? ownValue(values[index], "type") : undefined;
        const reason = isText(given) ? `type "${given}"` : "no type given";
        return { type: "error", id, text: `This entry could not be read (${reason}).` };
    });
    return { items, unreadableItemCount };
}

// MARK: - Reading

function readOrNull(fieldType, value) {
    try {
        return fieldType.decode(value);
    } catch (error) {
        if (error instanceof Unreadable) return null;
        throw error;
    }
}

function decodeOrNull(fieldType, value) {
    const parsed = parse(value);
    return parsed === null ? null : readOrNull(fieldType, parsed);
}

// JSON text, or its bytes, as a value; any other value as it is; null when it cannot be parsed.
function parse(value) {
    try {
        const given = isBytes(value) ? readText(value) : value;
        return typeof given === "string" ? JSON.parse(given.replace(/^\uFEFF/, "")) : given;
    } catch {
        return null;
    }
}

export const isBytes = (value) => value instanceof ArrayBuffer || ArrayBuffer.isView(value);

/** The text of UTF-8 bytes; throws when they are none. */
export const readText = (bytes) => new TextDecoder("utf-8", { fatal: true }).decode(bytes);

/** A plain object, from itself, its JSON text or the bytes of that; null for anything else. */
export function readObject(value) {
    const parsed = parse(value);
    return isDictionary(parsed) ? parsed : null;
}

/** JSON text with sorted keys, the same for equal values. */
export const sortedJSON = (value) => JSON.stringify(value, (_, part) => (
    isObject(part) ? Object.fromEntries(Object.entries(part).sort(([a], [b]) => (a < b ? -1 : 1))) : part));
