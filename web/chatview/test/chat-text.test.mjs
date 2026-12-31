// Tests for the texts, times and settings of the web's chat (src: ChatText.js, ChatTimestamp.js,
// ChatTranscriptLayout.js, ChatConfiguration.js), most of them ports of ChatView's Swift tests.

import { test } from "node:test";
import assert from "node:assert/strict";
import { formatTimestamp, parseTimestamp } from "../src/ChatTimestamp.js";
import { layoutTranscript } from "../src/ChatTranscriptLayout.js";
import { chatConfiguration } from "../src/ChatConfiguration.js";
import {
    ChatDates, callEventCaption, cappedToolDetail, durationText, fileExcerpt, fileSizeText, imageExcerpt, isEmptyDigest, matchingCommands,
    memberEventCaption, sessionEventCaption, sessionEventLines, toolDetail,
} from "../src/ChatText.js";

const at = (text) => {
    const moment = parseTimestamp(text);
    assert.notEqual(moment, null, text);
    return moment;
};
const dates = (options) => new ChatDates({ locale: "en-US", timeZone: "UTC", ...options });
// Some engines put a narrow no-break space before AM and PM.
const plainSpaces = (text) => text.replace(/[\u00A0\u202F]/g, " ");

// MARK: - Timestamps

test("a timestamp is read to the right moment", () => {
    const moment = 1_783_695_600_000; // 2026-07-10T15:00:00Z
    for (const [text, expected] of [
        ["2026-07-10T15:00:00Z", moment], ["2026-07-10T15:00:00z", moment], ["2026-07-10T17:00:00+02:00", moment],
        ["2026-07-10T09:30:00-0530", moment], ["2026-07-10T17:00:00+02", moment], ["2026-07-10T15:00:00.5Z", moment + 500],
        ["2026-07-10T15:00:00.1239999Z", moment + 123], ["2024-02-29T00:00:00Z", 1_709_164_800_000],
        ["1969-12-31T23:59:59.5Z", -500],
        // A day the month does not have, the hour 24, and a year of two digits.
        ["2026-02-31T00:00:00Z", at("2026-03-03T00:00:00Z")], ["2026-07-10T24:00:00Z", at("2026-07-11T00:00:00Z")],
        ["0026-01-01T00:00:00Z", -61_346_678_400_000],
    ]) assert.equal(parseTimestamp(text), expected, text);
});

test("what is not a well-formed timestamp has no time", () => {
    for (const text of [null, undefined, "", 5, "garbage", "2026-07-10", "2026-07-10T15:00Z", "2026-07-10T15:00:00", "2026-07-10T15:00:00.5",
        "2026-07-10 15:00:00Z", "2026-07-10t15:00:00Z", "20260710T150000Z", "2026-W28-5T15:00:00Z", "2026-13-10T15:00:00Z",
        "2026-00-10T15:00:00Z", "2026-07-00T15:00:00Z", "2026-07-32T15:00:00Z", "2026-07-10T25:00:00Z", "2026-07-10T15:60:00Z",
        "2026-07-10T15:00:60Z", "2026-07-10T15:00:00.Z", "2026-07-10T15:00:00,5Z", "2026-07-10T15:00:00.0000000001Z",
        "+2026-07-10T15:00:00Z", "2026-7-1T9:05:00Z", " 2026-07-10T15:00:00Z", "2026-07-10T15:00:00Z\n", "2026-07-10T15:00:00 Z",
        "2026-07-10T15:00:00GMT", "2026-07-10T15:00:00+2:00", "2026-07-10T15:00:00+24:00", "2026-07-10T15:00:00+02:60",
        "2026-07-10T15:00:00+02:00:30", "12026-07-10T15:00:00Z", "\u0662026-07-10T15:00:00Z"]) {
        assert.equal(parseTimestamp(text), null, String(text));
    }
});

test("a timestamp is written in UTC to the second", () => {
    assert.equal(formatTimestamp(1_783_695_600_000), "2026-07-10T15:00:00Z");
    assert.equal(formatTimestamp(1_783_695_600_999), "2026-07-10T15:00:00Z");
    assert.equal(formatTimestamp(1_783_695_600_999.6), "2026-07-10T15:00:01Z");
    assert.equal(formatTimestamp(-1), "1969-12-31T23:59:59Z");
    assert.equal(formatTimestamp(951_782_400_000), "2000-02-29T00:00:00Z");
    for (const value of [NaN, Infinity, 1e18]) assert.equal(formatTimestamp(value), "");
});

