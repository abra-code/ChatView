// What the chat uses of DiffView, which draws the change a tool makes to a file. This is the only file that imports from
// it, so a host that has DiffView already can put its own version of this one file here, with the same names, and load it
// once.
//
// web/diffview holds copies, written by Scripts/sync-web-components.sh.

export { DiffView } from "../../diffview/DiffView.js";
export { firstCharacters } from "../../diffview/DiffModel.js";
