// Highlighting for the Storage panel's files, off the page's main thread (see `zx.client.Worker`).
const std = @import("std");
const editor = @import("kit").code_editor;
const Request = editor.core.highlight.Request;
const Response = editor.core.highlight.Response;

// Until the kit's own `highlight` names its errors.
pub fn highlight(arena: std.mem.Allocator, request: Request) error{HighlightFailed}!Response {
    return editor.highlighter.highlight(arena, request) catch error.HighlightFailed;
}

pub const close = editor.highlighter.close;
