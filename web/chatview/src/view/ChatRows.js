// The rows of a transcript, one for each item, as ChatView draws them on Apple in single alignment; those of a chat between
// people are made from parts of these (ChatDualRows.js). All text goes in as text nodes. The Markdown of a message is drawn
// by the RichText renderer, with the link policy of the chat (ChatLink.js).
//
// A row is `{ node, update(item), part(field), open() }`. `update` takes another item with the same type and role. `part` is
// the node that shows a text of the item, by the names of ChatSearch.js, and undefined while that is folded, until `open`.
// The row of a tool call is a ChatToolCard, which has more.

import { chatLink } from "../ChatLink.js";
import { isAllDrawn, visibleBlocks } from "../ChatMarkdown.js";
import { createImageMaker, isRemoteImage, parseMarkdown, renderDocument, RichTextRemoteImages } from "../ChatRichText.js";
import { isEmptyDigest, sessionEventLines } from "../ChatText.js";
import { ChatDisclosure } from "./ChatDisclosure.js";
import { BRAIN, icon, make, prose } from "./ChatParts.js";
import { ChatToolCard } from "./ChatToolCard.js";

const PICTURE_WIDTH = 280;
export const WARNING = "M12 3 22 20.5H2ZM12 9.5v5.5M12 17.5v.5";

const REMOTE_IMAGES = {
    automatic: RichTextRemoteImages.automatic,
    "on-click": RichTextRemoteImages.onClick,
    never: RichTextRemoteImages.never,
};

// The tints a role can have; another name is secondary, as on Apple.
const TINTS = ["accent", "primary", "red", "orange", "yellow", "green", "mint", "teal", "blue", "indigo", "purple", "pink", "gray"];

// Only what comes over the web or in the text itself. A file: address can name another computer, and just asking that one
// can tell it who the reader is; it is no remote image to RichText, which would load it at once.
export const safeURL = (url) => (isRemoteImage(url) || /^data:/i.test(url) ? url : "");

export class ChatRows {
    #configuration;
    #ctx;
    #messageImage;
    #picture;

    /**
     * `ctx` is what the parts of a chat share: `{ logger, allowsLink, enabled, sizeClass }` (ChatLink.js, ChatEnabled.js,
     * ChatSizeClass.js), and the host's `remoteImageRule` where it gave one.
     */
    constructor(configuration, ctx) {
        this.#configuration = configuration;
        this.#ctx = { ...ctx, logger: onceLogger(ctx.logger) };
        const mode = configuration.remoteImages;
        // One maker for all rows, so that a picture the reader has loaded stays when its message is drawn again.
        // The host's answer for single pictures, in the names of the configuration. One that is none of the three goes on
        // as it is: the maker then holds the picture for a click, or does not load it under "never".
        const rule = typeof ctx.remoteImageRule === "function" ? ctx.remoteImageRule : null;
        const remoteImageRule = rule === null ? undefined : (address) => {
            const answer = rule(address);
            if (answer === undefined || answer === null) return undefined;
            return Object.hasOwn(REMOTE_IMAGES, answer) ? REMOTE_IMAGES[answer] : answer;
        };
        this.#messageImage = createImageMaker({ remoteImages: REMOTE_IMAGES[mode], remoteImageRule });
        // A picture of its own is sent by the other side, without the user having asked for it: never before a click,
        // unless the host answers for it.
        this.#picture = createImageMaker({ remoteImages: mode === "never" ? RichTextRemoteImages.never : RichTextRemoteImages.onClick, remoteImageRule });
    }

    row(item) {
        return KINDS[item.type]?.build(this, item) ?? nothing();
    }

