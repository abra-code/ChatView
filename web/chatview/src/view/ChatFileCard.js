// A file or a voice message that somebody has sent, in a chat between people: its name, how far its transfer has come, and
// for a voice message a button to hear it. As ChatDualTranscript.swift draws them, and with a name that opens the file.
//
// THE NAME, THE SIZE AND THE ADDRESS ARE WHAT THE SENDER SAYS. So a name shows each of its characters, also those that have
// no look of their own or change the direction ("gpj.exe" that reads "exe.jpg"), and is not cut, as the end of it says what
// it is. Only an address of the web is used, nothing is asked of it before a click, and its server is named.

import { durationText, fileSizeText, visibleText } from "../ChatText.js";
import { code, icon, make } from "./ChatParts.js";

const DOCUMENT = "M6 2.5h8l5 5V21.5H6ZM14 2.5v5h5";
const CIRCLE = "M12 2.5a9.5 9.5 0 1 0 0 19a9.5 9.5 0 1 0 0-19";
const PLAY = `${CIRCLE}M10 8.2v7.6l6-3.8Z`;
const PAUSE = `${CIRCLE}M9.8 8.5v7M14.2 8.5v7`;
const CROSS = `${CIRCLE}M9 9l6 6M15 9l-6 6`;
const WARNING = `${CIRCLE}M12 7.5v5.5M12 16v.5`;

/** The voice message that is heard, one at a time in a chat. */
export class ChatVoicePlayer {
    #audio;
    #card;

