// What has the keyboard, and where it goes back to, for a chat that can be in a shadow root.

/**
 * The element with the keyboard, as `node` sees it. In a shadow root the document only knows the element around the root, so
 * the root is asked first. Without one in there it is what the document says: something outside, or the body for nothing.
 */
export function focusedIn(node) {
    return node.getRootNode?.().activeElement ?? document.activeElement;
}

/**
 * Gives the keyboard back to `before`, which had it until a menu or a question took it. Returns whether nothing has it now:
 * `before` can be gone, or disabled meanwhile. `node` is an element of the chat.
 */
export function isLostAfterReturn(before, node) {
    before?.focus({ preventScroll: true }); // does nothing for one that is gone
    const focused = focusedIn(node);
    return !focused || focused === document.body;
}