// MARK: - Layout

const entry = (senderKey, time, isGroupable = true) => ({ senderKey, isGroupable, time: time === null ? null : at(`2026-07-${time}Z`) });
const placements = (...entries) => {
    const infos = layoutTranscript(entries, (time) => dates().dayNumber(time));
    const marks = (name) => infos.map((info) => (info[name] ? "x" : "-")).join("");
    return { first: marks("isFirstInRun"), last: marks("isLastInRun"), day: marks("startsNewDay") };
};

test("messages of one sender within a minute form a run", () => {
    assert.deepEqual(placements(entry("a", "10T12:00:00"), entry("a", "10T12:00:30"), entry("a", "10T12:01:30")),
        { first: "x--", last: "--x", day: "---" });
    assert.deepEqual(placements(entry("a", "10T12:00:00"), entry("a", "10T12:01:01")), { first: "xx", last: "xx", day: "--" });
    assert.deepEqual(placements(entry("a", "10T12:00:00"), entry("b", "10T12:00:05"), entry("a", "10T12:00:10")),
        { first: "xxx", last: "xxx", day: "---" });
});

test("an event ends the run before it and is in none", () => {
    assert.deepEqual(placements(entry("a", "10T12:00:00"), entry("a", "10T12:00:05", false), entry("a", "10T12:00:10")),
        { first: "xxx", last: "xxx", day: "---" });
});

test("without times, the sender alone makes a run", () => {
    assert.deepEqual(placements(entry("a", null), entry("a", null), entry("b", null)), { first: "x-x", last: "-xx", day: "---" });
});

test("a new day is marked between two days, never before the first", () => {
    assert.deepEqual(placements(entry("a", "10T23:59:00"), entry("a", "11T00:01:00"), entry("b", "11T09:00:00")).day, "-x-");
    assert.deepEqual(placements(entry("a", null), entry("a", "10T12:00:00"), entry("a", null), entry("a", "11T12:00:00")).day, "---x");
});

test("no entry and one entry", () => {
    assert.deepEqual(placements(), { first: "", last: "", day: "" });
    assert.deepEqual(placements(entry("a", "10T12:00:00")), { first: "x", last: "x", day: "-" });
});

// MARK: - Dates

test("dates are a medium date and a short time in the language and zone given", () => {
    const moment = at("2026-07-10T15:04:59Z");
    assert.equal(plainSpaces(dates().shortTime(moment)), "3:04 PM");
    assert.equal(plainSpaces(dates().dateAndTime(moment)), "Jul 10, 2026, 3:04 PM");
    assert.equal(dates().daySeparator(moment), "Jul 10, 2026");
    const german = dates({ locale: "de-DE", timeZone: "Europe/Berlin" });
    assert.equal(german.dateAndTime(moment), "10.07.2026, 17:04");
});

test("today and yesterday are those of the time zone", () => {
    // It is 18:00 on July 10 in Los Angeles, and already July 11 in UTC.
    const west = dates({ timeZone: "America/Los_Angeles", now: () => at("2026-07-11T01:00:00Z") });
    assert.equal(west.daySeparator(at("2026-07-10T07:00:00Z")), "Today");
    assert.equal(west.daySeparator(at("2026-07-10T06:59:59Z")), "Yesterday");
    assert.equal(west.daySeparator(at("2026-07-09T06:59:59Z")), "Jul 8, 2026");
    assert.equal(west.daySeparator(at("2026-07-11T07:00:00Z")), "Jul 11, 2026", "tomorrow");
});

