// A conversation with an agent or with people, as an element of a page. The counterpart of the SwiftUI and Compose ChatView, and
// the one module that a page imports, beside those of the transports that need a network.
//
//     const content = new ChatContent({ config: { protocol: "local" } });
//     const chat = new ChatView(chatConfiguration({ input: { placeholder: "Ask anything" } }), { contentSource: content });
//     document.body.append(chat.node);
//
// THE SESSION with the transport begins when the node is in the page and ends when it is taken out. A page that is only hidden
// keeps it. A node that comes back goes on with its conversation, in a new session.
//
// `config` NAMES A SERVER AND CAN HOLD A KEY, so only the page itself may give it. A page that shows documents of others must
// not let them reach the content source of a chat.
//
// The page links the stylesheets: richtext.css, diffview.css and chatview.css.

import { chatConfiguration as readConfiguration } from "./ChatConfiguration.js";
import { ChatEnabled } from "./ChatEnabled.js";
import { ChatSizeClass } from "./ChatSizeClass.js";
import { ChatStore } from "./ChatStore.js";
import { ChatComposerView } from "./view/ChatComposerView.js";
import { ChatFindBar } from "./view/ChatFindBar.js";
import { ChatPermissionCard } from "./view/ChatPermissionCard.js";
import { ChatPlanPanel } from "./view/ChatPlanPanel.js";
import { ChatStatusBar } from "./view/ChatStatusBar.js";
import { ChatTranscriptView } from "./view/ChatTranscriptView.js";

export { ChatContent } from "./ChatContent.js";
export { ChatTransport } from "./ChatTransport.js";
export { registerTransport } from "./ChatTransportRegistry.js";

/** Logs to the console of the browser, for a host without a logger of its own. */
export class ConsoleChatLogger {
    log(message, level) {
        const method = { error: "error", warning: "warn", info: "info" }[level] ?? "debug";
        console[method](message);
    }
}

/** The settings of a chat, from an object as ChatConfiguration.js describes it. What is left out has its default. */
export function chatConfiguration(properties, logger = new ConsoleChatLogger()) {
    return readConfiguration(properties ?? {}, logger);
}

// The functions of a content source, by the name of what they give (ChatChannels.js).
const OBSERVERS = {
    config: "observeChatConfig", content: "observeChatContent", append: "observeChatAppend", lead: "observeChatLead", search: "observeChatSearch",
};
const STYLES = "view.styles";
const STYLES_COME = 3000; // milliseconds that a stylesheet has, which the page may link later than it makes the chat

export class ChatView {
    /** The element to put into the page. It is as tall as the page makes it: the transcript scrolls in it. */
    node;
    #store;
    #logger;
    #source;
    #enabled = new ChatEnabled();
    #sizeClass;
    #transcript;
    #findBar;
    #statusBar;
    #isRunning = false;
    #observations = []; // the functions that end them
    #tellActive = () => this.#store.people.setActive(document.visibilityState !== "hidden");

