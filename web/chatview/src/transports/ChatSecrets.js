// Keeps the key or token of a transport, and what stands after the "?" of its address, out of what a server says in an
// error: some servers repeat the key they refuse, also as a JSON string or in an address, and some the address. No DOM.

const SHORTEST = 8; // a shorter one is a word such as "none", which can be in any message

export class ChatSecrets {
    #keyForms;
    #forms;

    /** `key` can be empty. `address` is a URL. */
    constructor(key, address) {
        const formsOf = (secrets) => secrets.filter(({ length }) => length >= SHORTEST).flatMap(writtenForms);
        this.#keyForms = formsOf([key]);
        // The longest first, so that nothing is left of one that begins like another.
        this.#forms = [...new Set([...this.#keyForms, ...formsOf(partsOfQuery(address))])].sort((a, b) => b.length - a.length);
    }

    /**
     * The text with "..." in place of each secret. The end of a text can be the first characters of a secret that was cut
     * there: they are taken out too, from four on, as fewer are the same in many keys ("sk-"). A part of the address can
     * begin like a common word, so for those only when the text is known to be cut.
     */
    removedFrom(text, isCut) {
        const clean = this.#forms.reduce((result, form) => result.replaceAll(form, "..."), text);
        let cut = 0; // the longest beginning of any of them: a shorter one of another can be the end of a longer one
        for (const form of isCut ? this.#forms : this.#keyForms) {
            for (let length = form.length - 1; length >= 4 && length > cut; length -= 1) {
                if (clean.endsWith(form.slice(0, length))) cut = length;
            }
        }
        return cut === 0 ? clean : `${clean.slice(0, -cut)}...`;
    }
}

// All that follows the "?", each part of it, and each value, as they are in the address and as they are read.
function partsOfQuery({ search, searchParams }) {
    const parts = search.slice(1).split("&");
    return [search.slice(1), ...parts, ...parts.map((part) => part.slice(part.indexOf("=") + 1)), ...searchParams.values()];
}

// In an address a server can write "%2f" for "%2F", and "+" for a space as in a form.
function writtenForms(secret) {
    const json = JSON.stringify(secret).slice(1, -1);
    const encoded = [encodeURIComponent(secret), new URLSearchParams([["", secret]]).toString().slice(1)];
    const lowered = encoded.map((form) => form.replace(/%[0-9A-F]{2}/g, (escape) => escape.toLowerCase()));
    return [secret, json, json.replaceAll("/", "\\/"), ...encoded, ...lowered];
}
