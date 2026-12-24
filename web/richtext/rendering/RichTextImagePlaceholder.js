// What an image's placeholder says before its pixels show, the same on every renderer: the alt text while loading
// or after a failure, and for a remote image held by RichTextRemoteImages, the alt text over a line naming the host
// a click would contact.
// A port of Sources/RichText/Rendering/RichTextImagePlaceholder.swift (Kotlin: RichTextRemoteImages.kt).
//
// The host is the one the browser would contact, from its URL parser: lower case, without the port or the user
// information, and a host outside ASCII in its ASCII form ("xn--..."), so a look-alike such as a Cyrillic "a" in
// "apple.com" cannot pass for the real domain. (Swift and Kotlin show such a host as percent escapes instead.) A
// URL the parser refuses, such as a host with an escaped "/", names no host; the browser would not load it either.

/** Why an image that is not loaded is not being fetched (see RichTextRemoteImages). */
export const RichTextImageHold = Object.freeze({
    /** Not held: loading, failed, or about to load. */
    none: "none",
    /** A remote image under on-click: fetched when the user clicks (taps) its placeholder. */
    awaitingClick: "awaitingClick",
    /** A remote image under never. */
    off: "off",
});

/** The host a held image would be fetched from, or null when `url` (a string or a URL) names none. */
export function imageHost(url) {
    if (url === null || url === undefined) {
        return null;
    }
    let parsed;
    try {
        parsed = url instanceof URL ? url : new URL(String(url));
    } catch {
        return null;
    }
    return parsed.hostname.length > 0 ? parsed.hostname : null;
}

/**
 * The placeholder's text. `url` is the image URL (a string, a URL or null), `failed` whether loading it failed,
 * `hold` a RichTextImageHold, and `action` the verb of the click that loads a held image ("Click", "Tap").
 */
export function imagePlaceholderLabel(alt, url, failed, hold, action) {
    const text = typeof alt === "string" ? alt : "";
    const host = imageHost(url) ?? "the web";
    switch (hold) {
        case RichTextImageHold.awaitingClick:
            return `${text.length === 0 ? "Image" : text}\n${action} to load from ${host}`;
        case RichTextImageHold.off:
            return `${text.length === 0 ? "Image" : text}\nNot loaded from ${host}: remote images are off`;
        default:
            if (failed) {
                return text.length === 0 ? "image unavailable" : `${text} (unavailable)`;
            }
            return text.length === 0 ? "loading image..." : text;
    }
}

export const RichTextImagePlaceholder = Object.freeze({ label: imagePlaceholderLabel, imageHost });
