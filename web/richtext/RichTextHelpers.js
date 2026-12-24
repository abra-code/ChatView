// Small text helpers used by the parser, ported to match the Swift Foundation semantics the reference relies
// on (port of android/richtext/.../RichTextHelpers.kt). Kept in one place so the whole pure-logic layer trims
// and classifies characters identically. Characters are UTF-16 code units, as in Kotlin.

const NON_ASCII_SPACE_SEPARATOR = /^\p{Zs}$/u;
const NUMBER = /^\p{N}$/u;

/**
 * True for the characters in Swift's `CharacterSet.whitespaces`: CHARACTER TABULATION (U+0009), every code
 * point in Unicode General Category Zs (space separators), and ZERO WIDTH SPACE (U+200B), which Foundation
 * counts too. Deliberately NOT newlines - the reference splits on newlines first, then trims lines with
 * `.whitespaces`, so this must exclude line breaks.
 */
export function isMarkdownWhitespace(c) {
    if (c === "\t" || c === "\u200B" || c === " ") {
        return true;
    }
    if (c < "\u0080") {
        return false;
    }
    return NON_ASCII_SPACE_SEPARATOR.test(c);
}

/** Trims leading/trailing isMarkdownWhitespace characters - the port of `trimmingCharacters(in: .whitespaces)`. */
export function trimMarkdownWhitespace(s) {
    let start = 0;
    let end = s.length;
    while (start < end && isMarkdownWhitespace(s[start])) start++;
    while (end > start && isMarkdownWhitespace(s[end - 1])) end--;
    return s.substring(start, end);
}

/**
 * The port of Swift's `Character.isNumber`: any code point in Unicode General Categories Nd (decimal digit),
 * Nl (letter number) or No (other number).
 */
export function isMarkdownNumber(c) {
    if (c < "\u0080") {
        return c >= "0" && c <= "9";
    }
    return NUMBER.test(c);
}
