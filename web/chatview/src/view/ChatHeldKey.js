// A key that is held down is told again and again. What the first press has closed or chosen is gone by then, so the next ones
// would act on what comes after it: a held Return would choose a row, bring the keyboard back to the message, and open its menu
// again. A held Escape would close the menu and then the find bar.

/** The key that is down now does nothing more until it is released. */
export function ignoreHeldKey() {
    const listener = (event) => {
        if (event.type === "keydown" && event.repeat) {
            event.preventDefault();
            event.stopImmediatePropagation();
            return;
        }
        for (const type of ["keydown", "keyup"]) document.removeEventListener(type, listener, true);
    };
    for (const type of ["keydown", "keyup"]) document.addEventListener(type, listener, true);
}
