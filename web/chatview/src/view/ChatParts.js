// What the views of a chat are put together from.

/** An element with these classes. Text goes in as text nodes. */
export function make(tag, className, ...content) {
    const node = document.createElement(tag);
    node.className = className;
    node.append(...content.map((part) => (typeof part === "string" ? document.createTextNode(part) : part)));
    return node;
}

/**
 * An element with a text that somebody else has written. It runs in the direction of its first letter that has one, as a
 * Text does in SwiftUI, and begins at the same edge as everything else (chatview.css).
 */
export function prose(tag, className, text) {
    const node = make(tag, className, text);
    node.dir = "auto";
    return node;
}

/** An element with code or a path, which run from left to right in every language. */
export function code(tag, className, text) {
    const node = make(tag, className, text);
    node.dir = "ltr";
    return node;
}

/**
 * An icon of 24 by 24 drawn with these lines, in the color and size of the text around it. It has its size without the
 * stylesheet, which comes later than the first rows: it would be as wide as the page until then.
 */
export function icon(path) {
    const node = document.createElementNS("http://www.w3.org/2000/svg", "svg");
    const line = document.createElementNS("http://www.w3.org/2000/svg", "path");
    for (const [name, value] of Object.entries({ viewBox: "0 0 24 24", width: "1em", height: "1em", class: "cv-icon", "aria-hidden": "true" })) {
        node.setAttribute(name, value);
    }
    line.setAttribute("d", path);
    node.append(line);
    return node;
}

export const BRAIN = "M12 5a3.5 3.5 0 0 0-6 1a3.5 3.5 0 0 0-2 6a3.5 3.5 0 0 0 3 6a3 3 0 0 0 5 1ZM12 5a3.5 3.5 0 0 1 6 1a3.5 3.5 0 0 1 2 6"
    + "a3.5 3.5 0 0 1-3 6a3 3 0 0 1-5 1";

const STATUSES = {
    pending: ["Waiting", "M12 2a10 10 0 1 0 0 20a10 10 0 1 0 0-20M12 6v6H7.5"],
    completed: ["Done", "M7.5 12.5l3 3.5 6-8"],
    failed: ["Failed", "M8 8l8 8M16 8l-8 8"],
};

/** How far something is, as a sign with a name: "pending", "in_progress", "completed" or "failed". `path` is another icon. */
export function statusSign(status, path) {
    const isRunning = status === "in_progress";
    const [name, ownPath] = isRunning ? ["Running"] : STATUSES[status];
    const sign = isRunning ? make("span", "cv-spinner") : make("span", `cv-status-${status}`, icon(path ?? ownPath));
    sign.classList.add("cv-status");
    sign.setAttribute("role", "img");
    sign.setAttribute("aria-label", name);
    return sign;
}
