// The rows of a chat between people (`appearance.alignment` "dual"), as ChatView draws them on Apple: what the user has sent
// at the trailing edge in the color of their role, what others have sent at the leading one, and all else in the middle.
//
// A row is as in ChatRows.js, and has `place(place)` for what stands around it (ChatPlacement.js), which changes with its
// neighbors. The nodes of the content stay in the page then, or the reader's selection would go.

import { firstCharacters } from "../ChatDiffView.js";
import { itemID } from "../ChatModel.js";
import { allowsImage, isRemoteImage } from "../ChatRichText.js";
import { callEventCaption, memberEventParts, sessionEventCaption } from "../ChatText.js";
import { ChatFileCard, ChatVoicePlayer } from "./ChatFileCard.js";
import { icon, make, prose } from "./ChatParts.js";
import { ChatReactionBadge } from "./ChatReactionBadge.js";
import { replyQuote } from "./ChatReply.js";
import { caption, nothing, safeURL, WARNING } from "./ChatRows.js";

const PEOPLE = "M9 11.5a3.5 3.5 0 1 0 0-7a3.5 3.5 0 0 0 0 7ZM2.5 19.5c0-3.6 2.8-5.5 6.5-5.5s6.5 1.9 6.5 5.5ZM16 11.5a3 3 0 1 0-1-5.8M18 14.2"
    + "c2.2.5 3.6 2.2 3.6 5.3h-2.5";
const PHONE = "M6.5 3.5l3 5-2 2c1 2.5 3.5 5 6 6l2-2 5 3c0 2.5-1.5 3.5-3.5 3.5C10 21 3 14 3 7c0-2 1-3.5 3.5-3.5Z";
const VIDEO = "M3 6.5h12v11H3ZM15 10.5l6-3.5v10l-6-3.5";
const CLOCK = "M12 3a9 9 0 1 0 0 18a9 9 0 1 0 0-18M12 7.5V12l3 2";

const STATUSES = { sending: "Sending\u2026", sent: "Sent", delivered: "Delivered", read: "Read" };
const FAILED = "Failed \u2013 tap to retry";

const DISC_COLORS = ["blue", "green", "orange", "purple", "pink", "teal", "indigo", "red"];

export class ChatDualRows {
    #configuration;
    #rows;
    #actions;
    #player = new ChatVoicePlayer();

    /**
     * `rows` are the ChatRows with which it shares the drawing of texts and pictures. `actions` are `{ resend, cancel, react, jump }`:
     * for the id of a message or file that failed, for that of a file on its way, for an id and an emoji, and
     * for the id of what a reply answers. `canReact()` is
     * asked each time an item changes, and a row is told with `showReactions()` when the answer is another one.
     */
    constructor(configuration, rows, actions) {
        this.#configuration = configuration;
        this.#rows = rows;
        this.#actions = configuration.readOnly ? {} : actions; // a conversation that is only shown has nobody to do it
    }

    /** Stops a voice message whose row is no longer in `list`, or any without one. */
    quiet(list) {
        if (list) this.#player.keepWithin(list);
        else this.#player.stop();
    }

    row(item) {
        return KINDS[item.type]?.build(this, item) ?? { ...nothing(), place() {} };
    }

