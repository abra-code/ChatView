// The links of a chat. Their addresses come from a model or from other people, so an address opens only when its scheme is one
// of RichText's (RichTextURLPolicy.js) and the host has nothing against it. One that does not open is shown all the same.

import { make } from "./view/ChatParts.js";

const SCHEMES = ["http:", "https:", "mailto:", "tel:"];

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
    return link;
}

function opened(address, allowsLink, logger) {
    const url = parsed(address);
    if (!url || !SCHEMES.includes(url.protocol)) return null;
    try {
        return allowsLink === undefined || allowsLink === null || allowsLink(url.href) === true ? url : null;
    } catch (error) {
        logger?.log(`Chat: allowsLink of the host failed (${error?.name}), so the link does not open`, "warning");
        return null;
    }
}

function parsed(address) {
    try {
        return new URL(address);
    } catch {
        return null;
    }
}
