// A whole chat in the page of chat-page.mjs: the plan, the transcript, the card of a permission, the composer with its commands,
// the status line and the find bar on one store.

import { openTranscript, settled } from "./chat-page.mjs";
import { ChatComposerView } from "../src/view/ChatComposerView.js";
import { ChatFindBar } from "../src/view/ChatFindBar.js";
import { ChatPermissionCard } from "../src/view/ChatPermissionCard.js";
import { ChatPlanPanel } from "../src/view/ChatPlanPanel.js";
import { ChatStatusBar } from "../src/view/ChatStatusBar.js";

/** Takes the options of `openTranscript`, and `isEnabled`. */
export async function openChat({ isEnabled = true, items = [], participants, ...options } = {}) {
    const chat = await openTranscript(options);
    const { root, store, view, ctx } = chat;
    const { configuration } = store;
    ctx.enabled.isEnabled = isEnabled;
    const permission = new ChatPermissionCard(store, view, () => chat.composer?.expectFocus());
    root.append(new ChatPlanPanel(store).node, view.node, permission.node);
    if (!configuration.readOnly) {
        chat.composer = new ChatComposerView(store, ctx);
        view.onReply = (id) => chat.composer.reply(id);
        view.onEdit = (id) => chat.composer.edit(id);
        root.append(chat.composer.commandMenu, chat.composer.node);
        root.addEventListener("keydown", (event) => chat.composer.handleKey(event));
    }
    if (configuration.showFindBar) {
        chat.findBar = new ChatFindBar(store.find, { node: root, transcript: view.scroller, isDisabled: () => !ctx.enabled.isEnabled });
        root.insertBefore(chat.findBar.node, root.children[0]);
        ctx.enabled.subscribe(() => chat.findBar.refresh());
    }
    chat.statusBar = new ChatStatusBar(store, ctx, () => chat.composer?.takeFocus());
    root.append(chat.statusBar.node);

    chat.permission = permission.node;
    chat.one = (name, node) => chat.all(name, node)[0];
    for (const name of ["field", "send", "stop", "banner", "copy", "attach"]) chat[name] = chat.one(`.cv-${name}`);
    chat.type = (text) => {
        chat.field.value = text;
        chat.field.fire("input");
    };
    /** Whether the key was taken: it does nothing else then. */
    chat.press = (key, { on = chat.field, ...more } = {}) => on.fire("keydown", { key, ...more }).defaultPrevented;
    /** Events of the transport, and what follows from them a moment later. */
    chat.emit = async (...events) => {
        chat.route(...events);
        await settled();
    };
    chat.prompts = () => chat.transport.commands.filter((command) => command.startsWith("prompt"));
    /** The chat leaves the page. */
    chat.leave = () => {
        chat.statusBar.close();
        chat.findBar?.close();
        view.removed();
        store.channels.stop();
        root.remove();
    };
    /** And comes back. */
    chat.comeBack = async () => {
        document.body.append(root);
        view.placed();
        store.channels.start();
        await settled();
    };
    if (participants) store.state.set({ participants });
    for (const item of items) store.state.append(item);
    await settled();
    return chat;
}
