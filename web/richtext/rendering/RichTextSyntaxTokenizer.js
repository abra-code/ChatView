// The lexer of the syntax highlighter for fenced code blocks. It is a GENERIC lexer - it recognizes comments,
// strings, numbers, and a per-language keyword set - rather than a full grammar, which is enough to make code read
// like code without a parser per language. The info string of the block selects a language profile (comment and
// string styles, keywords); an unknown language falls back to a permissive default, in which an apostrophe inside
// a word ("it's") starts no string. A block with no language (or a plain-text one: text, txt, plain, plaintext) is
// not highlighted at all, as GitHub renders it: it is as often prose (a commit message) as code.
// A port of android/richtext/.../rendering/RichTextSyntaxHighlighter.kt, itself a port of
// Sources/RichText/Rendering/RichTextSyntaxTokenizer.swift. Token offsets are UTF-16 code units, as in JavaScript
// strings; every delimiter is ASCII, so walking code units gives the token boundaries of the Swift scanner.

import { isMarkdownNumber, trimMarkdownWhitespace } from "../RichTextHelpers.js";

/** The kinds of token, each drawn in its own color. */
export const RichTextSyntaxTokenType = Object.freeze({
    comment: "comment",
    string: "string",
    number: "number",
    keyword: "keyword",
});

const LETTER = /^\p{L}$/u;
const MARK = /^\p{M}$/u;
const LETTER_OR_NUMBER = /^[\p{Alphabetic}\p{Nd}\p{Nl}\p{No}]$/u;

function isLetter(c) {
    return c < "\u0080" ? (c >= "a" && c <= "z") || (c >= "A" && c <= "Z") : LETTER.test(c);
}

function isAsciiHexDigit(c) {
    return (c >= "0" && c <= "9") || (c >= "a" && c <= "f") || (c >= "A" && c <= "F");
}

// A scanner over UTF-16 code units, so `location` is an offset into the original string.
class Scanner {
    constructor(text) {
        this.text = text;
        this.location = 0;
    }

    get isAtEnd() {
        return this.location >= this.text.length;
    }

    peek(ahead = 0) {
        const position = this.location + ahead;
        return position < this.text.length ? this.text[position] : null;
    }

    advance(count = 1) {
        this.location = Math.min(this.text.length, this.location + count);
    }

    matches(token) {
        return this.text.startsWith(token, this.location);
    }

    // Whether the character before the current one is a letter or a number, as Swift Character.isLetter ||
    // isNumber sees it: those test the first scalar of a grapheme cluster, so step back over combining marks (an
    // "e" plus U+0301, a keycap) and read whole code points (a letter outside the BMP is a surrogate pair).
    previousIsLetterOrNumber() {
        let i = this.location;
        while (i > 0) {
            let start = i - 1;
            const low = this.text.charCodeAt(start);
            if (low >= 0xdc00 && low <= 0xdfff && start > 0) {
                const high = this.text.charCodeAt(start - 1);
                if (high >= 0xd800 && high <= 0xdbff) start -= 1;
            }
            const cp = this.text.slice(start, i);
            i = start;
            if (MARK.test(cp)) continue;
            return LETTER_OR_NUMBER.test(cp);
        }
        return false;
    }
}

/** Tokens `{ start, length, type }` of `code` under `profile` (see syntaxProfile); none for a plain profile. */
export function tokenize(code, profile) {
    const tokens = [];
    if (typeof code !== "string" || profile.isPlain) return tokens;
    const scanner = new Scanner(code);
    const add = (start, type) => tokens.push(Object.freeze({ start, length: scanner.location - start, type }));

    for (;;) {
        const c = scanner.peek();
        if (c === null) break;

        // Block comment (may span lines; unterminated runs to the end - streaming-safe).
        const block = profile.blockComment;
        if (block !== null && scanner.matches(block.open)) {
            const start = scanner.location;
            scanner.advance(block.open.length);
            while (!scanner.isAtEnd && !scanner.matches(block.close)) scanner.advance();
            if (scanner.matches(block.close)) scanner.advance(block.close.length);
            add(start, RichTextSyntaxTokenType.comment);
            continue;
        }

        // Line comment (to the end of the line).
        const marker = profile.lineComments.find((m) => scanner.matches(m));
        if (marker !== undefined) {
            const start = scanner.location;
            scanner.advance(marker.length);
            while (scanner.peek() !== null && scanner.peek() !== "\n") scanner.advance();
            add(start, RichTextSyntaxTokenType.comment);
            continue;
        }

        // String literal (stops at the matching unescaped delimiter, or the end of the line - streaming-safe). In
        // the default profile a "'" right after a letter or digit is an apostrophe ("desktop's"), not a quote.
        const apostrophe = c === "'" && profile.apostrophesInWords && scanner.previousIsLetterOrNumber();
        if (profile.stringDelimiters.includes(c) && !apostrophe) {
            const start = scanner.location;
            scanner.advance();
            for (;;) {
                const ch = scanner.peek();
                if (ch === null || ch === c || ch === "\n") break;
                if (ch === "\\") scanner.advance();   // skip the escaped character
                scanner.advance();
            }
            if (scanner.peek() === c) scanner.advance();
            add(start, RichTextSyntaxTokenType.string);
            continue;
        }

        // Number literal. Starts on a digit only (a leading-dot form like ".5" is rare and would mis-lex the
        // trailing "." of a range operator such as "0...5"); "0.5" still works because it starts on the digit.
        if (isMarkdownNumber(c)) {
            const start = scanner.location;
            scanNumber(scanner);
            add(start, RichTextSyntaxTokenType.number);
            continue;
        }

        // Identifier - colored only if it is a keyword.
        if (isLetter(c) || c === "_") {
            const start = scanner.location;
            for (;;) {
                const ch = scanner.peek();
                if (ch === null || !(isLetter(ch) || isMarkdownNumber(ch) || ch === "_")) break;
                scanner.advance();
            }
            if (profile.keywords.has(code.slice(start, scanner.location))) {
                add(start, RichTextSyntaxTokenType.keyword);
            }
            continue;
        }

        scanner.advance();
    }
    return tokens;
}

