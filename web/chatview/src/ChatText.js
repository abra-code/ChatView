// The words a chat transcript shows: event captions, dates, the cut detail of a tool call and the matching of slash
// commands. A port of ChatText.swift, and of ChatItemExcerpt in ChatModel.swift, of the ChatView package. The view draws
// these texts and the find searches the same ones. No DOM.

import { firstCharacters } from "./ChatDiffView.js";
import { parseTimestamp } from "./ChatTimestamp.js";

// MARK: - Dates

/**
 * Dates and times in the user's language and time zone; tests pass their own. Moments are in milliseconds since 1970.
 * The styles are those of the DateFormatter in Swift: a medium date and a short time.
 */
export class ChatDates {
    #time;
    #date;
    #dateAndTime;
    #day;

    constructor({ locale = globalThis.navigator?.language || "en-US", timeZone, now = Date.now } = {}) {
        this.#time = new Intl.DateTimeFormat(locale, { timeStyle: "short", timeZone });
        this.#date = new Intl.DateTimeFormat(locale, { dateStyle: "medium", timeZone });
        this.#dateAndTime = new Intl.DateTimeFormat(locale, { dateStyle: "medium", timeStyle: "short", timeZone });
        this.#day = new Intl.DateTimeFormat("en-US", { year: "numeric", month: "numeric", day: "numeric", timeZone });
        this.now = now;
    }

    shortTime(moment) {
        return this.#time.format(moment);
    }

    dateAndTime(moment) {
        return this.#dateAndTime.format(moment);
    }

    /** "Today", "Yesterday" or a date, for the separator between two days. */
    daySeparator(moment) {
        const daysAgo = this.dayNumber(this.now()) - this.dayNumber(moment);
        if (daysAgo === 0) return "Today";
        if (daysAgo === 1) return "Yesterday";
        return this.#date.format(moment);
    }

