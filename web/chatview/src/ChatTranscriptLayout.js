// Where the messages of a transcript stand to each other: which ones form a run of one sender, and where a new day
// begins. A port of ChatTranscriptLayout.swift of the ChatView package. No DOM.

/** Messages of one sender form a run while each is at most this many milliseconds from the one before. */
export const RUN_WINDOW = 60_000;

/**
 * The placement of each entry: `{ isFirstInRun, isLastInRun, startsNewDay }`.
 *
 * An entry is `{ senderKey, isGroupable, time }`: messages and files are groupable, an event is not and ends the run
 * before it. `time` is in milliseconds since 1970, null for none; entries without one are grouped by sender alone.
 * `dayOf(time)` gives a value that is the same for moments on one day (ChatDates.dayNumber).
 */
export function layoutTranscript(entries, dayOf, runWindow = RUN_WINDOW) {
    const continuesRun = entries.map((entry, index) => index > 0 && isSameRun(entries[index - 1], entry, runWindow));
    let lastDay = null;
    return entries.map(({ time }, index) => {
        const day = hasTime(time) ? dayOf(time) : null;
        // A separator goes between two days, so the first entry that has a time gets none.
        const startsNewDay = day !== null && lastDay !== null && day !== lastDay;
        lastDay = day ?? lastDay;
        return { isFirstInRun: !continuesRun[index], isLastInRun: !continuesRun[index + 1], startsNewDay };
    });
}

const hasTime = (time) => time !== null && time !== undefined;

function isSameRun(previous, current, runWindow) {
    if (!previous.isGroupable || !current.isGroupable || previous.senderKey !== current.senderKey) return false;
    if (!hasTime(previous.time) || !hasTime(current.time)) return true;
    return Math.abs(current.time - previous.time) <= runWindow;
}
