// Highlighting for the studio's editor, off the page's main thread (see `zx.worker`).
const highlighter = @import("kit").code_editor.highlighter;

pub const highlight = highlighter.highlight;
pub const close = highlighter.close;
