// The button of the cards: the small push button of a Mac, and the small capsule of an iPhone. The look says what it does:
//
//   prominent     the answer that is expected
//   bordered      any other
//   destructive   one that refuses or removes something
//   plain         a word to click in a line of text

import { make, prose } from "./ChatParts.js";

const LOOKS = ["prominent", "bordered", "destructive", "plain"];

/** `title` can come from an agent, so it runs in its own direction, and is as long as it is: it goes on in another line. */
export function chatButton(title, look, onClick) {
    if (!LOOKS.includes(look)) throw new Error(`no look "${look}" for a button`);
    const button = make("button", `cv-button cv-button-${look}`, prose("span", "cv-button-title", title));
    button.type = "button";
    button.addEventListener("click", onClick);
    return button;
}
