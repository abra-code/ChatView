// What has the keyboard, for a chat that can be in a shadow root.

/**
 * The element with the keyboard, as `node` sees it. In a shadow root the document only knows the element around the root, so
 * the root is asked first. Without one in there it is what the document says: something outside, or the body for nothing.
 */
export function focusedIn(node) {
    return node.getRootNode?.().activeElement ?? document.activeElement;
}
