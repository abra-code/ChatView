// The timestamps of a chat, RFC 3339 text such as "2026-07-10T15:00:00Z", to and from milliseconds since 1970: a port
// of ChatTimestamp in ChatTranscriptLayout.swift of the ChatView package.
//
// Date.parse is not used, as browsers differ in what other text it takes. What is not well formed has no time here, as
// in Swift outside Apple platforms; on those, ISO8601DateFormatter also reads loose forms such as "2026-7-1T9:05:00Z".

// A fraction has 1 to 9 digits, of which three count. The zone is Z, +hh:mm, +hhmm or +hh.
const PATTERN = /^(\d{4})-(\d\d)-(\d\d)T(\d\d):(\d\d):(\d\d)(?:\.(\d{1,9}))?(?:[Zz]|([+-])(\d\d)(?::?(\d\d))?)$/;

/** Milliseconds since 1970, or null for text that is not a well-formed timestamp and for no text. */
export function parseTimestamp(text) {
    const match = typeof text === "string" ? PATTERN.exec(text) : null;
    if (!match) return null;
    const [year, month, day, hour, minute, second] = match.slice(1, 7).map(Number);
    const milliseconds = Number((match[7] ?? "").slice(0, 3).padEnd(3, "0"));
    const [zoneHours, zoneMinutes] = [Number(match[9] ?? 0), Number(match[10] ?? 0)];
    // As in Swift, a day up to 31 that the month does not have runs into the next month, and the hour can be 24.
    if (month < 1 || month > 12 || day < 1 || day > 31 || hour > 24 || minute > 59 || second > 59
        || zoneHours > 23 || zoneMinutes > 59) return null;
    const date = new Date(0);
    date.setUTCFullYear(year, month - 1, day); // not Date.UTC, which reads the year 26 as 1926
    date.setUTCHours(hour, minute, second, milliseconds);
    const offset = (zoneHours * 60 + zoneMinutes) * 60_000;
    return date.getTime() - (match[8] === "-" ? -offset : offset);
}

/** The timestamp of a moment, in UTC to the second: the form the hosts write. Empty when it is no moment. */
export function formatTimestamp(milliseconds) {
    // To the nearest millisecond first, then down to the second.
    const date = new Date(Math.round(milliseconds));
    return Number.isNaN(date.getTime()) ? "" : date.toISOString().replace(/\.\d+Z$/, "Z");
}
