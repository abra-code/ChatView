// Where a menu stands in the window. Numbers in and out, no DOM. A rectangle is { left, top, right, bottom }.
//
// `anchor` is what the menu is for: a point where the user clicked, or the box of a message or a button. `bounds` is the part of
// the window a menu may cover.

const GAP = 4;     // between a box and its menu
const OVERLAP = 3; // of a submenu over the menu it belongs to
const PADDING = 5; // above the first row, so that this one stands beside the row it belongs to

const clamp = (value, low, high) => Math.max(low, Math.min(value, high));

/**
 * The upper left corner of a menu of this size: below the anchor, or above it when there is only room there. `align` says
 * which edges are in line, "start", "center" or "end" in the direction of the text. From a point the menu goes toward the end of the
 * line, or the other way when there is only room there. When nothing fits it covers a part of the anchor, and stays in the
 * window. `isAbove` tells which of the two it is.
 */
export function menuPlace({ anchor, width, height, bounds, isRTL = false, align = "start" }) {
    const isPoint = anchor.left === anchor.right && anchor.top === anchor.bottom;
    const gap = isPoint ? 0 : GAP;
    const below = anchor.bottom + gap;
    const above = anchor.top - gap - height;
    // The anchor itself can be outside of the window by now, so both are kept in.
    const isAbove = below + height > bounds.bottom && above >= bounds.top;
    const top = clamp(isAbove ? above : below, bounds.top, Math.max(bounds.top, bounds.bottom - height));

    const furthest = Math.max(bounds.left, bounds.right - width);
    if (align === "center") return { left: clamp((anchor.left + anchor.right - width) / 2, bounds.left, furthest), top, isAbove };
    const rightward = anchor.left;         // the left edges are in line
    const leftward = anchor.right - width; // the right edges are
    const [first, second] = (align === "start") === isRTL ? [leftward, rightward] : [rightward, leftward];
    const fits = (left) => left >= bounds.left && left <= furthest;
    return { left: fits(first) || !fits(second) ? clamp(first, bounds.left, furthest) : second, top, isAbove };
}

/** The upper left corner of a submenu: beside the menu `parent`, at the height of its row `row`. */
export function submenuPlace({ parent, row, width, height, bounds, isRTL = false }) {
    const furthest = Math.max(bounds.left, bounds.right - width);
    const right = parent.right - OVERLAP;
    const left = parent.left + OVERLAP - width;
    const [first, second] = isRTL ? [left, right] : [right, left];
    const fits = (place) => place >= bounds.left && place <= furthest;
    return {
        left: fits(first) || !fits(second) ? clamp(first, bounds.left, furthest) : second,
        top: clamp(row.top - PADDING, bounds.top, Math.max(bounds.top, bounds.bottom - height)),
    };
}

/** Whether a pointer that went from `from` to `to` is on its way to the box: inside the triangle to the edge that is near. */
export function isOnTheWay(from, to, box) {
    const edge = from.x <= box.left ? box.left : from.x >= box.right ? box.right : undefined;
    if (edge === undefined || edge === from.x) return false;
    const part = (to.x - from.x) / (edge - from.x);
    if (part <= 0) return false;
    const at = (y) => from.y + (y - from.y) * Math.min(part, 1);
    return to.y >= at(box.top) && to.y <= at(box.bottom);
}