    /** Plays the voice message of a card, or stops it. `card.playing(audio, hasFailed)` is told how it goes, without `audio` at its end. */
    toggle(card, address) {
        const isOn = this.#card === card;
        this.stop();
        if (isOn) return;
        const audio = new Audio(address);
        this.#audio = audio;
        this.#card = card;
        const tell = () => { if (this.#audio === audio) card.playing(audio); };
        const fail = () => { if (this.#audio === audio) this.stop(true); };
        audio.addEventListener("timeupdate", tell);
        audio.addEventListener("ended", () => { if (this.#audio === audio) this.stop(); });
        audio.addEventListener("error", fail);
        audio.play().catch(fail);
        tell();
    }

    /** Stops it when its card is no longer in `list`. */
    keepWithin(list) {
        if (this.#card && !list.contains(this.#card.node)) this.stop();
    }

    stop(hasFailed = false) {
        const [audio, card] = [this.#audio, this.#card];
        this.#audio = this.#card = undefined;
        if (!audio) return;
        audio.pause();
        // What is still to be loaded is not. Without load() the download goes on: removing the source does not stop it.
        audio.removeAttribute("src");
        audio.load();
        card.playing(undefined, hasFailed);
    }
}

export class ChatFileCard {
    #file;
    #actions;
    #name;
    #head = make("div", "cv-file-head");
    #detail = make("div", "cv-file-detail");
    #transfer = make("div", "cv-file-transfer");
    #bar;    // of a voice message, with its button
    #button;
    #headKey;
    #transferKey;
    #transferBar;
    #address;
    #audio;
    #hasFailed = false;

    /** `actions` are `{ player, link(address, content), cancel, retry }`: the last two take an id, and are absent with `readOnly`. */
    constructor(file, actions) {
        this.#actions = actions;
        this.node = make("div", "cv-file", this.#head, this.#transfer);
        this.#detail.dir = "auto"; // "1.2 MB" is not turned around in a page from right to left
        this.update(file);
    }

    /** What shows the name, for the find. */
    get name() {
        return this.#name;
    }

    update(file) {
        this.#file = file;
        this.#address = file.transferStatus === "completed" ? webAddress(file.url) : undefined;
        const key = JSON.stringify([file.id, file.kind, file.name, this.#address]);
        if (key !== this.#headKey) {
            this.#headKey = key;
            // It plays another file, or none.
            if (this.#audio) this.#actions.player.stop();
            this.#hasFailed = false;
            this.#drawHead();
        }
        this.#drawDetail();
        this.#drawTransfer();
    }

    /** From the player. */
    playing(audio, hasFailed = false) {
        const wasOn = this.#audio !== undefined;
        this.#audio = audio;
        this.#hasFailed = hasFailed;
        if (wasOn !== (audio !== undefined)) this.#showButton();
        this.#drawDetail();
    }

    #drawHead() {
        const { kind, name } = this.#file;
        this.#button = this.#bar = this.#name = undefined;
        if (kind === "voice") {
            this.#bar = progressBar("Played");
            this.#button = make(this.#address ? "button" : "span", "cv-voice-button");
            if (this.#address) {
                this.#button.type = "button";
                this.#button.addEventListener("click", () => this.#actions.player.toggle(this, this.#address.href));
            }
            this.#showButton();
            this.#head.replaceChildren(this.#button, make("div", "cv-file-text", this.#bar.node, this.#detail));
            return;
        }
        this.#name = code("span", "", visibleText(name));
        const shown = this.#address ? this.#actions.link(this.#address.href, this.#name) : this.#name;
        shown.classList.add("cv-file-name");
        this.#head.replaceChildren(icon(DOCUMENT), make("div", "cv-file-text", shown, this.#detail));
    }

    #showButton() {
        if (!this.#button) return;
        const isOn = this.#audio !== undefined;
        this.#button.replaceChildren(icon(isOn ? PAUSE : PLAY));
        if (!this.#address) return;
        const label = isOn ? "Stop" : `Play, loads from ${this.#address.host}`;
        this.#button.title = label;
        this.#button.setAttribute("aria-label", label);
    }

    #drawDetail() {
        const { kind, sizeBytes, durationSeconds: total, transferStatus, progress } = this.#file;
        const parts = [];
        if (kind === "voice") {
            const elapsed = this.#audio?.currentTime ?? 0;
            const times = [elapsed > 0 ? Math.floor(elapsed) : undefined, total >= 0 ? total : undefined].filter((time) => time !== undefined);
            parts.push(times.length === 0 ? "Voice message" : times.map(durationText).join(" / "));
            // The length that the sender has said can be another one than the file has.
            const length = this.#audio?.duration;
            this.#bar.show(length > 0 && Number.isFinite(length) ? elapsed / length : 0);
        } else if (sizeBytes >= 0) {
            parts.push(fileSizeText(sizeBytes));
        }
        if (transferStatus === "pending") parts.push("Waiting\u2026");
        if (transferStatus === "transferring") parts.push(`${percent(progress)}%`);
        if (transferStatus === "cancelled") parts.push("Canceled");
        if (this.#address) parts.push(this.#address.host);
        if (this.#hasFailed) parts.push("Cannot be played");
        const text = parts.join(" \u00B7 ");
        this.#detail.textContent = text;
        this.#detail.hidden = text === "";
    }

    // The buttons stay while the numbers change, or the keyboard would lose them.
    #drawTransfer() {
        const { id, transferStatus: status, progress } = this.#file;
        const key = JSON.stringify([id, status]);
        if (key !== this.#transferKey) {
            this.#transferKey = key;
            this.#transferBar = undefined;
            this.#transfer.replaceChildren(...this.#transferParts(id, status));
            this.#transfer.hidden = this.#transfer.childNodes.length === 0;
        }
        this.#transferBar?.show(percent(progress) / 100);
    }

    #transferParts(id, status) {
        const { cancel, retry } = this.#actions;
        if (status === "failed") {
            if (!retry) return [make("span", "cv-failed", "Transfer failed")];
            const button = make("button", "cv-failed", icon(WARNING), "Transfer failed \u2013 tap to retry");
            button.type = "button";
            button.addEventListener("click", () => retry(id));
            return [button];
        }
        if (status !== "transferring") return [];
        const bar = progressBar("Transferred");
        this.#transferBar = bar;
        if (!cancel) return [bar.node];
        const button = make("button", "cv-file-cancel", icon(CROSS));
        button.type = "button";
        button.title = "Cancel";
        button.setAttribute("aria-label", "Cancel");
        button.addEventListener("click", () => cancel(id));
        return [bar.node, button];
    }
}

const percent = (progress = 0) => Math.floor(Math.min(Math.max(progress, 0), 1) * 100);

// An address that the reader can open, as a URL. Another scheme can reach into the page or into the reader's computer. A user
// name in it can look like the server ("https://bank.example@f.example"), and would sign the reader in as somebody.
function webAddress(text) {
    try {
        const url = new URL(text);
        url.username = url.password = "";
        return ["http:", "https:"].includes(url.protocol) ? url : undefined;
    } catch {
        return undefined; // also for one that is relative: it would be read as one of this page
    }
}

function progressBar(label) {
    const done = make("div", "");
    const node = make("div", "cv-progress", done);
    node.setAttribute("role", "progressbar");
    node.setAttribute("aria-label", label);
    const show = (part) => {
        const value = `${Math.round(part * 100)}%`;
        done.style.width = value;
        node.setAttribute("aria-valuenow", value.slice(0, -1));
    };
    show(0);
    return { node, show };
}