function scanNumber(scanner) {
    // Hex, binary or octal prefix.
    const next = scanner.peek(1);
    if (scanner.peek() === "0" && next !== null && "xXbBoO".includes(next)) {
        scanner.advance(2);
        while (scanner.peek() !== null && (isAsciiHexDigit(scanner.peek()) || scanner.peek() === "_")) scanner.advance();
        return;
    }
    const digits = () => {
        while (scanner.peek() !== null && (isMarkdownNumber(scanner.peek()) || scanner.peek() === "_")) scanner.advance();
    };
    digits();
    if (scanner.peek() === "." && scanner.peek(1) !== null && isMarkdownNumber(scanner.peek(1))) {
        scanner.advance();
        digits();
    }
    const e = scanner.peek();
    if (e === "e" || e === "E") {
        let lookahead = 1;
        const sign = scanner.peek(lookahead);
        if (sign === "+" || sign === "-") lookahead += 1;
        const digit = scanner.peek(lookahead);
        if (digit !== null && isMarkdownNumber(digit)) {
            scanner.advance(lookahead);
            digits();
        }
    }
}

function profileOf(lineComments, blockComment, stringDelimiters, keywords, extra = {}) {
    return Object.freeze({
        lineComments: Object.freeze(lineComments),
        blockComment: blockComment === null ? null : Object.freeze(blockComment),
        stringDelimiters: Object.freeze(stringDelimiters),
        keywords,
        apostrophesInWords: extra.apostrophesInWords === true,
        isPlain: extra.isPlain === true,
    });
}

const SLASH_STAR = { open: "/*", close: "*/" };

/** The profile of no highlighting: a block with no language, or a plain-text one. */
export const plainSyntaxProfile = profileOf([], null, [], new Set(), { isPlain: true });

/** The language profile for the info string of a fenced block (a language name, or null). */
export function syntaxProfile(language) {
    const key = trimMarkdownWhitespace(String(language ?? "").toLowerCase());
    switch (key) {
        case "": case "text": case "txt": case "plain": case "plaintext":
            return plainSyntaxProfile;
        case "swift":
            return profileOf(["//"], SLASH_STAR, ["\""], swiftKeywords);
        case "c": case "cpp": case "c++": case "cxx": case "objc": case "objective-c": case "m": case "mm": case "h": case "hpp":
            return profileOf(["//"], SLASH_STAR, ["\"", "'"], cKeywords);
        case "js": case "javascript": case "jsx": case "ts": case "typescript": case "tsx":
            return profileOf(["//"], SLASH_STAR, ["\"", "'", "`"], jsKeywords);
        case "python": case "py":
            return profileOf(["#"], null, ["\"", "'"], pythonKeywords);
        case "ruby": case "rb":
            return profileOf(["#"], null, ["\"", "'"], rubyKeywords);
        case "bash": case "sh": case "shell": case "zsh": case "console":
            return profileOf(["#"], null, ["\"", "'"], shellKeywords);
        case "go": case "golang":
            return profileOf(["//"], SLASH_STAR, ["\"", "`"], goKeywords);
        case "rust": case "rs":
            return profileOf(["//"], SLASH_STAR, ["\""], rustKeywords);
        case "java": case "kotlin": case "kt":
            return profileOf(["//"], SLASH_STAR, ["\"", "'"], javaKeywords);
        case "json":
            return profileOf([], null, ["\""], jsonKeywords);
        default:
            return profileOf(["//", "#"], SLASH_STAR, ["\"", "'", "`"], defaultKeywords, { apostrophesInWords: true });
    }
}