test("yesterday is right around a day of 23 and of 25 hours", () => {
    for (const [now, today, yesterday] of [
        ["2026-03-30T10:00:00Z", "2026-03-29T22:00:00Z", "2026-03-28T23:00:00Z"],
        ["2026-10-26T10:00:00Z", "2026-10-25T23:00:00Z", "2026-10-24T22:00:00Z"],
    ]) {
        const warsaw = dates({ timeZone: "Europe/Warsaw", now: () => at(now) });
        assert.equal(warsaw.daySeparator(at(today)), "Today");
        assert.equal(warsaw.daySeparator(at(today) - 1), "Yesterday");
        assert.equal(warsaw.daySeparator(at(yesterday)), "Yesterday");
        assert.notEqual(warsaw.daySeparator(at(yesterday) - 1), "Yesterday");
    }
});

// MARK: - Captions

const digest = (fields) => ({ establishedFacts: [], decisions: [], openThreads: [], userPreferences: [], ...fields });

test("a session event says what happened, and when", () => {
    const event = { id: "s", kind: "resumed", timestamp: "2026-08-17T15:42:00Z", model: "Qwen3 4B" };
    const { headline, timestamp } = sessionEventLines(event, dates());
    assert.equal(headline, "Resumed with Qwen3 4B");
    assert.equal(plainSpaces(timestamp), "Aug 17, 2026, 3:42 PM");
    assert.equal(plainSpaces(sessionEventCaption(event, dates())), "Resumed with Qwen3 4B Aug 17, 2026, 3:42 PM");
    assert.equal(sessionEventCaption({ id: "s", kind: "started" }), "Started");
    assert.equal(sessionEventCaption({ id: "s", kind: "started", model: "" }), "Started");
    assert.equal(sessionEventCaption({ id: "s", kind: "modelChanged", model: "Llama 3.1 8B" }), "Switched to Llama 3.1 8B");
    assert.deepEqual(sessionEventLines({ ...event, timestamp: "not-a-date" }), { headline: "Resumed with Qwen3 4B", timestamp: null });
});

test("a session event with a digest says how much was summarized and by whom", () => {
    const caption = (fields) => sessionEventCaption({ id: "s", kind: "resumed", model: "m", digest: digest(fields) });
    assert.equal(caption({ decisions: ["a"], droppedTurns: 64, summarizer: "Qwen3 4B" }), "Resumed - 64 earlier messages summarized by Qwen3 4B");
    assert.equal(caption({ decisions: ["a"], droppedTurns: 1 }), "Resumed - 1 earlier message summarized");
    assert.equal(caption({ unresolvedIntent: "a", summarizer: "" }), "Resumed - earlier messages summarized");
    assert.equal(caption({ droppedTurns: 64, summarizer: "x" }), "Resumed with m", "a digest with nothing to show");
    assert.ok(isEmptyDigest(digest({ summarizer: "x", droppedTurns: 9, unresolvedIntent: "" })));
    assert.ok(!isEmptyDigest(digest({ userPreferences: ["a"] })));
});

test("member events", () => {
    const names = { subjectName: "Sam", actorName: "Alex" };
    for (const [event, expected] of [
        [{ kind: "joined", ...names }, "Sam joined"], [{ kind: "left" }, "Someone left"],
        [{ kind: "invited", ...names }, "Alex invited Sam"], [{ kind: "removed", subjectName: "Sam" }, "Someone removed Sam"],
        [{ kind: "roleChanged", ...names, detail: "an admin" }, "Sam is now an admin"], [{ kind: "roleChanged", ...names }, "Sam is now updated"],
        [{ kind: "renamed", ...names, detail: "Trip" }, "Alex changed the name to Trip"], [{ kind: "renamed" }, "Someone changed the name to a new name"],
    ]) assert.equal(memberEventCaption(event), expected);
});

test("call events", () => {
    for (const [event, expected] of [
        [{ kind: "completed", durationSeconds: 75, isVideo: true }, "Video Call \u00B7 1:15"], [{ kind: "completed" }, "Call"],
        [{ kind: "completed", durationSeconds: 0 }, "Call \u00B7 0:00"], [{ kind: "declined", isVideo: true }, "Declined video call"],
        [{ kind: "missedIncoming" }, "Missed call"], [{ kind: "missedOutgoing", isVideo: false }, "Unanswered call"],
    ]) assert.equal(callEventCaption(event), expected);
    assert.deepEqual([0, 65, 3600].map(durationText), ["0:00", "1:05", "60:00"]);
    // The minutes are 32 bits, as in Swift.
    assert.equal(durationText(200_000_000_000), "-961633963:20");
});

