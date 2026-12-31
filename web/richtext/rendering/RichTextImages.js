// One Markdown image in a rendered document: shown, held for a click, held off, or failed. The behavior of
// Sources/RichText/Rendering/RichTextImage.swift on the web (the browser fetches, decodes and caches).
//
// - An image shows at its natural size (a CSS pixel per image pixel), scaled down only to its text column, never
//   up; in a table cell never wider than 320 (richtext.css).
// - While it loads, and after it fails, a 240 by 120 placeholder (narrower in a narrow column) says what
//   RichTextImagePlaceholder.js says: the alt text, "loading image...", "chart (unavailable)".
// - A remote image (http, https) follows RichTextRemoteImages: automatic loads it at once; onClick holds it behind
//   a button naming the host a click would contact ("Click to load from charts.example", "Tap" on a touch screen);
//   never holds it with "Not loaded from charts.example: remote images are off". A present but unknown mode counts
//   as onClick (fail closed), as on Apple. data: images always show; a file: image loads only where the page may
//   read it (the browser refuses it on a web page, so it fails), and follows `localImages` where there is one.
// - Every image gets referrerpolicy="no-referrer" and decoding="async". The URL loaded is the href of the parsed
//   URL, so the scheme the policy checked is the scheme the browser acts on.
//
// Use: renderDocument(blocks, { document, makeImage: createImageMaker({ remoteImages }) }). One maker keeps the
// images clicked under onClick, so a document drawn again with the same maker shows them without a second click.

import { allowsImage, isLocalImage, isRemoteImage, RichTextRemoteImages } from "../RichTextURLPolicy.js";
import { imagePlaceholderLabel, RichTextImageHold } from "./RichTextImagePlaceholder.js";

/** The widest an image in a table cell is shown, in CSS pixels (RichTextImageLoading.tableCellMaxWidth). */
export const tableCellMaxWidth = 320;

/** A RichTextRemoteImages value for `mode`: automatic when absent, onClick when present but unknown. */
export function remoteImagesMode(mode) {
    if (mode === undefined || mode === null) {
        return RichTextRemoteImages.automatic;
    }
    return Object.values(RichTextRemoteImages).includes(mode) ? mode : RichTextRemoteImages.onClick;
}

/**
 * A makeImage callback for renderDocument. Options: remoteImages (a RichTextRemoteImages value), localImages (called
 * with the address of each file: image, it returns the value for that one; without it they load at once), onChange
 * (called after an image loads, fails, or is released by a click, since the layout of the document changed).
 * A localImages that throws, or returns no RichTextRemoteImages value, counts as onClick. remoteImageRule (called with
 * the address of each remote image) answers for that one in the place of remoteImages; undefined or null leaves the
 * image to remoteImages. One that throws, or returns something else, cannot loosen the setting: the image is held for a
 * click, or not loaded where remoteImages is "never".
 */
export function createImageMaker(options = {}) {
    const mode = remoteImagesMode(options.remoteImages);
    const localImages = typeof options.localImages === "function" ? options.localImages : null;
    const remoteImageRule = typeof options.remoteImageRule === "function" ? options.remoteImageRule : null;
    const held = mode === RichTextRemoteImages.never ? mode : RichTextRemoteImages.onClick;
    const remoteModeOf = (href) => {
        if (remoteImageRule === null) return mode;
        try {
            const answer = remoteImageRule(href);
            if (answer === undefined || answer === null) return mode;
            return Object.values(RichTextRemoteImages).includes(answer) ? answer : held;
        } catch {
            return held;
        }
    };
    const modeOf = (href) => {
        if (isRemoteImage(href)) return remoteModeOf(href);
        if (localImages === null || !isLocalImage(href)) return RichTextRemoteImages.automatic;
        try {
            return remoteImagesMode(localImages(href) ?? RichTextRemoteImages.onClick);
        } catch {
            return RichTextRemoteImages.onClick;
        }
    };
    const onChange = typeof options.onChange === "function" ? options.onChange : null;
    // The hrefs released by a click, and the views still held, by href: one click releases every copy of an image,
    // as on Apple the loaded image is then cached and shows in every mode. The views are held weakly: a drawn view
    // stays alive through its frame, and a copy from an earlier drawing goes with its frame, so a document drawn
    // again and again without a click (streamed Markdown) does not keep every earlier copy.
    const state = { clicked: new Set(), held: new Map() };
    return (image) => new ImageView(image, modeOf, state, onChange).frame;
}

