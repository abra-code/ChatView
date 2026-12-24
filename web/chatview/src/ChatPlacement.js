// Where each item of a chat between people goes, and what stands around it: on whose side it is, the name above a run of
// one sender, the avatar and the time at its end, and the day where a new one begins. A port of what ChatView.swift works
// out for ChatDualTranscript.swift. The view only draws it (view/ChatDualRows.js). No DOM.

import { itemContent } from "./ChatModel.js";
import { chatDates } from "./ChatText.js";
import { parseTimestamp } from "./ChatTimestamp.js";
import { layoutTranscript } from "./ChatTranscriptLayout.js";

// What people send each other. The other items end a run, and stand in the middle.
const SENT = ["message", "image", "file"];
const TIMED = [...SENT, "memberEvent", "callEvent"];

export class ChatPlacement {
    #configuration;
    #dates;
    #known = new WeakMap(); // { moment, clock } of an item, which is never changed in place
    #days = new Map();      // the day of each moment there was the last time: asking for it takes long

    constructor(configuration, dates = chatDates()) {
        this.#configuration = configuration;
        this.#dates = dates;
    }

    /**
     * A place for each item: `{ isFirstInRun, isLastInRun, day }`, where `day` is the text of the line above it, if there is
     * one. One that somebody has sent has also
     *
     *     isOwn     whether the user has sent it, here or on another device
     *     sender    the name of who has, if it is known
     *     name      the same, where it is to be shown
     *     avatar    where there is room for one: the address of a picture or "", and undefined where there is none
     *     hasAvatar whether it is to be shown in that room
     *     clock     the time to show under it
     */
    places(items, participants) {
        const roster = new Map();
        for (const participant of participants) if (!roster.has(participant.id)) roster.set(participant.id, participant);
        const { showRoleLabels, showAvatars, showTimestamps, roles } = this.#configuration;
        const hasNames = showRoleLabels || participants.filter(({ isSelf }) => isSelf !== true).length > 1;

        const senders = items.map((item) => {
            if (!SENT.includes(item.type)) return undefined;
            const { role, senderID, senderName, avatarURL } = itemContent(item);
            const participant = senderID === undefined ? undefined : roster.get(senderID);
            const isOwn = role === "local" || participant?.isSelf === true;
            return {
                key: isOwn ? "own" : `other ${senderID ?? role}`,
                isOwn,
                sender: senderName || (participant ? participant.name : roles[role].label),
                avatar: showAvatars && !isOwn ? avatarURL || participant?.avatarURL || "" : undefined,
            };
        });
        const entries = items.map((item, index) => (
            { senderKey: senders[index]?.key, isGroupable: senders[index] !== undefined, time: this.#of(item).moment }));
        const days = new Map();
        const layout = layoutTranscript(entries, (moment) => {
            const day = days.get(moment) ?? this.#days.get(moment) ?? this.#dates.dayNumber(moment);
            days.set(moment, day);
            return day;
        });
        this.#days = days;
        return items.map((item, index) => {
            const { isFirstInRun, isLastInRun, startsNewDay } = layout[index];
            const place = { isFirstInRun, isLastInRun, day: startsNewDay ? this.#dates.daySeparator(this.#of(item).moment) : undefined };
            if (!senders[index]) return place;
            const { isOwn, sender, avatar } = senders[index];
            return {
                ...place,
                isOwn,
                sender,
                name: hasNames && !isOwn && isFirstInRun && sender !== "" ? sender : undefined,
                avatar,
                hasAvatar: avatar !== undefined && isLastInRun,
                clock: showTimestamps && isLastInRun ? this.#clock(item) : undefined,
            };
        });
    }

    #of(item) {
        let known = this.#known.get(item);
        if (!known) {
            known = { moment: TIMED.includes(item.type) ? parseTimestamp(itemContent(item).timestamp) : null };
            this.#known.set(item, known);
        }
        return known;
    }

    #clock(item) {
        const known = this.#of(item);
        if (known.moment === null) return undefined;
        return known.clock ??= this.#dates.shortTime(known.moment);
    }
}