    /**
     * `configuration` is what `chatConfiguration` returns. A host that saves the conversation adds `emitsEntryEvents: true`, and
     * one that can attach files `attachEnabled: true`. Each member of the host may be left out:
     *
     *   logger         log(message, level), the level one of "error", "warning", "info", "debug", "verbose"
     *   contentSource  what the chat shows and is connected to: a ChatContent, or an object with some of its `observe` functions
     *   hostEvents     called with each event of ChatHostEvents.js, { event, json? }
     *   allowsLink     whether an address may be opened: called with it, and only true allows it
     *   remoteImageRule  the answer for single pictures from the web, in the place of the configuration's `remoteImages`:
     *                  called with the address, it returns "automatic", "on-click" or "never", or nothing to leave the
     *                  picture to the setting. Avatars do not ask it
     */
    constructor(configuration = chatConfiguration(), host = {}) {
        if (!configuration?.surfaces?.toolCalls) throw new TypeError("ChatView: the configuration has to come from chatConfiguration()");
        const { logger, contentSource, hostEvents, allowsLink, remoteImageRule } = readHost(host);
        this.#logger = logger;
        this.#source = contentSource;
        this.#store = new ChatStore({ configuration, logger, onHostEvent: hostEvents });
        this.node = makeNode(() => this.#placed(), () => this.#removed());
        this.#sizeClass = new ChatSizeClass(this.node);
        this.#build({ logger, allowsLink, remoteImageRule, enabled: this.#enabled, sizeClass: this.#sizeClass });
    }

    /** Whether the chat can be used. Without it one can still scroll and select. */
    get isEnabled() {
        return this.#enabled.isEnabled;
    }

    set isEnabled(value) {
        this.#enabled.isEnabled = value;
    }

    /** "compact" for the look of an iPhone, "regular" for that of a Mac, or undefined to follow the screen. */
    get sizeClass() {
        return this.#sizeClass.sizeClass;
    }

    set sizeClass(value) {
        this.#sizeClass.sizeClass = value;
    }

    #build(ctx) {
        const store = this.#store;
        const { configuration } = store;
        const root = this.#enabled.node;
        this.node.append(root);
        const transcript = new ChatTranscriptView(store, ctx);
        this.#transcript = transcript;
        // Before the composer, which looks at where the keyboard is when a request is gone.
        let composer;
        const permission = new ChatPermissionCard(store, transcript, () => composer?.expectFocus());
        root.append(new ChatPlanPanel(store).node, transcript.node, permission.node);
        if (!configuration.readOnly) {
            composer = new ChatComposerView(store, ctx);
            transcript.onReply = (id) => composer.reply(id);
            transcript.onEdit = (id) => composer.edit(id);
            root.append(composer.commandMenu, composer.node);
            this.node.addEventListener("keydown", (event) => composer.handleKey(event));
        }
        if (configuration.showFindBar) {
            const findBar = new ChatFindBar(store.find, {
                node: this.node, transcript: transcript.scroller, isDisabled: () => !this.isEnabled,
            });
            this.#findBar = findBar;
            root.insertBefore(findBar.node, root.children[0]);
            this.#enabled.subscribe(() => findBar.refresh());
        }
        this.#statusBar = new ChatStatusBar(store, ctx, () => composer?.takeFocus());
        root.append(this.#statusBar.node);
    }

    // MARK: - In the page and out of it

    // Also when it was only moved to another place.
    #placed() {
        this.#sizeClass.start();
        this.#transcript.placed();
        // After the script of the page has run to its end, with what it gives the content source.
        queueMicrotask(() => {
            if (this.#isRunning || !this.node.isConnected) return;
            this.#isRunning = true;
            document.addEventListener("visibilitychange", this.#tellActive);
            this.#tellActive();
            // Before the content source is asked, which can take the chat out of the page again.
            this.#store.scheduler.schedule(STYLES, STYLES_COME, () => warnWithoutStyles(this.node, this.#logger));
            this.#observe();
        });
    }

    // At once: a page that closes the chat may drop its handlers next, and it is told of an unfinished answer here.
    #removed() {
        this.#sizeClass.stop();
        this.#statusBar.close();
        this.#findBar?.close();
        this.#transcript.removed();
        if (!this.#isRunning) return;
        this.#isRunning = false;
        document.removeEventListener("visibilitychange", this.#tellActive);
        this.#store.scheduler.cancel(STYLES);
        for (const end of this.#observations) this.#carefully(end);
        this.#observations = [];
        this.#store.channels.stop();
    }

    // The values of the start go to the store together, as it wants them in an order of its own. Of several the last one counts,
    // but each item to append is one more.
    #observe() {
        const { channels } = this.#store;
        const first = {};
        const appended = [];
        let hasStarted = false;
        const observations = [];
        this.#observations = observations;
        for (const [name, observer] of Object.entries(OBSERVERS)) {
            if (this.#observations !== observations) break; // a content source has taken the chat out of the page
            let isOver = false;
            const handler = (value) => {
                if (isOver) return;
                if (hasStarted) channels.receive(name, value);
                else if (name === "append" && name in first) appended.push(value);
                else first[name] = value;
            };
            const end = this.#carefully(() => this.#source[observer]?.(handler));
            // Once: the chat can leave while it is still asking, and then ends what it has from two places.
            observations.push(() => {
                if (isOver) return;
                isOver = true;
                end?.();
            });
        }
        hasStarted = true;
        if (this.#observations !== observations) { // a content source has taken the chat out of the page
            for (const end of observations) this.#carefully(end);
            return;
        }
        channels.start(first);
        // A host that is told of the first one may take the chat out.
        for (const value of appended) if (this.#observations === observations) channels.receive("append", value);
    }

    // The content source is the host's. What fails there must not stop the rest. The message of the error can quote a config.
    #carefully(action) {
        try {
            return action();
        } catch (error) {
            this.#logger.log(`Chat: the content source failed (${error?.name ?? typeof error})`, "error");
            return undefined;
        }
    }
}

// The members of the host, each with its default. null is as left out. One of another kind is refused now: it would fail only at
// the first event, link or log, and far from the line that gave it.
function readHost(host) {
    const { logger, contentSource, hostEvents, allowsLink, remoteImageRule } = host ?? {};
    const refuse = (text) => { throw new TypeError(`ChatView: ${text}`); };
    if (logger != null && typeof logger.log !== "function") refuse("the logger of the host needs a function log(message, level)");
    if (contentSource != null && typeof contentSource !== "object") refuse("contentSource is a ChatContent, or an object with observe functions");
    if (hostEvents != null && typeof hostEvents !== "function") refuse("hostEvents is a function, which gets each event");
    if (allowsLink != null && typeof allowsLink !== "function") refuse("allowsLink is a function, which gets an address");
    if (remoteImageRule != null && typeof remoteImageRule !== "function") refuse("remoteImageRule is a function, which gets the address of a picture");
    return {
        logger: logger ?? new ConsoleChatLogger(), contentSource: contentSource ?? {}, hostEvents: hostEvents ?? undefined, allowsLink: allowsLink ?? undefined,
        remoteImageRule: remoteImageRule ?? undefined,
    };
}

// MARK: - The element

// The browser tells an element of its own kind, and no other, when it comes into the page and when it leaves. Moved to another
// place in one step it is told both, and is in the page both times. It is defined once, also with two copies of this module in
// a page, so these two names stay as they are.
const TAG = "chat-view";

function makeNode(placed, removed) {
    if (typeof customElements !== "undefined" && !customElements.get(TAG)) {
        customElements.define(TAG, class extends HTMLElement {
            connectedCallback() { this.chatPlaced?.(); }
            disconnectedCallback() { if (!this.isConnected) this.chatRemoved?.(); }
        });
    }
    const node = document.createElement(TAG);
    node.className = "cv-view";
    node.chatPlaced = placed;
    node.chatRemoved = removed;
    return node;
}

let hasWarned = false;

// Without it the chat is a heap of texts and buttons, and nothing says why.
function warnWithoutStyles(node, logger) {
    if (hasWarned || globalThis.getComputedStyle?.(node).getPropertyValue?.("--cv-i-font-size") !== "") return;
    hasWarned = true;
    logger.log("Chat: chatview.css is not in the page. Link richtext.css, diffview.css and chatview.css (README.md of web/chatview shows how)",
        "warning");
}
