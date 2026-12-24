// A page for the tests in Node. It is no DOM: it keeps the nodes that the code under test builds, and calls their
// listeners. Made from the stub of RichText's web tests. It has what the tests use and no more; add to it what a new
// test needs.

class StubNode {
    parentNode = null;
    constructor(nodeType) {
        this.nodeType = nodeType;
    }
    remove() {
        this.parentNode?.removeChild(this);
    }
}

class StubText extends StubNode {
    constructor(data) {
        super(3);
        this.data = String(data);
    }
    get textContent() {
        return this.data;
    }
}

class StubElement extends StubNode {
    childNodes = [];
    attributes = new Map();
    listeners = new Map();
    constructor(tag, ownerDocument) {
        super(1);
        this.localName = String(tag).toLowerCase();
        this.ownerDocument = ownerDocument;
    }
    get tagName() {
        return this.localName.toUpperCase();
    }
    get className() {
        return this.getAttribute("class") ?? "";
    }
    set className(value) {
        this.setAttribute("class", value);
    }
    setAttribute(name, value) {
        this.attributes.set(String(name).toLowerCase(), String(value));
    }
    getAttribute(name) {
        return this.attributes.get(String(name).toLowerCase()) ?? null;
    }
    get children() {
        return this.childNodes.filter((node) => node.nodeType === 1);
    }
    appendChild(child) {
        child.remove();
        child.parentNode = this;
        this.childNodes.push(child);
        return child;
    }
    append(...nodes) {
        for (const node of nodes) this.appendChild(typeof node === "string" ? new StubText(node) : node);
    }
    removeChild(child) {
        this.childNodes.splice(this.childNodes.indexOf(child), 1);
        child.parentNode = null;
        return child;
    }
    replaceChildren(...nodes) {
        for (const child of [...this.childNodes]) child.remove();
        this.append(...nodes);
    }
    get textContent() {
        return this.childNodes.map((node) => node.textContent).join("");
    }
    set textContent(value) {
        this.replaceChildren(String(value));
    }
    addEventListener(type, listener) {
        if (!this.listeners.has(type)) this.listeners.set(type, new Set());
        this.listeners.get(type).add(listener);
    }
    removeEventListener(type, listener) {
        this.listeners.get(type)?.delete(listener);
    }
}

/** Puts a new page in the place of the last one, as `globalThis.document`, and returns it. */
export function installDom() {
    const document = {
        createElement: (tag) => new StubElement(tag, document),
        createTextNode: (data) => new StubText(data),
    };
    globalThis.document = document;
    return { document };
}

/** A logger that keeps what it is told, in `messages`. */
export function makeLogger() {
    const messages = [];
    const warnings = () => messages.filter(({ level }) => level === "warning");
    return {
        messages,
        log: (message, level = "info") => { messages.push({ message, level }); },
        warned: (part) => warnings().some(({ message }) => message.includes(part)),
        warningCount: () => warnings().length,
    };
}
