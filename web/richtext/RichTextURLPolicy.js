// URL allow-lists applied where a URL from the document would become something that acts: a link the user can
// follow, an image the page loads. Port of Sources/RichText/RichTextURLPolicy.swift. The document model keeps
// the raw URL strings; the policy is applied only here, at the rendering boundary.
//
// Only absolute URLs with an allow-listed scheme pass. A relative or scheme-less string is refused (a caller that
// knows where the document is resolves it first). Schemes compare without case, so "JavaScript:" is refused
// like "javascript:".
//
// The checks parse with the WHATWG URL parser, the one a browser uses when it follows the link or loads the image,
// so the scheme checked is the scheme the browser acts on (the parser drops tabs and line breaks anywhere in the
// string, so "java\tscript:" is "javascript:" to it, and refused here too). Callers use the href of the returned URL,
// never the raw string.

/** When the remote images (http, https) of a document are fetched: on render, after a click, or never. */
export const RichTextRemoteImages = Object.freeze({
    automatic: "automatic",
    onClick: "onClick",
    never: "never",
});

/** Link targets: navigation-only schemes. javascript:, data:, file: and anything unknown are refused. */
export const allowedLinkSchemes = Object.freeze(["http", "https", "mailto", "tel"]);

/** Image sources: remote schemes, data: (the bytes are in the document) and local file: images. */
export const allowedImageSchemes = Object.freeze(["http", "https", "data", "file"]);

// The parsed URL, or null for a string the URL parser refuses (a relative one among them: no base is given).
function parseAbsolute(string) {
    if (typeof string !== "string" || string.length === 0) {
        return null;
    }
    try {
        return new URL(string);
    } catch {
        return null;
    }
}

// The scheme without its ":" and in lower case (the URL parser already lowers it).
function schemeOf(url) {
    return url.protocol.slice(0, -1).toLowerCase();
}

/** The URL of a link target, or null if its scheme is not allow-listed or it is not absolute. */
export function allowedLink(string) {
    const url = parseAbsolute(string);
    if (url === null || !allowedLinkSchemes.includes(schemeOf(url))) {
        return null;
    }
    return url;
}

/** Whether an image URL may be loaded: an allow-listed scheme (http, https, data, file), absolute. */
export function allowsImage(string) {
    const url = parseAbsolute(string);
    return url !== null && allowedImageSchemes.includes(schemeOf(url));
}

/**
 * Whether loading an image URL fetches it from elsewhere, which RichTextRemoteImages governs: every allowed
 * scheme but data: (the bytes are in the document) and file: (read locally). Defined by exclusion, so a scheme
 * added to allowedImageSchemes later is held by default.
 */
export function isRemoteImage(string) {
    if (!allowsImage(string)) {
        return false;
    }
    const scheme = schemeOf(new URL(string));
    return scheme !== "data" && scheme !== "file";
}

/** Whether an image URL (a string or a URL) names a file (file:), which the localImages of an image maker governs. */
export function isLocalImage(url) {
    const parsed = parseAbsolute(url instanceof URL ? url.href : url);
    return parsed !== null && schemeOf(parsed) === "file";
}

export const RichTextURLPolicy = Object.freeze({
    allowedLinkSchemes,
    allowedImageSchemes,
    allowedLink,
    allowsImage,
    isRemoteImage,
    isLocalImage,
});
