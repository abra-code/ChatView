// Which lines a diff removes and inserts: Myers' algorithm in linear space, as the Swift standard library runs it for
// CollectionDifference since Swift 6.3.
//
// Ported to JavaScript from stdlib/public/core/Diffing.swift of the Swift project
// (https://github.com/swiftlang/swift, release/6.3): Copyright (c) 2015 - 2019 Apple Inc. and the Swift project
// authors, licensed under the Apache License 2.0 with Runtime Library Exception (https://swift.org/LICENSE.txt;
// authors: https://swift.org/CONTRIBUTORS.txt).
// Two texts often have several shortest diffs, and the order of the search decides which one is found, so the order
// and the comparisons here are Swift's; do not reorder them.

/**
 * Finds a shortest diff of `old` and `new_`, where equal lines have equal numbers, and sets the old lines it removes in
 * `removed` and the new ones it inserts in `inserted` to 1.
 *
 * A point (x, y) stands after x old and y new lines. A step right removes an old line, a step down inserts a new one,
 * and a diagonal step keeps a line both have. The search runs from both corners of a box until the two paths meet,
 * marks the change where they met, and goes on in the two boxes before and after it.
 */
export function markChanges(old, new_, removed, inserted) {
    // The furthest point reached on each diagonal, from the top left (its x) and from the bottom right (its y).
    // A diagonal is numbered from -center to center.
    const center = old.length + new_.length + 1;
    const forward = new Int32Array(2 * center + 1);
    const backward = new Int32Array(2 * center + 1);

    const mark = (index, isInsertion) => { (isInsertion ? inserted : removed)[index] = 1; };

    // The box without the equal lines at its start and at its end.
    const shrunk = (left, top, right, bottom) => {
        while (left < right && top < bottom && old[left] === new_[top]) { left++; top++; }
        while (right > left && bottom > top && old[right - 1] === new_[bottom - 1]) { right--; bottom--; }
        return { left, top, right, bottom };
    };

    const searchForward = (box, depth, delta) => {
        for (let k = depth; k >= -depth; k -= 2) {
            const isInsertion = k === -depth || (k !== depth && forward[center + k - 1] < forward[center + k + 1]);
            const left = isInsertion ? forward[center + k + 1] : forward[center + k - 1];
            let right = isInsertion ? left : left + 1;
            let bottom = box.top + (right - box.left) - k;
            const changed = isInsertion ? bottom - 1 : left;
            const top = depth === 0 || !isInsertion ? bottom : bottom - 1;
            while (right < box.right && bottom < box.bottom && old[right] === new_[bottom]) { right++; bottom++; }
            forward[center + k] = right;

            const c = k - delta;
            if (delta % 2 !== 0 && c > -depth && c < depth && bottom >= backward[center + c]) {
                mark(changed, isInsertion);
                return { left, top, right, bottom };
            }
        }
        return null;
    };

    const searchBackward = (box, depth, delta) => {
        for (let c = depth; c >= -depth; c -= 2) {
            const k = c + delta;
            const isInsertion = c !== -depth && (c === depth || backward[center + c - 1] <= backward[center + c + 1]);
            const bottom = isInsertion ? backward[center + c - 1] : backward[center + c + 1];
            let top = isInsertion ? bottom - 1 : bottom;
            let left = box.left + (top - box.top) + k;
            const changed = isInsertion ? top : left;
            const right = depth === 0 || isInsertion ? left : left + 1;
            while (left > box.left && top > box.top && old[left - 1] === new_[top - 1]) { left--; top--; }
            backward[center + c] = top;

            if (delta % 2 === 0 && k >= -depth && k <= depth && left <= forward[center + k]) {
                mark(changed, isInsertion);
                return { left, top, right, bottom };
            }
        }
        return null;
    };

    // Marks the change where the two searches meet, and returns the box of it and the equal lines beside it.
    const markMiddleChange = (box) => {
        const width = box.right - box.left;
        const height = box.bottom - box.top;
        forward[center + 1] = box.left;
        backward[center + 1] = box.bottom;
        for (let depth = 0; depth <= Math.floor((width + height + 1) / 2); depth++) {
            // Only one of the searches can be the one that closes the gap, by the parity of the box.
            const middle = searchForward(box, depth, width - height) ?? searchBackward(box, depth, width - height);
            if (middle !== null) return middle;
        }
        throw new Error("The two searches of a diff always meet");
    };

    const boxes = [shrunk(0, 0, old.length, new_.length)];
    while (boxes.length > 0) {
        const box = boxes.pop();
        const width = box.right - box.left;
        const height = box.bottom - box.top;
        if (width + height <= 1) {
            if (width === 1) mark(box.left, false);
            else if (height === 1) mark(box.top, true);
            continue;
        }
        const middle = markMiddleChange(box);
        boxes.push(shrunk(middle.right, middle.bottom, box.right, box.bottom));
        boxes.push(shrunk(box.left, box.top, middle.left, middle.top));
    }
}