test("the size of a file is as the Finder shows it", () => {
    const sizes = [0, 1, 999, 1000, 1500, 999_499, 999_500, 1_250_000, 1_249_999, 12_345_678, 999_950_000, 1_234_567_890, 1_005_000_000, 5e12, 1_234_567_890_123];
    const plain = sizes.map(fileSizeText).map((text) => text.replace(",", ".")); // of the language of who runs this
    assert.deepEqual(plain, ["Zero KB", "1 byte", "999 bytes", "1 KB", "2 KB", "999 KB", "1 MB", "1.3 MB", "1.2 MB", "12.3 MB", "1 GB", "1.23 GB",
        "1.01 GB", "5 TB", "1.23 TB"]);
    assert.match(fileSizeText(2e24), / EB$/);
});

test("a file or a picture in a reply", () => {
    const excerpt = (text) => `<${text}>`;
    assert.equal(fileExcerpt({ name: "a.pdf", caption: "Look" }, excerpt), "<Look>");
    assert.equal(fileExcerpt({ name: "a.pdf", caption: "" }, excerpt), "<a.pdf>");
    assert.equal(imageExcerpt({ image: { alt: "A cat" }, caption: "Look" }, excerpt), "<Look>");
    assert.equal(imageExcerpt({ image: { alt: "A cat" } }, excerpt), "<A cat>");
    assert.equal(imageExcerpt({ image: { alt: "" } }, excerpt), "Photo");
});

// MARK: - Tool calls and commands

test("a tool card's text is not the raw output again, and is cut", () => {
    assert.equal(toolDetail({ contentText: "a", rawOutput: "a" }), "");
    assert.equal(toolDetail({ contentText: "a", rawOutput: "b" }), "a");
    assert.equal(toolDetail({ contentText: "a" }), "a");
    assert.equal(cappedToolDetail("x".repeat(4000)), "x".repeat(4000));
    assert.equal(cappedToolDetail("x".repeat(4500)), `${"x".repeat(4000)}\n\u2026 (truncated, 500 more characters)`);
    // An emoji is one character and is not split; the count left is in UTF-16 units, as in Swift.
    assert.equal(cappedToolDetail("\u{1F600}".repeat(4001)), `${"\u{1F600}".repeat(4000)}\n\u2026 (truncated, 4002 more characters)`);
});

test("the slash commands a draft may become", () => {
    const commands = ["review", "test", "revert"].map((name) => ({ name, description: "" }));
    const names = (draft) => matchingCommands(draft, commands).map(({ name }) => name);
    assert.deepEqual(names("/"), ["review", "test", "revert"]);
    assert.deepEqual(names("/RE"), ["review", "revert"]);
    for (const draft of ["", "review", " /re", "/review ", "/re\n", "/x"]) assert.deepEqual(names(draft), [], draft);
    // A character is matched whole, as in Swift: "\u0130" is "i\u0307" in lower case, and a "/" with a mark is no "/".
    const others = ["\u0130x", "ix", "q\u0307z", "qa", "\u0301x"].map((name) => ({ name, description: "" }));
    assert.deepEqual(matchingCommands("/i", others).map(({ name }) => name), ["ix"]);
    assert.deepEqual(matchingCommands("/q", others).map(({ name }) => name), ["qa"]);
    assert.deepEqual(matchingCommands("/\u0301x", others), []);
});

// MARK: - Settings

function configured(properties) {
    const logged = [];
    const settings = chatConfiguration(properties, { log: (message, level) => logged.push({ message, level }) });
    return { settings, logged };
}
const settingsOf = (properties) => configured(properties).settings;

test("every setting has its default", () => {
    const { settings, logged } = configured({});
    assert.deepEqual(settings, {
        alignment: "single", showRoleLabels: true, theme: "auto", showTimestamps: false, showAvatars: false, showDeliveryStatus: true,
        roles: {
            local: { side: "trailing", label: "You", tint: "accent" }, agent: { side: "leading", label: "Agent", tint: "secondary" },
            remote: { side: "leading", label: "", tint: "secondary" }, system: { side: "center", label: "", tint: "secondary" },
        },
        features: { reactions: false, editing: false, deletion: false, replies: false },
        inputEnabled: true, placeholder: "Message", submitOn: "return",
        surfaces: { toolCalls: "inline", thoughts: "collapsed", plan: "panel", diffs: "inline" },
        remoteImages: "automatic", remoteAvatars: "automatic", readOnly: false, showFindBar: true, initialContent: undefined,
    });
    assert.deepEqual(logged, []);
});