    /** The number of the calendar day a moment is on; the next day has the next number, however long the day is. */
    dayNumber(moment) {
        const part = Object.fromEntries(this.#day.formatToParts(moment).map(({ type, value }) => [type, Number(value)]));
        return Date.UTC(part.year, part.month - 1, part.day) / 86_400_000;
    }
}

let userDates;

/** The dates in the user's language and time zone, made on first use. */
export const chatDates = () => (userDates ??= new ChatDates());

// MARK: - Event captions

const SESSION_VERBS = { started: "Started", resumed: "Resumed", modelChanged: "Switched" };

/**
 * The caption of a session event in two parts, `{ headline, timestamp }`: what happened, and when, null when the event
 * has no time that can be read. A digest that has something to show takes the place of the model.
 */
export function sessionEventLines(event, dates = chatDates()) {
    const parts = [SESSION_VERBS[event.kind]];
    if (event.digest && !isEmptyDigest(event.digest)) {
        const { droppedTurns, summarizer } = event.digest;
        parts.push(droppedTurns === undefined ? "- earlier messages summarized"
            : `- ${droppedTurns} earlier ${droppedTurns === 1 ? "message" : "messages"} summarized`);
        if (summarizer) parts.push(`by ${summarizer}`);
    } else if (event.model) {
        parts.push(`${event.kind === "modelChanged" ? "to" : "with"} ${event.model}`);
    }
    const moment = parseTimestamp(event.timestamp);
    return { headline: parts.join(" "), timestamp: moment === null ? null : dates.dateAndTime(moment) };
}

/** The caption of a session event in one line, for the centered caption and for a screen reader. */
export function sessionEventCaption(event, dates = chatDates()) {
    const { headline, timestamp } = sessionEventLines(event, dates);
    return timestamp === null ? headline : `${headline} ${timestamp}`;
}

/** Whether a digest has nothing to show; who wrote it and the counts alone are nothing. */
export function isEmptyDigest(digest) {
    return !digest.unresolvedIntent && digest.establishedFacts.length === 0 && digest.decisions.length === 0
        && digest.openThreads.length === 0 && digest.userPreferences.length === 0;
}

export function memberEventCaption(event) {
    return memberEventParts(event).map((part) => (typeof part === "string" ? part : part.name)).join("");
}

/** The same in parts: texts, and `{ name }` for what somebody has chosen, which a view can keep from turning the rest around. */
export function memberEventParts({ kind, subjectName = "Someone", actorName = "Someone", detail }) {
    const [subject, actor, chosen] = [{ name: subjectName }, { name: actorName }, detail === undefined ? undefined : { name: detail }];
    switch (kind) {
        case "joined": return [subject, " joined"];
        case "left": return [subject, " left"];
        case "invited": return [actor, " invited ", subject];
        case "removed": return [actor, " removed ", subject];
        case "roleChanged": return [subject, " is now ", chosen ?? "updated"];
        case "renamed": return [actor, " changed the name to ", chosen ?? "a new name"];
        default: throw new TypeError(`no member event "${kind}"`);
    }
}

export function callEventCaption({ kind, isVideo, durationSeconds }) {
    const call = isVideo ? "video call" : "call";
    switch (kind) {
        case "missedIncoming": return `Missed ${call}`;
        case "missedOutgoing": return `Unanswered ${call}`;
        case "declined": return `Declined ${call}`;
        case "completed": {
            const title = isVideo ? "Video Call" : "Call";
            return durationSeconds === undefined ? title : `${title} \u00B7 ${durationText(durationSeconds)}`;
        }
        default: throw new TypeError(`no call event "${kind}"`);
    }
}

/** Minutes and seconds, "1:05"; an hour is "60:00". The minutes are 32 bits, as in Swift. */
export function durationText(seconds) {
    return `${Math.trunc(seconds / 60) | 0}:${String(seconds % 60).padStart(2, "0")}`;
}

const SIZE_UNITS = ["KB", "MB", "GB", "TB", "PB", "EB"];

/** The size of a file as the Finder shows it (ByteCountFormatter): "999 bytes", "12 KB", "1.3 MB", "2.25 GB". */
export function fileSizeText(bytes) {
    if (bytes === 0) return "Zero KB";
    if (bytes < 1000) return `${bytes} ${bytes === 1 ? "byte" : "bytes"}`;
    for (let index = 0; ; index += 1) {
        const digits = 10 ** Math.min(index, 2);
        const size = Math.round(bytes / (1000 ** (index + 1) / digits)) / digits;
        if (size < 1000 || index === SIZE_UNITS.length - 1) return `${size.toLocaleString()} ${SIZE_UNITS[index]}`;
    }
}

// MARK: - What stands for a file or a picture in a reply

export const fileExcerpt = (file, excerpt) => excerpt(file.caption || file.name);

export function imageExcerpt(item, excerpt) {
    const text = item.caption || item.image.alt;
    return text ? excerpt(text) : "Photo";
}

// MARK: - Tool calls

export const TOOL_DETAIL_LIMIT = 4000;

/** For a call that waits for a permission, or has. More would only make the page slow. */
export const ASKED_TEXT_LIMIT = 100_000;

/** The Markdown a tool card shows: empty when it only repeats the raw output, which the card shows as it is. */
export const toolDetail = (call) => (call.contentText === call.rawOutput ? "" : call.contentText);

/** A tool call's text cut to a preview: it is often a whole file, and the card is no file viewer. */
export function cappedToolDetail(text, limit = TOOL_DETAIL_LIMIT) {
    if (text.length <= limit) return text;
    return `${firstCharacters(text, limit)}\n\u2026 (truncated, ${text.length - limit} more characters)`;
}

// Control characters, those that change the direction of the text after them, those that take no room, and those drawn
// as empty space that is no space (the Hangul fillers, the blank Braille pattern). Also the tags and the variation
// selectors that a text can hide words in. Without the line feed, the tab, and the carriage return of a line that ends in
// both. A joiner stays, as emoji and some scripts need it, and so do the selectors of emoji (U+FE0E, U+FE0F) and the tags
// of a flag such as that of Scotland.
const UNSEEN = new RegExp([
    "\\r\\n|\\u{1F3F4}[\\u{E0030}-\\u{E0039}\\u{E0061}-\\u{E007A}]{2,6}\\u{E007F}|",
    "[\\0-\\x08\\x0B-\\x1F\\x7F-\\x9F\\xAD\\u034F\\u061C\\u115F\\u1160\\u17B4\\u17B5\\u180E\\u200B\\u200E\\u200F\\u2028-\\u202E",
    "\\u2060-\\u206F\\u2800\\u3164\\uFE00-\\uFE0D\\uFEFF\\uFFA0\\uFFF9-\\uFFFB\\u{1D173}-\\u{1D17A}\\u{E0000}-\\u{E007F}\\u{E0100}-\\u{E01EF}]",
].join(""), "gu");

/**
 * A text in which the reader sees every character, with "<U+202E>" for one that has no look of its own. A command or a
 * path could look like another one with them, and the user is asked whether it may run.
 */
export function visibleText(text) {
    return text.replace(UNSEEN, (found) => (found.length > 2 || found === "\r\n" ? found : `<U+${found.codePointAt(0).toString(16).toUpperCase().padStart(4, "0")}>`));
}

// MARK: - Slash commands

/**
 * The commands `[{ name, description }]` that a draft may become: those whose name starts with what follows its "/". None
 * once the draft has a blank, as the name is complete then.
 */
export function matchingCommands(draft, commands) {
    if (!draft.startsWith("/") || !startsCharacter(draft, 1) || /\p{White_Space}/u.test(draft)) return [];
    const folded = (text) => text.toLowerCase().normalize();
    const start = folded(draft.slice(1));
    return commands.filter(({ name }) => {
        const foldedName = folded(name);
        return foldedName.startsWith(start) && startsCharacter(foldedName, start.length);
    });
}

const graphemes = typeof Intl.Segmenter === "function" ? new Intl.Segmenter("en", { granularity: "grapheme" }) : null;

// Whether a character the reader sees starts at `index`. Swift compares characters, so "/i" is no start of "\u0130x",
// which is "i\u0307x" in lower case, and "/" with a combining mark is no "/".
const startsCharacter = (text, index) => index >= text.length || graphemes === null || graphemes.segment(text).containing(index).index === index;
