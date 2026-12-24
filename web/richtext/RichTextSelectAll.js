// Command-A (Control-A off a Mac) inside a rendered document selects the document alone, as Command-A in a text view
// selects its text, where the browser would select the whole page. Only while the focus is inside the container, as
// the find keys (attachFindKeys); a field inside it (the find bar's) keeps its own select-all. The copy that follows is
// the browser's own, as rich text and plain text.

function isMacPlatform() {
    const platform = globalThis.navigator?.userAgentData?.platform ?? globalThis.navigator?.platform ?? "";
    return /mac|iphone|ipad|ipod/i.test(String(platform));
}

function isEditable(node) {
    if (!node || node.nodeType !== 1) return false;
    if (node.isContentEditable) return true;
    const tag = String(node.tagName ?? "").toUpperCase();
    return tag === "INPUT" || tag === "TEXTAREA" || tag === "SELECT";
}

/**
 * Gives `container` Command-A (Control-A off a Mac) while the focus is inside it: it selects the contents of the
 * document node, `options.target()` when given (the node may be replaced when the document is drawn again), else the
 * `.rt-document` in the container (also when the given node is no longer on the page), else the container. `options.mac` overrides the platform. Returns a function that
 * removes the key.
 */
export function attachSelectAllKey(container, options = {}) {
    if (container.getAttribute?.("tabindex") === null || container.getAttribute?.("tabindex") === undefined) container.tabIndex = -1;
    const mac = options.mac ?? isMacPlatform();
    const target = () => {
        // A node the host replaced is no longer on the page: the document in the container stands in.
        const given = typeof options.target === "function" ? options.target() : null;
        if (given && given.isConnected !== false) return given;
        return container.querySelector?.(".rt-document") ?? container;
    };
    const onKey = (event) => {
        if (event.isComposing || event.keyCode === 229 || event.defaultPrevented) return;
        const command = mac ? event.metaKey && !event.ctrlKey : event.ctrlKey && !event.metaKey;
        if (!command || event.altKey || event.shiftKey) return;
        // On a layout without Latin letters the key is not "a": the physical key (code KeyA) stands in.
        const typed = String(event.key ?? "").toLowerCase();
        const physical = /^Key[A-Z]$/.test(String(event.code ?? "")) ? event.code.slice(3).toLowerCase() : "";
        const key = typed.length === 1 && !/[a-z]/.test(typed) && physical ? physical : typed;
        if (key !== "a" || isEditable(event.target)) return;
        const selection = globalThis.getSelection?.();
        const node = target();
        if (!selection || !node) return;
        event.preventDefault();
        selection.selectAllChildren(node);
    };
    container.addEventListener("keydown", onKey);
    return () => container.removeEventListener("keydown", onKey);
}