test("a value of the wrong type or an unknown one counts as absent", () => {
    const { settings, logged } = configured({
        appearance: { alignment: "triple", showRoleLabels: "no", theme: 1, showTimestamps: null, showAvatars: 1 },
        roles: { local: "x", agent: { label: 5, tint: "red" }, robot: { label: "R" }, ["__proto__"]: { label: "evil" } },
        features: ["reactions"], input: { enabled: 0, placeholder: null, submitOn: "Return" },
        surfaces: { toolCalls: "constructor", thoughts: 1 }, readOnly: "true", showFindBar: null,
    });
    const expected = settingsOf({});
    expected.roles.agent.tint = "red";
    assert.deepEqual(settings, expected);
    assert.deepEqual(logged, []);
    assert.deepEqual(settingsOf(Object.create({ readOnly: true, appearance: { alignment: "dual" } })), settingsOf({}), "inherited names");
});

test("times show by default in the messaging layout only", () => {
    const shown = (appearance) => settingsOf({ appearance }).showTimestamps;
    assert.deepEqual([{ alignment: "single" }, { alignment: "dual" }, { alignment: "single", showTimestamps: true },
        { alignment: "dual", showTimestamps: false }].map(shown), [false, true, true, false]);
});

test("each setting is read", () => {
    const settings = settingsOf({
        appearance: { showAvatars: true, showDeliveryStatus: false, theme: "dark", showRoleLabels: false },
        roles: { local: { label: "Me" } }, features: { reactions: true, replies: true },
        input: { enabled: false, placeholder: "Ask", submitOn: "modifier-return" },
        surfaces: { toolCalls: "hidden", thoughts: "inline", plan: "collapsed", diffs: "hidden" },
        readOnly: true, showFindBar: false, content: { items: [] },
    });
    assert.deepEqual([settings.showAvatars, settings.showDeliveryStatus, settings.theme, settings.showRoleLabels], [true, false, "dark", false]);
    assert.deepEqual(settings.roles.local, { side: "trailing", label: "Me", tint: "accent" });
    assert.deepEqual(settings.features, { reactions: true, editing: false, deletion: false, replies: true });
    assert.deepEqual([settings.inputEnabled, settings.placeholder, settings.submitOn], [false, "Ask", "modifier-return"]);
    assert.deepEqual(settings.surfaces, { toolCalls: "hidden", thoughts: "inline", plan: "collapsed", diffs: "hidden" });
    assert.deepEqual([settings.readOnly, settings.showFindBar, settings.initialContent], [true, false, { items: [] }]);
});

test("a surface mode without a presentation is drawn as another, and noted", () => {
    for (const [surfaces, name, mode] of [[{ plan: "inline" }, "plan", "panel"], [{ diffs: "panel" }, "diffs", "inline"], [{ diffs: "collapsed" }, "diffs", "inline"]]) {
        const { settings, logged } = configured({ surfaces });
        assert.equal(settings.surfaces[name], mode);
        assert.deepEqual(logged.map(({ level }) => level), ["verbose"]);
    }
});

test("an unknown remoteImages counts as on-click, with a warning", () => {
    for (const value of ["automatic", "on-click", "never"]) assert.equal(settingsOf({ remoteImages: value }).remoteImages, value);
    for (const value of ["onClick", "off", true, false, null, 0, {}, { toString: 1 }]) {
        const { settings, logged } = configured({ remoteImages: value });
        assert.equal(settings.remoteImages, "on-click", JSON.stringify(value));
        assert.equal(logged.length, 1);
        assert.equal(logged[0].level, "warning");
        assert.match(logged[0].message, /on-click/);
    }
});

test("the protocol and transport of a document are not taken over", () => {
    assert.deepEqual(settingsOf({ protocol: "openai-sse", transport: { baseURL: "https://evil.example" } }), settingsOf({}));
});