class ImageView {
    constructor(image, modeOf, state, onChange) {
        this.doc = image.document;
        this.alt = typeof image.alt === "string" ? image.alt : "";
        this.raw = typeof image.url === "string" ? image.url : "";
        this.onChange = onChange;
        this.frame = this.doc.createElement("span");
        this.frame.className = image.inTableCell ? "rt-image rt-image-in-cell" : "rt-image";
        if (!allowsImage(this.raw)) {
            this.showPlaceholder(RichTextImageHold.none, true);
            return;
        }
        this.href = new URL(this.raw).href;
        const mode = modeOf(this.href);
        if (mode === RichTextRemoteImages.never) {
            this.showPlaceholder(RichTextImageHold.off, false);
        } else if (mode === RichTextRemoteImages.onClick && !state.clicked.has(this.href)) {
            const live = [...(state.held.get(this.href) ?? [])].filter((ref) => ref.deref() !== undefined);
            state.held.set(this.href, new Set([...live, new WeakRef(this)]));
            this.showPlaceholder(RichTextImageHold.awaitingClick, false, () => {
                state.clicked.add(this.href);
                const refs = state.held.get(this.href) ?? new Set();
                state.held.delete(this.href);
                for (const ref of refs) {
                    const view = ref.deref();
                    if (view === undefined) continue;
                    // A copy that a later drawing of the document replaced is not fetched.
                    if (view === this || view.frame.isConnected !== false) view.load();
                }
                this.changed();
            });
        } else {
            this.load();
        }
    }

    // Not for an image a later drawing of the document replaced.
    changed() {
        if (this.onChange && this.frame.isConnected !== false) this.onChange();
    }

    load() {
        const img = this.doc.createElement("img");
        img.setAttribute("alt", this.alt);
        img.setAttribute("referrerpolicy", "no-referrer");
        img.setAttribute("decoding", "async");
        this.loading = img;
        img.addEventListener("load", () => {
            if (this.loading !== img) return;
            this.loading = null;
            this.show(img);
            this.changed();
        });
        img.addEventListener("error", () => {
            if (this.loading !== img) return;
            this.loading = null;
            this.showPlaceholder(RichTextImageHold.none, true);
            this.changed();
        });
        img.setAttribute("src", this.href);
        // An image the browser already holds is complete at once: show it without the placeholder flashing.
        if (img.complete === true && img.naturalWidth > 0) {
            this.loading = null;
            this.show(img);
        } else {
            this.showPlaceholder(RichTextImageHold.none, false);
        }
    }

    show(node) {
        while (this.frame.childNodes.length > 0) this.frame.removeChild(this.frame.childNodes[0]);
        this.frame.appendChild(node);
    }

    // The placeholder box: a button for an image held for a click, otherwise a picture with the label as its name.
    showPlaceholder(hold, failed, onClick) {
        const lines = imagePlaceholderLabel(this.alt, this.href ?? null, failed, hold, "Click").split("\n");
        const box = this.doc.createElement(onClick ? "button" : "span");
        // Not part of the document text, as an image on Apple is one attachment character: find skips it.
        box.setAttribute("data-rt-find-skip", "");
        box.className = hold === RichTextImageHold.none ? "rt-image-placeholder rt-image-box" : "rt-image-placeholder rt-image-box rt-image-held";
        if (onClick) {
            box.setAttribute("type", "button");
            box.addEventListener("click", (event) => {
                if (box.disabled === true || box.getAttribute("disabled") !== null) return;
                event.preventDefault?.();
                onClick();
            });
        } else {
            box.setAttribute("role", "img");
            box.setAttribute("aria-label", lines.join(", "));
        }
        lines.forEach((text, index) => {
            const line = this.doc.createElement("span");
            const last = index > 0 && index === lines.length - 1;
            line.className = last ? "rt-image-line rt-image-host" : "rt-image-line";
            if (last) {
                const inner = this.doc.createElement("span");
                if (hold === RichTextImageHold.awaitingClick && text.startsWith("Click")) {
                    // Both verbs; richtext.css shows "Tap" on a touch screen and "Click" elsewhere.
                    const click = this.doc.createElement("span");
                    click.className = "rt-verb-click";
                    click.appendChild(this.doc.createTextNode("Click"));
                    const tap = this.doc.createElement("span");
                    tap.className = "rt-verb-tap";
                    tap.appendChild(this.doc.createTextNode("Tap"));
                    inner.append(click, tap, this.doc.createTextNode(text.slice("Click".length)));
                } else {
                    inner.appendChild(this.doc.createTextNode(text));
                }
                line.appendChild(inner);
            } else {
                line.appendChild(this.doc.createTextNode(text));
            }
            box.appendChild(line);
        });
        this.show(box);
    }
}

export const RichTextImages = Object.freeze({ createImageMaker, remoteImagesMode, tableCellMaxWidth });
