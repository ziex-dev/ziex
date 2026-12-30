// Highlighting for the Storage panel's files, off the page's main thread (see `zx.worker`).
const highlighter = @import("kit").code_editor.highlighter;

pub const highlight = highlighter.highlight;
pub const close = highlighter.close;
