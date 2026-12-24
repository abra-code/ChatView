// What the chat uses of RichText, which draws and searches its Markdown. This is the only file that imports from it, so
// a host that has RichText already can put its own version of this one file here, with the same names, and load it once.
//
// web/richtext holds copies, written by Scripts/sync-web-components.sh.

export { parseMarkdown } from "../../richtext/markdown/RichTextMarkdownParser.js";
export { renderDocument } from "../../richtext/rendering/RichTextDOMRenderer.js";
export { createImageMaker } from "../../richtext/rendering/RichTextImages.js";
export { allowedLink, allowsImage, isRemoteImage, RichTextRemoteImages } from "../../richtext/RichTextURLPolicy.js";
export { defaultSearchOptions, isValidQuery, matches, ranges } from "../../richtext/search/RichTextSearch.js";
export { plainText } from "../../richtext/search/RichTextPlainText.js";
export { CURRENT_HIGHLIGHT, documentText, MATCH_HIGHLIGHT, rangeEndpoints } from "../../richtext/find/RichTextFindHighlighter.js";
export { attachFindKeys, RichTextFindBar } from "../../richtext/find/RichTextFindBar.js";
