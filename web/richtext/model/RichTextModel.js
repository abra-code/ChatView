// The cross-platform document model: a tree of blocks and inline runs. It carries no platform types. A port
// of android/richtext/.../model/RichTextModel.kt (itself a 1:1 port of Sources/RichText/Model/RichTextModel.swift),
// reduced to what the Markdown parser and the fixture JSON need (no RichTextDocument, no plainText).
//
// Shape: every node is a frozen plain object with a `kind` discriminator. `kind` is the Kotlin class name, and
// the field names are the Kotlin property names. The factories below carry the Kotlin class names too, so
// `RichTextBlock.Heading(1, inlines)` reads like the Kotlin constructor call.
//
//   Blocks (RichTextBlock):
//     { kind: "Heading", level, inlines }
//     { kind: "Paragraph", inlines }
//     { kind: "CodeBlock", language, code }          language is a string or null
//     { kind: "BlockQuote", blocks }
//     { kind: "ListBlock", ordered, start, tight, items }   items is an array of block arrays
//     { kind: "ThematicBreak" }                      one shared frozen object
//     { kind: "Table", headers, alignments, rows }   headers: inline arrays; rows: arrays of inline arrays
//   Inlines (RichTextInline):
//     { kind: "Text", value }
//     { kind: "Emphasis", children }                 italic
//     { kind: "Strong", children }                   bold
//     { kind: "Strikethrough", children }
//     { kind: "Code", value }
//     { kind: "Link", text, url }                    text is an inline array
//     { kind: "Image", alt, url }
//     { kind: "LineBreak" }                          one shared frozen object
//   Column alignments (RichTextColumnAlignment): the strings "NONE", "LEFT", "CENTER", "RIGHT".
//
// Lists are plain arrays. Nothing here is mutated after construction.

/** Per-column alignment for a table. */
export const RichTextColumnAlignment = Object.freeze({
    NONE: "NONE",
    LEFT: "LEFT",
    CENTER: "CENTER",
    RIGHT: "RIGHT",
});

/** A block-level element. Arrival-ordered; lists / quotes nest recursively. */
export const RichTextBlock = Object.freeze({
    Heading: (level, inlines) => Object.freeze({ kind: "Heading", level, inlines }),
    Paragraph: (inlines) => Object.freeze({ kind: "Paragraph", inlines }),
    CodeBlock: (language, code) => Object.freeze({ kind: "CodeBlock", language, code }),
    BlockQuote: (blocks) => Object.freeze({ kind: "BlockQuote", blocks }),
    ListBlock: (ordered, start, tight, items) => Object.freeze({ kind: "ListBlock", ordered, start, tight, items }),
    ThematicBreak: Object.freeze({ kind: "ThematicBreak" }),
    Table: (headers, alignments, rows) => Object.freeze({ kind: "Table", headers, alignments, rows }),
});

/** An inline run. Emphasis / strong / strikethrough / link nest; `Text` and `Code` are leaves. */
export const RichTextInline = Object.freeze({
    Text: (value) => Object.freeze({ kind: "Text", value }),
    Emphasis: (children) => Object.freeze({ kind: "Emphasis", children }),
    Strong: (children) => Object.freeze({ kind: "Strong", children }),
    Strikethrough: (children) => Object.freeze({ kind: "Strikethrough", children }),
    Code: (value) => Object.freeze({ kind: "Code", value }),
    Link: (text, url) => Object.freeze({ kind: "Link", text, url }),
    Image: (alt, url) => Object.freeze({ kind: "Image", alt, url }),
    LineBreak: Object.freeze({ kind: "LineBreak" }),
});