    /** A box in the color of a role, under its label. `box.className` can have more classes. */
    bubble(role, content) {
        const box = make("div", "cv-bubble", content);
        this.tint(box, role);
        return make("div", "cv-row", ...this.#label(this.#configuration.roles[role].label), box);
    }

    /** Gives a box the color of a role. */
    tint(box, role) {
        const tint = this.#configuration.roles[role].tint.toLowerCase();
        const name = tint === "grey" ? "gray" : tint;
        if (TINTS.includes(name)) box.style.setProperty("--cv-i-tint", `var(--cv-i-${name})`);
    }

    /** Whether a row shows this text of an item (ChatSearch.js). */
    isDrawn(item, field) {
        return KINDS[item.type]?.fields.includes(field) === true;
    }

    #label(label) {
        return this.#configuration.showRoleLabels && label !== "" ? [prose("div", "cv-role", label)] : [];
    }

    message({ message }) {
        const { node, update } = this.streamed();
        update({ message });
        return { node: this.bubble(message.role, node), update, part: () => node, open() {} };
    }

    // Its text is drawn once it is unfolded.
    thought({ message: first }) {
        const { node, update: draw } = this.streamed();
        let message;
        const update = (item) => {
            ({ message } = item);
            disclosure.title = message.isStreaming === true ? "Thinking\u2026" : "Thoughts";
            if (disclosure.isOpen) draw(item);
        };
        const disclosure = new ChatDisclosure(BRAIN, node, this.#configuration.surfaces.thoughts !== "collapsed", () => update({ message }));
        disclosure.node.classList.add("cv-row", "cv-thought");
        update({ message: first });
        return { node: disclosure.node, update, part: () => (disclosure.isOpen ? node : undefined), open: () => disclosure.open() };
    }

    /** The Markdown of a message that may still be arriving: `{ node, update(item) }`. */
    streamed() {
        const text = this.#document();
        let drawn;
        const update = ({ message }) => {
            // Not for a change of something else, which would take the reader's selection away.
            if (drawn?.text === message.text && drawn.isStreaming === message.isStreaming) return;
            drawn = message;
            // Something to see before the first word.
            if (message.text === "" && message.isStreaming === true) text.node.replaceChildren(make("span", "cv-secondary", "\u2026"));
            else text.update(message.text);
        };
        return { node: text.node, update };
    }

    toolCall(item) {
        return new ChatToolCard(item, { surfaces: this.#configuration.surfaces, markdown: () => this.#document({ isAsked: true }) });
    }

    /** Markdown that arrives whole, as a caption: `{ node, update(text) }`. */
    markdown() {
        return this.#document();
    }

    /** A link that opens an address when it is clicked, if the chat may (ChatLink.js). */
    link(address, content) {
        return chatLink(address, this.#ctx, content);
    }

    // A Markdown document whose text can change. With `isAsked`, for what a user may be asked to allow, no character of it is
    // hidden, and `update` returns whether all of the text can be seen (ChatMarkdown.js).
    #document({ isAsked = false } = {}) {
        const node = make("div", "cv-richtext");
        let images = new Map(); // the images of the last drawing, by what they show
        const update = (text) => {
            // An image drawn before is taken over as it is, loaded, loading or failed: a new one would be asked for
            // again with every word that streams in, and one that fails each time.
            const earlier = images;
            images = new Map();
            const makeImage = (image) => {
                const key = `${image.inTableCell}\n${image.url}\n${image.alt}`;
                const frame = earlier.get(key)?.shift() ?? this.#messageImage({ ...image, url: safeURL(image.url) });
                images.set(key, [...(images.get(key) ?? []), frame]);
                return frame;
            };
            const blocks = parseMarkdown(text);
            node.replaceChildren(this.#markdown(isAsked ? visibleBlocks(blocks) : blocks, makeImage));
            return isAsked && isAllDrawn(text, blocks);
        };
        return { node, update };
    }

    #markdown(blocks, makeImage) {
        return renderDocument(blocks, {
            document,
            makeImage,
            makeLink: (url) => {
                const link = chatLink(url.href, this.#ctx);
                link.classList.add("rt-link");
                return link;
            },
        });
    }

    picture(first) {
        const { node: frame, update } = this.framed(first);
        const node = make("div", "cv-row", ...this.#label(this.#configuration.roles[first.role].label), frame);
        return { node, update, part() {}, open() {} };
    }

    /** A picture that somebody has sent, or the box in its place: `{ node, update(item) }`. */
    framed(first) {
        const node = make("div", "cv-richtext"); // for the styles of its box
        let shown;
        const update = ({ image }) => {
            const { url, alt, pixelWidth, pixelHeight } = image;
            // Not for a change of something else, which would ask for a click, or load it, again.
            const key = JSON.stringify([url, alt, pixelWidth, pixelHeight]);
            if (key === shown) return;
            shown = key;
            const picture = this.#picture({ document, url: safeURL(url), alt, inTableCell: false });
            picture.classList.add("cv-picture");
            if (pixelWidth > 0 && pixelHeight > 0) {
                // Its room from the start, so that nothing moves when it is loaded.
                picture.classList.add("cv-picture-sized");
                picture.style.width = `${Math.min(PICTURE_WIDTH, pixelWidth)}px`;
                picture.style.aspectRatio = `${pixelWidth} / ${pixelHeight}`;
            }
            node.replaceChildren(make("div", "rt-document", picture));
        };
        update(first);
        return { node, update };
    }
}

// The row of each type, and the texts of the item that it shows (ChatSearch.js), which are those the find looks through.
const KINDS = {
    message: { build: (rows, item) => rows.message(item), fields: ["body"] },
    image: { build: (rows, item) => rows.picture(item), fields: [] },
    system: { build: (_, { text }) => caption(text), fields: ["caption"] },
    error: { build: (_, { text }) => caption(text, "cv-error", icon(WARNING)), fields: ["caption"] },
    sessionEvent: { build: (_, item) => sessionEvent(item), fields: ["caption"] },
    toolCall: { build: (rows, item) => rows.toolCall(item), fields: ["title", "body", "input", "output"] },
    thought: { build: (rows, item) => rows.thought(item), fields: ["body"] },
    // The other types are between people, and drawn in dual alignment only, as on Apple.
};

/** A line in the middle, for what nobody has said, after an icon if there is one. */
export function caption(first, className = "", ...before) {
    const shown = prose("span", "", first);
    const node = make("div", `cv-row cv-caption ${className}`.trim(), ...before, shown);
    return { node, update({ text }) { shown.replaceChildren(document.createTextNode(text)); }, part: () => shown, open() {} };
}

function sessionEvent(first) {
    const node = make("div", "cv-row");
    let shown;
    const update = ({ sessionEvent: event }) => {
        const { headline, timestamp } = sessionEventLines(event);
        shown = prose("div", "", headline);
        const lines = make("div", "cv-event", shown, ...(timestamp === null ? [] : [make("div", "cv-time", timestamp)]));
        const rule = make("div", "cv-caption cv-rule", lines);
        const hasDigest = event.digest !== undefined && !isEmptyDigest(event.digest);
        node.replaceChildren(hasDigest ? new ChatDisclosure(rule, digestSections(event.digest), false).node : rule);
    };
    update(first);
    return { node, update, part: () => shown, open() {} };
}

// What the agent has in place of the messages it no longer knows. In sections, as a reader looks for what is missing: what
// was settled and what was not must not run together.
function digestSections({ unresolvedIntent, establishedFacts, decisions, openThreads, userPreferences }) {
    const sections = [["Working on", unresolvedIntent ? [unresolvedIntent] : []], ["Established", establishedFacts], ["Decisions", decisions],
        ["Open threads", openThreads], ["Preferences", userPreferences]];
    return make("div", "cv-digest", ...sections.filter(([, entries]) => entries.length > 0).map(([title, entries]) => (
        make("section", "", make("div", "cv-digest-title", title), make("ul", "", ...entries.map((entry) => prose("li", "", entry)))))));
}

/** The row of an item that is not drawn. */
export function nothing() {
    const node = make("div", "cv-row");
    node.hidden = true;
    return { node, update() {}, part() {}, open() {} };
}

// Says each thing once: a link that the host fails to judge, in a message that streams would be reported with every word that follows it.
function onceLogger(logger) {
    const said = new Set();
    return {
        log(message, level) {
            if (said.has(message)) return;
            said.add(message);
            logger.log(message, level);
        },
    };
}
