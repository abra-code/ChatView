// The links of a chat. Their addresses come from a model or from other people, so an address opens only when its scheme is one
// of RichText's (RichTextURLPolicy.js) and the host has nothing against it. One that does not open is shown all the same.

import { allowedLink } from "./ChatRichText.js";
import { make } from "./view/ChatParts.js";

/**
 * A link to `address` with this content. The host is asked once, now: `allowsLink(address)` has to return true. Without it
 * every address with one of the schemes opens. In a chat that is disabled (ChatEnabled.js) no link opens.
 */
export function chatLink(address, { allowsLink, enabled, logger }, ...content) {
    const link = make("a", "cv-link", ...content);
    const url = opened(address, allowsLink, logger);
    if (!url) return link;
    link.href = url.href;
    if (url.protocol.startsWith("http")) {
        link.target = "_blank"; // the conversation would be gone otherwise
        link.rel = "noopener noreferrer";
    }
    for (const type of ["click", "auxclick"]) { // the second is the middle button
        link.addEventListener(type, (event) => { if (enabled?.isEnabled === false) event.preventDefault(); });
    }
    if (enabled?.isEnabled === false) link.tabIndex = -1;
    return link;
}

/** The links in `node` are in the order of Tab only while the chat is enabled, as its buttons are. */
export function setLinksInTabs(node, isEnabled) {
    for (const link of node.querySelectorAll(".cv-link[href]")) {
        if (isEnabled) link.removeAttribute("tabindex");
        else link.tabIndex = -1;
    }
}

function opened(address, allowsLink, logger) {
    const url = allowedLink(address);
    if (!url) return null;
    try {
        return allowsLink === undefined || allowsLink === null || allowsLink(url.href) === true ? url : null;
    } catch (error) {
        logger?.log(`Chat: allowsLink of the host failed (${error?.name}), so the link does not open`, "warning");
        return null;
    }
}