    // Reactions are shown only where the user can react, as on Apple. A deleted message has none.
    #reactionsOf(item) {
        const { deleted, reactions = [] } = item.message ?? item.file ?? item;
        return deleted !== true && this.#actions.canReact?.() ? reactions : [];
    }

    isDrawn(item, field) {
        if (field === "fileName" && item.file?.kind === "voice") return false; // its row has no name
        return KINDS[item.type]?.fields.includes(field) === true;
    }

    message(first) {
        const { node: text, update: draw } = this.#rows.streamed();
        const gone = make("span", "cv-deleted", "Message deleted");
        const quote = make("div", "cv-quote-room"); // empty in most messages
        const box = make("div", "cv-bubble", quote, text);
        this.#rows.tint(box, first.message.role);
        const { node, place: placeSides, react, ...held } = this.#sides(box, "message");
        // Filled each on its own: the button of one that has failed stays when the time goes to a message after it.
        const [clock, delivery] = [make("span", "cv-under-part"), make("span", "cv-under-part")];
        const under = make("div", "cv-under", clock, delivery);
        node.append(under);
        let message;
        let place = {};
        const showUnder = () => {
            const { id, status, editedAt } = message;
            const time = place.isLastInRun ? [place.clock, editedAt === undefined ? undefined : "(edited)"].filter(Boolean).join(" \u00B7 ") : "";
            // One that has failed says so in the middle of a run as well: nobody would know otherwise.
            const isShown = place.isOwn && this.#configuration.showDeliveryStatus && (place.isLastInRun || status === "failed");
            fill(clock, [time], () => (time === "" ? [] : [prose("span", "", time)]));
            fill(delivery, [isShown ? status : undefined, id], () => (isShown && status !== undefined ? [this.#status(status, id)] : []));
            under.hidden = clock.hidden && delivery.hidden;
        };
        const update = (item) => {
            ({ message } = item);
            const content = message.deleted === true ? gone : text;
            const reply = content === text ? message.replyTo : undefined;
            if (content === text) draw(item);
            // The same button when only the id of the original is another one, or the keyboard would lose it.
            const jump = () => this.#actions.jump(message.replyTo.itemID);
            fill(quote, [reply?.senderName, reply?.excerpt], () => (reply ? [replyQuote(reply, jump)] : []));
            if (content.parentNode !== box) box.replaceChildren(quote, content);
            react(item);
            showUnder();
        };
        update(first);
        return {
            ...held,
            node,
            update,
            place(next) {
                place = next;
                placeSides(next);
                showUnder();
            },
            part: () => text,
            open() {},
        };
    }

    picture(first) {
        const { node: frame, update: draw } = this.#rows.framed(first);
        const box = make("div", "cv-photo", frame);
        this.#rows.tint(box, "local");
        const caption = this.#caption(box);
        const update = (item) => {
            draw(item);
            caption.update(item.caption);
            box.classList.toggle("cv-bubble", caption.isShown); // a picture alone has no box around it
            sides.react(item);
        };
        const sides = this.#sides(box, "photo");
        update(first);
        return { ...sides, update, part: () => caption.node, open() {} };
    }

    file(first) {
        const { resend: retry, cancel } = this.#actions;
        const card = new ChatFileCard(first.file, { player: this.#player, link: (...given) => this.#rows.link(...given), retry, cancel });
        const box = make("div", "cv-bubble cv-file-bubble", card.node);
        this.#rows.tint(box, "local");
        const caption = this.#caption(box);
        const update = (item) => {
            card.update(item.file);
            caption.update(item.file.caption);
            sides.react(item);
        };
        const sides = this.#sides(box, "file");
        update(first);
        return { ...sides, update, part: (field) => (field === "fileName" ? card.name : caption.node), open() {} };
    }

    // The text that was sent with a picture or a file, at the end of its box while there is one.
    #caption(box) {
        const { node, update } = this.#rows.markdown();
        node.classList.add("cv-sent-caption");
        let shown = "";
        return {
            node,
            get isShown() { return shown !== ""; },
            update(text = "") {
                if (text === shown) return;
                shown = text;
                update(text);
                if (text === "") node.remove();
                else box.append(node);
            },
        };
    }

    #status(status, id) {
        if (status !== "failed") return make("span", `cv-delivery-${status}`, STATUSES[status]);
        const { resend } = this.#actions;
        if (!resend) return make("span", "cv-failed", "Failed");
        const button = make("button", "cv-failed", icon("M12 3a9 9 0 1 0 0 18a9 9 0 1 0 0-18M12 7.5v5.5M12 16v.5"), FAILED);
        button.type = "button";
        button.addEventListener("click", () => resend(id));
        return button;
    }

    // Something that somebody has sent, on their side. Around the content is a box with the reactions, for the menu too.
    #sides(content, kind) {
        let item;
        const badge = new ChatReactionBadge((emoji) => this.#actions.react(itemID(item), emoji));
        const box = make("div", `cv-held cv-held-${kind}`, badge.node, content);
        const showReactions = () => badge.show(this.#reactionsOf(item));
        const name = make("div", "cv-sender");
        const room = make("div", "cv-avatar-room");
        const { node, place: placeDay } = withDay(name, make("div", "cv-side", room, box));
        node.classList.add("cv-sent");
        node.setAttribute("role", "group");
        return {
            node,
            box,
            showReactions,
            react(next) {
                item = next;
                showReactions();
            },
            place: (place) => {
                const { isOwn, sender, avatar, hasAvatar } = place;
                placeDay(place);
                node.classList.toggle("cv-own", isOwn);
                node.classList.toggle("cv-has-avatars", avatar !== undefined);
                // The side and the color say it to those who see them.
                const label = isOwn ? this.#configuration.roles.local.label || "You" : sender;
                if (label === "") node.removeAttribute("aria-label");
                else node.setAttribute("aria-label", label);
                fill(name, [place.name], () => (place.name === undefined ? [] : [prose("span", "", place.name)]));
                fill(room, [avatar, hasAvatar, sender], () => (hasAvatar ? [this.#avatar(avatar, sender)] : []), avatar !== undefined);
            },
        };
    }

    // The initials, and over them the picture once it is there.
    #avatar(address, name) {
        const disc = make("div", "cv-avatar", initials(name));
        disc.setAttribute("aria-hidden", "true");
        disc.style.setProperty("--cv-i-tint", `var(--cv-i-${discColor(name)})`);
        const url = safeURL(address);
        // To load it tells its server that the reader is here. Nobody would click on so small a thing, so it does not follow
        // the rule for the pictures in a message: it is loaded unless `remoteAvatars` is "never".
        if (allowsImage(url) && (!isRemoteImage(url) || this.#configuration.remoteAvatars === "automatic")) {
            const picture = make("img", "");
            picture.alt = "";
            picture.decoding = "async";
            picture.referrerPolicy = "no-referrer";
            picture.addEventListener("error", () => picture.remove());
            picture.src = new URL(url).href;
            disc.append(picture);
        }
        return disc;
    }
}

// As in ChatRows.js. Thoughts and tool calls are no part of a conversation between people, as on Apple.
const KINDS = {
    message: { build: (rows, item) => rows.message(item), fields: ["body"] },
    image: { build: (rows, item) => rows.picture(item), fields: ["body"] },
    file: { build: (rows, item) => rows.file(item), fields: ["fileName", "body"] },
    system: { build: (_, item) => line(item, ({ text }) => text), fields: ["caption"] },
    error: { build: (_, item) => line(item, ({ text }) => text, () => WARNING, () => true), fields: ["caption"] },
    sessionEvent: { build: (_, item) => line(item, ({ sessionEvent }) => sessionEventCaption(sessionEvent), () => CLOCK), fields: ["caption"] },
    memberEvent: { build: (_, item) => line(item, ({ memberEvent }) => isolated(memberEventParts(memberEvent)), () => PEOPLE), fields: ["caption"] },
    callEvent: {
        build: (_, item) => line(item, ({ callEvent }) => callEventCaption(callEvent), ({ callEvent }) => (callEvent.isVideo ? VIDEO : PHONE),
            ({ callEvent }) => callEvent.kind !== "completed"),
        fields: ["caption"],
    },
};

/** A line in the middle. `iconOf` and `isBad` are asked for the item each time it is another one. */
function line(first, textOf, iconOf, isBad = () => false) {
    let shown;
    const holder = make("div", "");
    const update = (item) => {
        const path = iconOf?.(item);
        shown = caption(textOf(item), isBad(item) ? "cv-error" : "", ...(path ? [icon(path)] : []));
        shown.node.classList.add("cv-line");
        holder.replaceChildren(shown.node);
    };
    update(first);
    return { ...withDay(holder), update, part: () => shown.part(), open() {} };
}

// The names in a text each in an element of its own, which a character in them cannot turn the words after it around in,
// and which leaves them out when the direction of the line is found. The text is the same, for the find.
function isolated(parts) {
    return make("span", "", ...parts.map((part) => (typeof part === "string" ? part : make("bdi", "", part.name))));
}

// A row under the line of a new day, if one begins with it.
function withDay(...content) {
    const day = make("div", "cv-day");
    const node = make("div", "cv-row", day, ...content);
    return {
        node,
        place({ day: text, isFirstInRun }) {
            node.classList.toggle("cv-run", isFirstInRun);
            fill(day, [text], () => (text === undefined ? [] : [prose("span", "", text)]));
        },
    };
}

const filled = new WeakMap();

// Fills a node when its key is another one than the last time. An empty one takes no room, unless `isShown`.
function fill(node, key, content, isShown) {
    const text = JSON.stringify(key);
    if (filled.get(node) === text) return;
    filled.set(node, text);
    node.replaceChildren(...content());
    node.hidden = !(isShown ?? node.childNodes.length > 0);
}

function initials(name) {
    const letters = name.split(" ").filter(Boolean).slice(0, 2).map((word) => firstCharacters(word, 1)).join("");
    return letters === "" ? "?" : letters.toUpperCase();
}

// The color of a name is the same as on the other platforms: a hash with the 64 bits of an Int in Swift.
function discColor(name) {
    let hash = 5381n;
    for (const byte of new TextEncoder().encode(name)) hash = BigInt.asIntN(64, hash * 33n + BigInt(byte));
    return DISC_COLORS[Number((hash < 0n ? -hash : hash) % 8n)];
}