const jsonKeywords = new Set(["true", "false", "null"]);

// The keyword sets of RichTextSyntaxTokenizer.swift, word for word.
const swiftKeywords = new Set([
    "associatedtype", "class", "deinit", "enum", "extension", "func", "import", "init", "inout", "let", "operator",
    "private", "fileprivate", "internal", "public", "open", "protocol", "static", "struct", "subscript", "typealias",
    "var", "actor", "async", "await", "break", "case", "continue", "default", "defer", "do", "else", "fallthrough",
    "for", "guard", "if", "in", "repeat", "return", "switch", "where", "while", "as", "is", "nil", "self", "Self",
    "super", "throw", "throws", "rethrows", "try", "true", "false", "some", "any", "lazy", "weak", "unowned",
    "mutating", "nonmutating", "override", "final", "convenience", "required", "indirect"
]);

const cKeywords = new Set([
    "auto", "break", "case", "char", "const", "continue", "default", "do", "double", "else", "enum", "extern",
    "float", "for", "goto", "if", "inline", "int", "long", "register", "return", "short", "signed", "sizeof",
    "static", "struct", "switch", "typedef", "union", "unsigned", "void", "volatile", "while", "bool", "class",
    "namespace", "template", "public", "private", "protected", "virtual", "new", "delete", "this", "nullptr", "true",
    "false", "using", "typename"
]);

const jsKeywords = new Set([
    "break", "case", "catch", "class", "const", "continue", "debugger", "default", "delete", "do", "else", "export",
    "extends", "finally", "for", "function", "if", "import", "in", "instanceof", "let", "new", "return", "super",
    "switch", "this", "throw", "try", "typeof", "var", "void", "while", "with", "yield", "async", "await", "of",
    "true", "false", "null", "undefined", "interface", "type", "enum", "implements", "public", "private",
    "protected", "readonly", "as"
]);

const pythonKeywords = new Set([
    "False", "None", "True", "and", "as", "assert", "async", "await", "break", "class", "continue", "def", "del",
    "elif", "else", "except", "finally", "for", "from", "global", "if", "import", "in", "is", "lambda", "nonlocal",
    "not", "or", "pass", "raise", "return", "try", "while", "with", "yield", "self", "print"
]);

const rubyKeywords = new Set([
    "begin", "break", "case", "class", "def", "do", "else", "elsif", "end", "ensure", "false", "for", "if", "in",
    "module", "next", "nil", "not", "or", "and", "redo", "rescue", "retry", "return", "self", "super", "then",
    "true", "unless", "until", "when", "while", "yield", "require", "attr_accessor"
]);

const shellKeywords = new Set([
    "if", "then", "else", "elif", "fi", "case", "esac", "for", "while", "until", "do", "done", "in", "function",
    "select", "time", "return", "export", "local", "readonly", "echo", "cd", "set", "unset", "source", "alias"
]);

const goKeywords = new Set([
    "break", "case", "chan", "const", "continue", "default", "defer", "else", "fallthrough", "for", "func", "go",
    "goto", "if", "import", "interface", "map", "package", "range", "return", "select", "struct", "switch", "type",
    "var", "nil", "true", "false", "string", "int", "bool", "error"
]);

const rustKeywords = new Set([
    "as", "async", "await", "break", "const", "continue", "crate", "dyn", "else", "enum", "extern", "false", "fn",
    "for", "if", "impl", "in", "let", "loop", "match", "mod", "move", "mut", "pub", "ref", "return", "self", "Self",
    "static", "struct", "super", "trait", "true", "type", "unsafe", "use", "where", "while"
]);

const javaKeywords = new Set([
    "abstract", "assert", "boolean", "break", "byte", "case", "catch", "char", "class", "const", "continue",
    "default", "do", "double", "else", "enum", "extends", "final", "finally", "float", "for", "if", "implements",
    "import", "instanceof", "int", "interface", "long", "native", "new", "package", "private", "protected", "public",
    "return", "short", "static", "super", "switch", "synchronized", "this", "throw", "throws", "transient", "try",
    "void", "volatile", "while", "var", "val", "fun", "true", "false", "null", "object", "when"
]);

const defaultKeywords = new Set([
    "if", "else", "for", "while", "do", "switch", "case", "default", "break", "continue", "return", "function",
    "func", "def", "class", "struct", "enum", "const", "let", "var", "import", "export", "public", "private",
    "static", "new", "try", "catch", "throw", "true", "false", "null", "nil", "void", "int", "string", "bool"
]);

export const RichTextSyntaxTokenizer = Object.freeze({ tokenize, syntaxProfile, plainSyntaxProfile, RichTextSyntaxTokenType });
